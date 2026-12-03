use std::fs;

use base64::Engine;
use rusqlite::Connection;
use serde::Serialize;
use serde_json::Value;

use crate::apps;
use crate::paths::safe_join;
use crate::state::AppState;
use crate::sync::merge::apply_to_local;
use crate::sync::snapshot::{load_assets, load_meta, load_rows};
use crate::sync::{canonical, merge, parse_snapshot, AppSnapshot};

/// STD-001 的信封常量，**逐字**照标准，不要本地化。
const MAGIC: &str = "songwupei-backup";
const ENVELOPE: u32 = 1;
const APP: &str = "lian";
const APP_NAME: &str = "奁";
const PAYLOAD_KIND: &str = "lian.snapshot";
const PAYLOAD_VERSION: u32 = 1;
const LEGACY_KIND: &str = "lian-backup";

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BackupSummary {
    /// 真的有变化的应用数
    pub apps: usize,
    pub rows: usize,
    pub assets: usize,
    pub failed: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Envelope {
    magic: &'static str,
    envelope: u32,
    app: &'static str,
    app_name: &'static str,
    app_version: String,
    exported_at: String,
    device: String,
    payload_kind: &'static str,
    payload_version: u32,
    payload: Payload,
}

#[derive(Serialize)]
struct Payload {
    apps: Vec<Entry>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    app_id: String,
    manifest: String,
    html: String,
    snapshot: String,
    assets: Vec<AssetEntry>,
}

#[derive(Serialize)]
struct AssetEntry {
    id: String,
    mime: String,
    bytes: i64,
    data: String,
}

fn now_iso() -> String {
    crate::ids::now_iso()
}

/// 文件名按**本机时区**的当天。不能从 `exportedAt` 反推 —— 东八区凌晨
/// 0–8 点导出时两者会差一天（标准 R1）。
pub fn file_name() -> String {
    format!("{APP_NAME}-备份-{}.json", chrono::Local::now().format("%Y-%m-%d"))
}

fn lock<'a>(state: &'a AppState) -> Result<std::sync::MutexGuard<'a, Connection>, String> {
    state.db.lock().map_err(|_| "数据库不可用".to_string())
}

fn all_ids(state: &AppState) -> Vec<String> {
    let mut set: std::collections::BTreeSet<String> =
        apps::scan(&state.paths).into_iter().map(|m| m.app_id).collect();
    if let Ok(conn) = lock(state) {
        if let Ok(mut stmt) = conn.prepare("SELECT DISTINCT app_id FROM doc_records") {
            if let Ok(it) = stmt.query_map([], |r| r.get::<_, String>(0)) {
                set.extend(it.flatten());
            }
        }
    }
    set.into_iter().collect()
}

/// 应用被移除但数据还在时，manifest 读不到 —— 快照照样要能建出来，
/// 否则这份备份会悄悄丢掉「已卸载应用」的数据。
fn snapshot_of(state: &AppState, app_id: &str) -> Result<AppSnapshot, String> {
    let conn = lock(state)?;
    if let Some(manifest) = apps::read(&state.paths, app_id) {
        return Ok(AppSnapshot {
            app_id: manifest.app_id,
            name: manifest.name,
            format: manifest.format,
            code_version: manifest.version,
            code_updated_at: String::new(),
            rows: load_rows(&conn, app_id),
            meta: load_meta(&conn, app_id),
            assets: load_assets(&conn, app_id),
        });
    }
    Ok(AppSnapshot {
        app_id: app_id.to_string(),
        name: String::new(),
        format: String::new(),
        code_version: String::new(),
        code_updated_at: String::new(),
        rows: load_rows(&conn, app_id),
        meta: load_meta(&conn, app_id),
        assets: load_assets(&conn, app_id),
    })
}

fn collect_assets(state: &AppState, app_id: &str) -> Vec<AssetEntry> {
    let Ok(conn) = lock(state) else {
        return Vec::new();
    };
    let dir = state.paths.asset_dir(app_id);
    let mut out = Vec::new();
    for asset in load_assets(&conn, app_id) {
        // 备份里不放墓碑：附件墓碑没有意义
        if asset.deleted != 0 {
            continue;
        }
        let Some(path) = safe_join(&dir, &asset.id) else {
            continue;
        };
        let Ok(bytes) = fs::read(path) else {
            continue;
        };
        out.push(AssetEntry {
            id: asset.id,
            mime: asset.mime,
            bytes: bytes.len() as i64,
            data: base64::engine::general_purpose::STANDARD.encode(bytes),
        });
    }
    out
}

/// 生成备份文本。返回 `(json, 应用数)`。
pub fn build(state: &AppState) -> Result<(String, usize), String> {
    let ids = all_ids(state);
    let mut entries = Vec::with_capacity(ids.len());
    for app_id in &ids {
        let dir = state.paths.app_dir(app_id);
        let manifest = fs::read_to_string(dir.join(apps::MANIFEST)).unwrap_or_default();
        let html = fs::read_to_string(dir.join("index.html")).unwrap_or_default();
        let snapshot = snapshot_of(state, app_id)?;
        entries.push(Entry {
            app_id: app_id.clone(),
            manifest,
            html,
            snapshot: canonical(&snapshot),
            assets: collect_assets(state, app_id),
        });
    }

    let envelope = Envelope {
        magic: MAGIC,
        envelope: ENVELOPE,
        app: APP,
        app_name: APP_NAME,
        app_version: env!("CARGO_PKG_VERSION").to_string(),
        exported_at: now_iso(),
        device: std::env::var("HOSTNAME").unwrap_or_default(),
        payload_kind: PAYLOAD_KIND,
        payload_version: PAYLOAD_VERSION,
        payload: Payload { apps: entries },
    };
    // 紧凑输出、无尾随换行（标准 §9.2.3）
    let text = serde_json::to_string(&envelope).map_err(|e| format!("序列化失败: {e}"))?;
    Ok((text, ids.len()))
}

/* ---------------- 读的一侧 ---------------- */

#[derive(Debug)]
struct ImportedEntry {
    app_id: String,
    manifest: String,
    html: String,
    snapshot: String,
    assets: Vec<(String, String, Vec<u8>)>,
}

/// 按标准 R8 分档校验信封。提示语**不许串档** —— 用户拿错文件时要一眼看出
/// 是哪一步不对。
fn parse_envelope(text: &str) -> Result<Vec<ImportedEntry>, String> {
    let value: Value =
        serde_json::from_str(text).map_err(|_| "这不是备份文件（内容不是 JSON）".to_string())?;
    let obj = value
        .as_object()
        .ok_or_else(|| "这不是备份文件（顶层不是对象）".to_string())?;

    // 旧信封（≤1.0.4）：payload 直接是 apps 数组
    if obj.get("kind").and_then(Value::as_str) == Some(LEGACY_KIND) {
        let apps = obj
            .get("payload")
            .and_then(Value::as_array)
            .ok_or_else(|| "备份文件不完整或已损坏（没有 payload）".to_string())?;
        return Ok(apps.iter().filter_map(entry_of).collect());
    }

    if obj.get("magic").and_then(Value::as_str) != Some(MAGIC) {
        return Err("这不是备份文件".into());
    }
    let app = obj.get("app").and_then(Value::as_str).unwrap_or("");
    if app != APP {
        let name = obj
            .get("appName")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(app);
        return Err(format!("这是「{name}」的备份，请到「{name}」里恢复"));
    }

    let envelope = obj.get("envelope").and_then(Value::as_u64).unwrap_or(0);
    let payload_version = obj.get("payloadVersion").and_then(Value::as_u64).unwrap_or(0);
    if envelope > ENVELOPE as u64 {
        return Err(format!(
            "备份文件来自更新版本的「{APP_NAME}」（信封 v{envelope}），本机读不了"
        ));
    }
    if payload_version > PAYLOAD_VERSION as u64 {
        return Err(format!(
            "备份文件来自更新版本的「{APP_NAME}」（内容 v{payload_version}），本机读不了"
        ));
    }
    let kind = obj.get("payloadKind").and_then(Value::as_str).unwrap_or("");
    if kind != PAYLOAD_KIND {
        return Err(format!(
            "这是「{APP_NAME}」的备份，但内容格式（{kind}）本机读不了"
        ));
    }

    let payload = obj
        .get("payload")
        .and_then(Value::as_object)
        .ok_or_else(|| "备份文件不完整或已损坏（没有 payload）".to_string())?;
    let apps = payload
        .get("apps")
        .and_then(Value::as_array)
        .ok_or_else(|| "备份文件不完整或已损坏（应用列表不是一个数组）".to_string())?;
    Ok(apps.iter().filter_map(entry_of).collect())
}

fn entry_of(value: &Value) -> Option<ImportedEntry> {
    let obj = value.as_object()?;
    let app_id = obj.get("appId").and_then(Value::as_str)?.to_string();
    if app_id.is_empty() {
        return None;
    }
    let mut assets = Vec::new();
    if let Some(list) = obj.get("assets").and_then(Value::as_array) {
        for a in list {
            let Some(a) = a.as_object() else { continue };
            let Some(id) = a.get("id").and_then(Value::as_str) else {
                continue;
            };
            let mime = a
                .get("mime")
                .and_then(Value::as_str)
                .unwrap_or("application/octet-stream")
                .to_string();
            let data = a.get("data").and_then(Value::as_str).unwrap_or("");
            let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data) else {
                continue;
            };
            assets.push((id.to_string(), mime, bytes));
        }
    }
    Some(ImportedEntry {
        app_id,
        manifest: obj
            .get("manifest")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        html: obj
            .get("html")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        snapshot: obj
            .get("snapshot")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        assets,
    })
}

/// 导入备份。和网盘同步共用 `merge` / `apply_to_local` —— 两条通路必须
/// 遵守同一套合并语义，否则「从备份恢复」和「同步」会给出不同结果。
pub fn import_text(state: &AppState, text: &str) -> Result<BackupSummary, String> {
    let entries = parse_envelope(text)?;
    let mut summary = BackupSummary::default();
    if entries.is_empty() {
        return Ok(summary);
    }

    for entry in entries {
        let app_id = entry.app_id.clone();
        let result = import_one(state, entry, &mut summary);
        if let Err(e) = result {
            summary.failed.push(format!("{app_id}：{e}"));
        }
    }
    Ok(summary)
}

fn import_one(
    state: &AppState,
    entry: ImportedEntry,
    summary: &mut BackupSummary,
) -> Result<(), String> {
    let app_id = entry.app_id.clone();
    let remote = parse_snapshot(&entry.snapshot)?;

    let local = snapshot_of(state, &app_id)?;
    let merged = merge(&local, Some(&remote));

    // 应用本体**只在本机没有这个应用时**铺；已有代码一个字节都不动
    if !apps::is_installed(&state.paths, &app_id)
        && !entry.html.is_empty()
        && !entry.manifest.is_empty()
    {
        let dir = state.paths.app_dir(&app_id);
        fs::create_dir_all(&dir).map_err(|e| format!("建应用目录失败: {e}"))?;
        apps::write_atomic(&dir.join("index.html"), entry.html.as_bytes())
            .map_err(|e| format!("写 index.html 失败: {e}"))?;
        apps::write_atomic(&dir.join(apps::MANIFEST), entry.manifest.as_bytes())
            .map_err(|e| format!("写 manifest 失败: {e}"))?;
    }

    // 附件：**先落字节，再写行**（反了会留下「有行没字节」）
    let asset_dir = state.paths.asset_dir(&app_id);
    fs::create_dir_all(&asset_dir).ok();
    for (id, _mime, bytes) in &entry.assets {
        let Some(path) = safe_join(&asset_dir, id) else {
            continue;
        };
        if !path.exists() && fs::write(&path, bytes).is_ok() {
            summary.assets += 1;
        }
    }

    let changed = canonical(&local) != canonical(&merged.merged);
    {
        let mut conn = lock(state)?;
        apply_to_local(&mut conn, &app_id, &merged.merged)
            .map_err(|e| format!("写回本机失败: {e}"))?;
    }

    if changed {
        summary.apps += 1;
        summary.rows += merged.merged.rows.len();
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn envelope(app: &str, kind: &str, payload: serde_json::Value) -> String {
        serde_json::json!({
            "magic": MAGIC,
            "envelope": ENVELOPE,
            "app": app,
            "appName": "奁",
            "appVersion": "1.2.0",
            "exportedAt": "2026-01-01T00:00:00.000Z",
            "payloadKind": kind,
            "payloadVersion": 1,
            "payload": payload
        })
        .to_string()
    }

    #[test]
    fn rejects_other_apps_backup() {
        let text = envelope("zimiao", PAYLOAD_KIND, serde_json::json!({"apps": []}));
        let err = parse_envelope(&text).unwrap_err();
        assert!(err.contains("请到「奁」里恢复"));
    }

    #[test]
    fn rejects_future_version() {
        let mut v: Value = serde_json::from_str(&envelope(
            "lian",
            PAYLOAD_KIND,
            serde_json::json!({"apps": []}),
        ))
        .unwrap();
        v["payloadVersion"] = serde_json::json!(2);
        let err = parse_envelope(&v.to_string()).unwrap_err();
        assert!(err.contains("更新版本"), "{err}");
    }

    #[test]
    fn empty_backup_is_ok() {
        let text = envelope("lian", PAYLOAD_KIND, serde_json::json!({"apps": []}));
        assert_eq!(parse_envelope(&text).unwrap().len(), 0);
    }

    #[test]
    fn not_a_backup() {
        assert!(parse_envelope("{}").unwrap_err().contains("这不是备份文件"));
        assert!(parse_envelope("nope").unwrap_err().contains("不是 JSON"));
        assert!(parse_envelope("[]").unwrap_err().contains("顶层不是对象"));
    }
}
