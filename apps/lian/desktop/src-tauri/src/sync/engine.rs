use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::path::Path;
use std::sync::MutexGuard;

use chrono::{DateTime, SecondsFormat, Utc};
use rusqlite::Connection;
use serde::Serialize;

use crate::apps;
use crate::paths::{safe_join, Paths};
use crate::state::AppState;

use super::config::DavConfig;
use super::merge::{apply_to_local, merge, parse_snapshot};
use super::snapshot::{canonical, load_assets, load_meta, load_rows, AppSnapshot, AssetRow};
use super::webdav::{DavClient, PutOutcome};

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncSummary {
    pub apps: usize,
    /// 这一轮真的上传了快照的应用数
    pub uploaded: usize,
    pub skipped: usize,
    pub conflicts: usize,
    pub errors: Vec<String>,
}

fn lock<'a>(state: &'a AppState) -> Result<MutexGuard<'a, Connection>, String> {
    state.db.lock().map_err(|_| "数据库不可用".to_string())
}

fn ledger_get(conn: &Connection, key: &str) -> String {
    conn.query_row("SELECT value FROM sync_state WHERE key = ?", [key], |r| {
        r.get::<_, String>(0)
    })
    .unwrap_or_default()
}

fn ledger_set(conn: &Connection, key: &str, value: &str) {
    let _ = conn.execute(
        "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = ?2",
        rusqlite::params![key, value],
    );
}

fn table_fp(conn: &Connection, table: &str, app_id: &str) -> String {
    // MAX 为 NULL（空表）时 COALESCE 成空串 —— 跟 Android 的 `|0` 一致
    let sql = format!(
        "SELECT COALESCE(MAX(_updated_at), '') || '|' || COUNT(*) FROM {table} WHERE app_id = ?"
    );
    conn.query_row(&sql, [app_id], |r| r.get::<_, String>(0))
        .unwrap_or_else(|_| "|0".into())
}

fn mtime_ms(path: &Path) -> i64 {
    fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn local_code_fp(paths: &Paths, app_id: &str, manifest: Option<&apps::Manifest>) -> String {
    let Some(m) = manifest else {
        return "-".into();
    };
    // 内置应用不参与代码同步
    if m.imported_at.is_empty() {
        return "-".into();
    }
    if !m.content_hash.is_empty() {
        return format!("{}|{}", m.content_hash, m.version);
    }
    let dir = paths.app_dir(app_id);
    let ms = mtime_ms(&dir.join("index.html")).max(mtime_ms(&dir.join("manifest.json")));
    format!("{ms}|{}", m.version)
}

/// 「本机有没有变」的指纹。只影响跳过判断，**不影响快照内容** —— 两端不必一致。
fn fingerprint(conn: &Connection, paths: &Paths, app_id: &str) -> String {
    let manifest = apps::read(paths, app_id);
    format!(
        "{}/{}/{}",
        table_fp(conn, "doc_records", app_id),
        table_fp(conn, "lian_assets", app_id),
        local_code_fp(paths, app_id, manifest.as_ref())
    )
}

fn now_stamp() -> String {
    Utc::now()
        .to_rfc3339_opts(SecondsFormat::Millis, true)
        .replace([':', '.'], "-")
}

fn parse_time(s: &str) -> Option<i64> {
    DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|t| t.timestamp_millis())
}

fn json_field(text: &str, field: &str) -> String {
    serde_json::from_str::<serde_json::Value>(text)
        .ok()
        .and_then(|v| v.get(field).and_then(|x| x.as_str()).map(str::to_string))
        .unwrap_or_default()
}

/// 同一份代码的判定（`CodeIdentity.ts` 的 `sameCode`）。
///
/// 最后两条（一边有指纹一边没有）**必须返回 false**。退回「比版本号」会造成
/// 死锁：版本号相等 → 判同一份 → 不更新 → 远端永远拿不到指纹。
fn same_code(local_hash: &str, remote_hash: &str, local_ver: &str, remote_ver: &str) -> bool {
    if !local_hash.is_empty() && !remote_hash.is_empty() {
        return local_hash == remote_hash;
    }
    if local_hash.is_empty() && remote_hash.is_empty() {
        return !local_ver.is_empty() && local_ver == remote_ver;
    }
    false
}

/* ---------------- 根目录 ---------------- */

async fn ensure_root(client: &DavClient, dir: &str) -> Result<(), String> {
    let marker = client.get_text(&[dir, "lian-sync.json"]).await?;
    match marker {
        Some(text) => {
            // 用「包含」而不是严格解析：用户手改过标记文件时，严格解析会
            // 拒绝一个本来能同步的目录
            if !text.contains("lian-sync") {
                return Err("目标目录里已经有一个不认识的 lian-sync.json。\
                    为免弄乱你的文件，同步已中止 —— 换一个目录名再试。"
                    .into());
            }
        }
        None => {
            // 深度 1 会带出子项；根不存在时是空
            let entries = client.propfind(&[dir], 1).await?;
            let others: Vec<String> = entries
                .iter()
                .filter(|e| !e.name.is_empty() && e.name != dir)
                .map(|e| e.name.clone())
                .collect();
            if !others.is_empty() {
                return Err(format!(
                    "目标目录非空（{}）。为免弄乱你的文件，同步已中止 —— 换一个目录名再试。",
                    others.join("、")
                ));
            }
            client.mkcol(&[dir]).await?;
            for sub in ["data", "apps", "assets", ".history"] {
                client.mkcol(&[dir, sub]).await?;
            }
            client
                .put(
                    &[dir, "lian-sync.json"],
                    br#"{"format":"lian-sync","v":1}"#.to_vec(),
                    None,
                )
                .await?;
        }
    }

    // 老目录可能缺子目录（比如上次建到一半断了）
    for sub in ["data", "apps", "assets", ".history"] {
        client.mkcol(&[dir, sub]).await?;
    }
    Ok(())
}

/* ---------------- 应用集合 ---------------- */

fn local_app_ids(state: &AppState) -> Vec<String> {
    let mut set: BTreeSet<String> = apps::scan(&state.paths).into_iter().map(|m| m.app_id).collect();
    if let Ok(conn) = lock(state) {
        if let Ok(mut stmt) = conn.prepare("SELECT DISTINCT app_id FROM doc_records") {
            if let Ok(it) = stmt.query_map([], |r| r.get::<_, String>(0)) {
                set.extend(it.flatten());
            }
        }
    }
    set.into_iter().collect()
}

async fn collect_ids(
    state: &AppState,
    client: &DavClient,
    root: &str,
) -> Result<Vec<String>, String> {
    let mut set: BTreeSet<String> = local_app_ids(state).into_iter().collect();

    for entry in client.propfind(&[root, "data"], 1).await? {
        if !entry.is_dir {
            if let Some(id) = entry.name.strip_suffix(".json") {
                if !id.is_empty() {
                    set.insert(id.to_string());
                }
            }
        }
    }
    for entry in client.propfind(&[root, "apps"], 1).await? {
        // depth=1 的响应里含集合自己（名字就是 "apps"），跳过 ——
        // 不跳的话会凭空多出一个叫 apps 的应用，还会给它建快照
        if entry.is_dir && !entry.name.is_empty() && entry.name != "apps" {
            set.insert(entry.name);
        }
    }
    Ok(set.into_iter().collect())
}

/* ---------------- 代码同步 ---------------- */

async fn write_local_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    crate::apps::write_atomic(path, bytes).map_err(|e| format!("写 {} 失败: {e}", path.display()))
}

async fn upload_code(
    client: &DavClient,
    root: &str,
    paths: &Paths,
    app_id: &str,
    manifest: &apps::Manifest,
) -> Result<(), String> {
    let dir = paths.app_dir(app_id);
    let index = fs::read(dir.join(&manifest.entry))
        .map_err(|e| format!("读 {} 失败: {e}", manifest.entry))?;
    let manifest_bytes = fs::read(dir.join(apps::MANIFEST))
        .map_err(|e| format!("读 manifest 失败: {e}"))?;
    // 集合不存在时 PUT 会 409（不是自动建目录）
    client.mkcol(&[root, "apps", app_id]).await?;
    client
        .put(&[root, "apps", app_id, &manifest.entry], index, None)
        .await?;
    client
        .put(&[root, "apps", app_id, apps::MANIFEST], manifest_bytes, None)
        .await?;
    Ok(())
}

async fn download_code(
    client: &DavClient,
    root: &str,
    paths: &Paths,
    app_id: &str,
    entry: &str,
) -> Result<(), String> {
    let dir = paths.app_dir(app_id);
    let Some(index) = client.get(&[root, "apps", app_id, entry]).await? else {
        return Err("远端说有这个应用，但拿不到 index.html".into());
    };
    if let Some(manifest) = client.get(&[root, "apps", app_id, apps::MANIFEST]).await? {
        write_local_atomic(&dir.join(apps::MANIFEST), &manifest).await?;
    }
    write_local_atomic(&dir.join(entry), &index).await?;
    Ok(())
}

/// 对齐应用本体，返回合并快照要用的 `(codeVersion, codeUpdatedAt)`。
async fn sync_code(
    client: &DavClient,
    root: &str,
    paths: &Paths,
    app_id: &str,
    manifest: Option<&apps::Manifest>,
    remote: Option<&AppSnapshot>,
) -> Result<(String, String), String> {
    let remote_fields = || {
        remote
            .map(|r| (r.code_version.clone(), r.code_updated_at.clone()))
            .unwrap_or_default()
    };

    let Some(m) = manifest else {
        return Ok(remote_fields());
    };
    // 内置应用不传
    if m.imported_at.is_empty() {
        return Ok(remote_fields());
    }
    let dir = paths.app_dir(app_id);
    let index = dir.join(&m.entry);
    // 本机代码被移除：**绝不动远端**，返回远端状态
    if !index.exists() {
        return Ok(remote_fields());
    }

    let Some(remote_manifest) = client
        .get_text(&[root, "apps", app_id, apps::MANIFEST])
        .await?
    else {
        upload_code(client, root, paths, app_id, m).await?;
        return Ok((m.version.clone(), crate::ids::now_iso()));
    };

    let remote_hash = json_field(&remote_manifest, "contentHash");
    let remote_version = json_field(&remote_manifest, "version");
    if same_code(&m.content_hash, &remote_hash, &m.version, &remote_version) {
        return Ok((
            if remote_version.is_empty() {
                m.version.clone()
            } else {
                remote_version
            },
            remote
                .map(|r| r.code_updated_at.clone())
                .unwrap_or_default(),
        ));
    }

    let remote_time = remote
        .and_then(|r| parse_time(&r.code_updated_at))
        .unwrap_or(0);
    let local_time = mtime_ms(&index).max(mtime_ms(&dir.join(apps::MANIFEST)));

    if remote_time > local_time {
        // 先把本机这版存进历史（失败不影响主流程）
        push_code_history(client, root, paths, app_id).await;
        download_code(client, root, paths, app_id, &m.entry).await?;
        Ok((
            remote_version,
            remote
                .map(|r| r.code_updated_at.clone())
                .unwrap_or_default(),
        ))
    } else {
        upload_code(client, root, paths, app_id, m).await?;
        Ok((m.version.clone(), crate::ids::now_iso()))
    }
}

async fn push_code_history(client: &DavClient, root: &str, paths: &Paths, app_id: &str) {
    let stamp = now_stamp();
    let dir = paths.app_dir(app_id);
    let _ = client.mkcol(&[root, ".history", app_id]).await;
    // 代码版本是 `<stamp>/` 目录，得先建集合再 PUT，否则 409
    let _ = client.mkcol(&[root, ".history", app_id, &stamp]).await;
    for name in [apps::MANIFEST, "index.html"] {
        let Ok(bytes) = fs::read(dir.join(name)) else {
            continue;
        };
        let _ = client
            .put(&[root, ".history", app_id, &stamp, name], bytes, None)
            .await;
    }
}

/* ---------------- 历史快照 ---------------- */

async fn push_history(client: &DavClient, root: &str, app_id: &str, text: &str) {
    let _ = client.mkcol(&[root, ".history", app_id]).await;
    let stamp = now_stamp();
    let name = format!("{stamp}.json");
    let _ = client
        .put(&[root, ".history", app_id, &name], text.as_bytes().to_vec(), None)
        .await;

    // 每应用只留 3 版；删除失败就停，不继续发请求
    if let Ok(entries) = client.propfind(&[root, ".history", app_id], 1).await {
        let mut names: Vec<String> = entries
            .iter()
            .filter(|e| !e.is_dir && !e.name.is_empty())
            .map(|e| e.name.clone())
            .collect();
        names.sort_by(|a, b| super::snapshot::cmp_utf16(a, b));
        while names.len() > 3 {
            let oldest = names.remove(0);
            if client
                .delete(&[root, ".history", app_id, &oldest])
                .await
                .is_err()
            {
                break;
            }
        }
    }
}

/* ---------------- 附件 ---------------- */

async fn sync_assets(
    client: &DavClient,
    root: &str,
    paths: &Paths,
    app_id: &str,
    assets: &[AssetRow],
) -> Result<(), String> {
    let entries = client.propfind(&[root, "assets", app_id], 1).await?;
    let remote: HashMap<String, i64> = entries
        .iter()
        .filter(|e| !e.is_dir && !e.name.is_empty())
        .map(|e| (e.name.clone(), e.size))
        .collect();

    let dir = paths.asset_dir(app_id);
    let _ = fs::create_dir_all(&dir);
    let mut ensured = false;

    for asset in assets {
        let Some(local) = safe_join(&dir, &asset.id) else {
            continue;
        };
        if asset.deleted != 0 {
            // 墓碑：只删本机字节，远端不动（远端只增不删）
            if local.exists() {
                let _ = fs::remove_file(&local);
            }
            continue;
        }

        let local_exists = local.exists();
        let remote_size = remote.get(&asset.id).copied();

        if !local_exists && remote_size.is_some() {
            let Some(bytes) = client
                .get(&[root, "assets", app_id, &asset.id])
                .await?
            else {
                continue;
            };
            // 校验不过就**不落盘** —— 半个文件比没有更糟
            if asset.bytes > 0 && bytes.len() as i64 != asset.bytes {
                return Err(format!(
                    "附件 {} 大小不符（快照说 {}，收到 {}）",
                    asset.id,
                    asset.bytes,
                    bytes.len()
                ));
            }
            if let Some(size) = remote_size {
                if size > 0 && bytes.len() as i64 != size {
                    return Err(format!(
                        "附件 {} 的远端大小不符（目录说 {}，收到 {}）",
                        asset.id,
                        size,
                        bytes.len()
                    ));
                }
            }
            fs::write(&local, &bytes).map_err(|e| format!("写附件失败: {e}"))?;
        } else if local_exists && remote_size.is_none() {
            if !ensured {
                client.mkcol(&[root, "assets", app_id]).await?;
                ensured = true;
            }
            let bytes = fs::read(&local).map_err(|e| format!("读附件失败: {e}"))?;
            // 推送放在拉取之后，避免刚拉下来的又被这一轮推回去
            client
                .put(&[root, "assets", app_id, &asset.id], bytes, None)
                .await?;
        }
    }
    Ok(())
}

async fn fetch_etag(client: &DavClient, root: &str, file: &str) -> Option<String> {
    client
        .propfind_file(&[root, "data", file])
        .await
        .ok()
        .and_then(|entries| {
            entries
                .iter()
                .find(|e| e.name == file && !e.etag.is_empty())
                .map(|e| e.etag.clone())
        })
}

/* ---------------- 单个应用 ---------------- */

async fn sync_one(
    client: &DavClient,
    state: &AppState,
    root: &str,
    app_id: &str,
    remote_etag: Option<String>,
    summary: &mut SyncSummary,
) -> Result<(), String> {
    let paths = &state.paths;
    let manifest = apps::read(paths, app_id);
    let file = format!("{app_id}.json");

    let local_fp = {
        let conn = lock(state)?;
        fingerprint(&conn, paths, app_id)
    };
    let (ledger_etag, ledger_fp) = {
        let conn = lock(state)?;
        (
            ledger_get(&conn, &format!("etag.{app_id}")),
            ledger_get(&conn, &format!("fp.{app_id}")),
        )
    };

    // 稳态零字节：远端没变 + 本机没变 → 连 GET 都不发
    if remote_etag.is_some()
        && remote_etag.as_deref() == Some(ledger_etag.as_str())
        && ledger_fp == local_fp
    {
        summary.skipped += 1;
        return Ok(());
    }

    let mut remote_text = if remote_etag.is_some() {
        client.get_text(&[root, "data", &file]).await?
    } else {
        None
    };
    // 解析失败必须中止这个应用，本机一个字不动
    let mut remote_snap = match remote_text.as_deref() {
        Some(text) => Some(parse_snapshot(text)?),
        None => None,
    };

    let (code_version, code_updated_at) =
        sync_code(client, root, paths, app_id, manifest.as_ref(), remote_snap.as_ref()).await?;
    // 代码可能刚被远端覆盖，manifest 要重读
    let manifest = apps::read(paths, app_id);

    let mut local = {
        let conn = lock(state)?;
        AppSnapshot {
            app_id: app_id.to_string(),
            name: manifest
                .as_ref()
                .map(|m| m.name.clone())
                .or_else(|| remote_snap.as_ref().map(|r| r.name.clone()))
                .unwrap_or_default(),
            format: manifest
                .as_ref()
                .map(|m| m.format.clone())
                .or_else(|| remote_snap.as_ref().map(|r| r.format.clone()))
                .unwrap_or_default(),
            code_version: String::new(),
            code_updated_at: String::new(),
            rows: load_rows(&conn, app_id),
            meta: load_meta(&conn, app_id),
            assets: load_assets(&conn, app_id),
        }
    };
    local.code_version = code_version;
    local.code_updated_at = code_updated_at;

    let mut uploaded = false;
    let mut attempts = 0;
    let mut conflicts;
    let mut final_merged: Option<AppSnapshot>;
    let mut current_etag = remote_etag.clone();
    loop {
        let merged = merge(&local, remote_snap.as_ref());
        let text = canonical(&merged.merged);
        conflicts = merged.conflicts;
        final_merged = Some(merged.merged.clone());

        if remote_text.as_deref() == Some(text.as_str()) {
            break;
        }
        if std::env::var("LIAN_SYNC_DEBUG").is_ok() {
            eprintln!("[sync-debug] remote = {}", remote_text.as_deref().unwrap_or("<none>"));
            eprintln!("[sync-debug] merged = {text}");
        }

        // 只在远端**确实存在**时才带 If-Match：对不存在的资源用
        // `If-Match: *` 会被 412 拒绝（RFC 7232 的 * 表示「资源存在」）
        let if_match = if remote_text.is_some() {
            Some(if current_etag.as_deref().unwrap_or("").is_empty() {
                "*".to_string()
            } else {
                current_etag.clone().unwrap()
            })
        } else {
            None
        };
        match client
            .put(
                &[root, "data", &file],
                text.clone().into_bytes(),
                if_match.as_deref(),
            )
            .await?
        {
            PutOutcome::Written => {
                uploaded = true;
                if let Some(old) = remote_text.as_deref() {
                    push_history(client, root, app_id, old).await;
                }
                break;
            }
            PutOutcome::PreconditionFailed if attempts < 3 => {
                attempts += 1;
                remote_text = client.get_text(&[root, "data", &file]).await?;
                remote_snap = match remote_text.as_deref() {
                    Some(t) => Some(parse_snapshot(t)?),
                    None => None,
                };
                current_etag = fetch_etag(client, root, &file).await;
            }
            PutOutcome::PreconditionFailed => {
                return Err("远端在同步过程中反复被修改，请稍后再试".into())
            }
        }
    }
    let final_merged = final_merged.expect("循环至少执行一次");
    summary.conflicts += conflicts;

    // 先落字节，再写行：反了会留下「有行没字节」
    sync_assets(client, root, paths, app_id, &final_merged.assets).await?;
    {
        let mut conn = lock(state)?;
        apply_to_local(&mut conn, app_id, &final_merged)
            .map_err(|e| format!("写回本机失败: {e}"))?;
    }

    // 账本：给下一轮「跳过」用
    let new_etag = if uploaded {
        match client.propfind_file(&[root, "data", &file]).await {
            Ok(entries) => entries
                .iter()
                .find(|e| e.name == file && !e.etag.is_empty())
                .map(|e| e.etag.clone())
                .unwrap_or_default(),
            Err(_) => String::new(),
        }
    } else {
        remote_etag.clone().unwrap_or_default()
    };
    {
        let conn = lock(state)?;
        ledger_set(&conn, &format!("etag.{app_id}"), &new_etag);
        ledger_set(
            &conn,
            &format!("fp.{app_id}"),
            &fingerprint(&conn, paths, app_id),
        );
    }

    if uploaded {
        summary.uploaded += 1;
    }
    Ok(())
}

/* ---------------- 入口 ---------------- */

pub async fn run(
    state: &AppState,
    config: &DavConfig,
    password: &str,
) -> Result<SyncSummary, String> {
    config.validate()?;
    let client = DavClient::new(&config.url, &config.user, password)?;
    let root = config.dir.as_str();

    // 先确认凭据，avoid 后面每个应用都撞一次 401
    client.test().await?;
    ensure_root(&client, root).await?;

    let data_entries = client.propfind(&[root, "data"], 1).await?;
    let etags: HashMap<String, String> = data_entries
        .iter()
        .filter(|e| !e.is_dir && !e.etag.is_empty())
        .filter_map(|e| {
            e.name
                .strip_suffix(".json")
                .map(|id| (id.to_string(), e.etag.clone()))
        })
        .collect();

    let ids = collect_ids(state, &client, root).await?;
    let mut summary = SyncSummary::default();

    for app_id in ids {
        summary.apps += 1;
        let remote_etag = etags.get(&app_id).cloned();
        if let Err(e) = sync_one(&client, state, root, &app_id, remote_etag, &mut summary).await {
            summary.errors.push(format!("{app_id}：{e}"));
        }
    }

    Ok(summary)
}
