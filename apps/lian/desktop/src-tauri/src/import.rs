use std::collections::HashMap;
use std::fs;
use std::path::Path;

use rusqlite::{Connection, OpenFlags};

use crate::apps::{self, Manifest};
use crate::ids::{content_hash, now_iso, short_hash};
use crate::paths::Paths;

/// 三种格式的导入。appId 规则与手机端一致：
/// `html.app-<hash>` / `bento.app-<hash>` / `capsule.app-<hash>`。
///
/// **同一份文件在手机和桌面上必须得到同一个 appId** —— 否则同步时它们是两个
/// 应用，用户会发现「电脑上记的东西手机上看不见」。所以哈希函数和 appId 前缀
/// 都不能自作主张改。
pub fn import_file(
    conn: &Connection,
    paths: &Paths,
    path: &Path,
    display_name: &str,
) -> Result<Manifest, String> {
    let bytes = fs::read(path).map_err(|e| format!("读不了这个文件: {e}"))?;

    // 先看魔数：`.capsule` 可能就是扩展名被改过的 SQLite
    if bytes.starts_with(b"SQLite format 3\0") {
        return import_capsule(conn, paths, path, display_name);
    }

    let text = String::from_utf8(bytes).map_err(|_| "这个文件不是文本，也不像 .capsule".to_string())?;
    let lower = display_name.to_ascii_lowercase();

    if lower.ends_with(".bento.html") || text.contains(crate::bento::DOC_TYPE) {
        return Ok(import_html_like(
            paths,
            &text,
            "bento",
            &bento_title(&text)
                .unwrap_or_else(|| strip_ext(display_name, &[".bento.html", ".html", ".htm"])),
            display_name,
        ));
    }

    if lower.ends_with(".html") || lower.ends_with(".htm") || looks_like_html(&text) {
        return Ok(import_html_like(
            paths,
            &text,
            "html",
            &html_title(&text).unwrap_or_else(|| strip_ext(display_name, &[".html", ".htm"])),
            display_name,
        ));
    }

    Err("奁只认 .html / .bento.html / .capsule 三种文件".into())
}

fn looks_like_html(text: &str) -> bool {
    let head = text.trim_start().to_ascii_lowercase();
    head.starts_with("<!doctype") || head.starts_with("<html")
}

fn strip_ext(name: &str, exts: &[&str]) -> String {
    let lower = name.to_ascii_lowercase();
    for ext in exts {
        if lower.ends_with(ext) {
            return name[..name.len() - ext.len()].to_string();
        }
    }
    name.to_string()
}

fn import_html_like(
    paths: &Paths,
    html: &str,
    format: &str,
    name: &str,
    origin: &str,
) -> Manifest {
    let name = if name.trim().is_empty() { "未命名" } else { name.trim() };
    let app_id = format!("{format}.app-{}", short_hash(name));
    let manifest = Manifest {
        app_id: app_id.clone(),
        name: name.to_string(),
        version: "1.0.0".into(),
        entry: "index.html".into(),
        description: human_size(html.len()),
        format: format.into(),
        imported_at: now_iso(),
        content_hash: content_hash(html),
        update_url: String::new(),
        origin: origin.to_string(),
    };
    let dir = paths.app_dir(&app_id);
    let _ = fs::create_dir_all(&dir);
    let _ = apps::write_atomic(&dir.join("index.html"), html.as_bytes());
    let _ = apps::write(paths, &manifest);
    manifest
}

fn human_size(n: usize) -> String {
    if n < 1024 {
        format!("{n} 字节")
    } else if n < 1024 * 1024 {
        format!("{:.1} KB", n as f64 / 1024.0)
    } else {
        format!("{:.1} MB", n as f64 / 1024.0 / 1024.0)
    }
}

fn html_title(html: &str) -> Option<String> {
    let lower = html.to_ascii_lowercase();
    let open = lower.find("<title")?;
    let gt = html[open..].find('>')? + open + 1;
    let close = lower[gt..].find("</title>")? + gt;
    let title = html[gt..close].split_whitespace().collect::<Vec<_>>().join(" ");
    if title.is_empty() {
        None
    } else {
        Some(title)
    }
}

/// Bento 的标题优先从 `#bento-doc` 的 JSON 里读 —— 页面 `<title>` 常常是
/// 编辑器自己的名字（`bento/slides`），不是文档名。
fn bento_title(html: &str) -> Option<String> {
    let at = html.find("id=\"bento-doc\"")?;
    let gt = html[at..].find('>')? + at + 1;
    let end = (gt + 4096).min(html.len());
    let head = &html[gt..end];
    if let Some(p) = head.find("\"title\"") {
        let rest = &head[p + 7..];
        let colon = rest.find(':')?;
        let after = rest[colon + 1..].trim_start();
        if let Some(stripped) = after.strip_prefix('"') {
            if let Some(q) = stripped.find('"') {
                let raw = &stripped[..q];
                let title = unescape_json(raw);
                if !title.trim().is_empty() {
                    return Some(title.trim().to_string());
                }
            }
        }
    }
    html_title(html).filter(|t| t != "bento/slides")
}

fn unescape_json(s: &str) -> String {
    let quoted = format!("\"{s}\"");
    serde_json::from_str::<String>(&quoted).unwrap_or_else(|_| s.to_string())
}

/* ---------------- .capsule ---------------- */

fn import_capsule(
    conn: &Connection,
    paths: &Paths,
    file: &Path,
    display_name: &str,
) -> Result<Manifest, String> {
    let reader = Connection::open_with_flags(file, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|e| format!("打不开这个 .capsule: {e}"))?;

    let meta = read_key_value(&reader, "app_meta");
    let name = meta
        .get("app_name")
        .cloned()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| strip_ext(display_name, &[".capsule"]));
    let version = meta
        .get("app_version")
        .cloned()
        .unwrap_or_else(|| "1.0.0".into());

    let html = read_active_ui(&reader);
    if html.is_empty() {
        return Err("这个 .capsule 里没有可用的界面（app_ui 没有 is_active=1 的行）".into());
    }

    let storage = read_key_value(&reader, "doc_storage");
    let records = read_records(&reader);
    let bundle_assets = read_bundle_assets(&reader);

    let app_id = format!("capsule.app-{}", short_hash(&name));
    let is_first = !apps::is_installed(paths, &app_id);
    let previous = apps::read(paths, &app_id);

    let dir = paths.app_dir(&app_id);
    fs::create_dir_all(&dir).map_err(|e| format!("建应用目录失败: {e}"))?;
    apps::write_atomic(&dir.join("index.html"), html.as_bytes()).map_err(|e| e.to_string())?;

    let manifest = Manifest {
        app_id: app_id.clone(),
        name: name.clone(),
        version,
        entry: "index.html".into(),
        description: describe_bundle(storage.len(), records.len()),
        format: "capsule".into(),
        imported_at: now_iso(),
        content_hash: content_hash(&html),
        // 新包没声明 update_url 时沿用旧地址 —— 作者漏了参数，不能让这个应用
        // 从此再也检查不了更新（STD-002 R7）
        update_url: meta
            .get("update_url")
            .cloned()
            .filter(|s| !s.is_empty())
            .or_else(|| previous.map(|p| p.update_url))
            .unwrap_or_default(),
        origin: display_name.to_string(),
    };
    apps::write(paths, &manifest).map_err(|e| format!("写 manifest 失败: {e}"))?;

    // ---- 资产：文件每次重铺，行只在不存在时插 ----
    if !bundle_assets.is_empty() {
        let asset_dir = paths.asset_dir(&app_id);
        fs::create_dir_all(&asset_dir).map_err(|e| format!("建资产目录失败: {e}"))?;
        for asset in &bundle_assets {
            let id = bundle_asset_id(&asset.filename);
            if let Some(path) = crate::paths::safe_join(&asset_dir, &id) {
                let _ = fs::write(path, &asset.bytes);
            }
            let now = now_iso();
            let _ = conn.execute(
                "INSERT OR IGNORE INTO lian_assets
                   (app_id, _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted)
                 VALUES (?, ?, 'bundle', ?, ?, ?, ?, 0)",
                rusqlite::params![app_id, id, asset.mime, asset.bytes.len() as i64, now, now],
            );
        }
    }

    // ---- 随包结构化记录：行只在不存在时插 ----
    for record in &records {
        if crate::db::check_collection(&record.collection).is_err() {
            // 一条非法集合名不值得让整个应用导入失败
            continue;
        }
        let now = now_iso();
        let _ = conn.execute(
            "INSERT OR IGNORE INTO doc_records
               (app_id, collection, _id, _created_at, _updated_at, _deleted, data_json)
             VALUES (?, ?, ?, ?, ?, 0, ?)",
            rusqlite::params![app_id, record.collection, record.id, now, now, record.data_json],
        );
    }

    // ---- localStorage 只在首次导入时灌，之后归应用自己管 ----
    if is_first {
        for (k, v) in &storage {
            let _ = crate::docs::ls_set(conn, &app_id, k, v);
        }
    }

    Ok(manifest)
}

fn describe_bundle(storage: usize, records: usize) -> String {
    let mut parts = Vec::new();
    if storage > 0 {
        parts.push(format!("{storage} 项存档"));
    }
    if records > 0 {
        parts.push(format!("{records} 条记录"));
    }
    if parts.is_empty() {
        "Capsule 应用".into()
    } else {
        format!("带 {}", parts.join("、"))
    }
}

fn table_exists(conn: &Connection, table: &str) -> bool {
    conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table],
        |r| r.get::<_, i64>(0),
    )
    .map(|n| n > 0)
    .unwrap_or(false)
}

fn read_key_value(conn: &Connection, table: &str) -> HashMap<String, String> {
    if !table_exists(conn, table) {
        return HashMap::new();
    }
    // 表名来自内部常量，不是用户输入
    let sql = format!("SELECT key, value FROM {table}");
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return HashMap::new();
    };
    let rows = stmt.query_map([], |r| {
        Ok((
            r.get::<_, Option<String>>(0)?.unwrap_or_default(),
            r.get::<_, Option<String>>(1)?.unwrap_or_default(),
        ))
    });
    match rows {
        Ok(it) => it.flatten().collect(),
        Err(_) => HashMap::new(),
    }
}

fn read_active_ui(conn: &Connection) -> String {
    if !table_exists(conn, "app_ui") {
        return String::new();
    }
    conn.query_row(
        "SELECT html FROM app_ui WHERE is_active = 1 ORDER BY version DESC LIMIT 1",
        [],
        |r| r.get::<_, Option<String>>(0),
    )
    .ok()
    .flatten()
    .unwrap_or_default()
}

struct CapsuleRecord {
    collection: String,
    id: String,
    data_json: String,
}

fn read_records(conn: &Connection) -> Vec<CapsuleRecord> {
    if !table_exists(conn, "doc_records") {
        return Vec::new();
    }
    let Ok(mut stmt) = conn.prepare("SELECT collection, _id, data_json FROM doc_records") else {
        return Vec::new();
    };
    let rows = stmt.query_map([], |r| {
        Ok(CapsuleRecord {
            collection: r.get::<_, Option<String>>(0)?.unwrap_or_default(),
            id: r.get::<_, Option<String>>(1)?.unwrap_or_default(),
            data_json: r
                .get::<_, Option<String>>(2)?
                .unwrap_or_else(|| "{}".into()),
        })
    });
    match rows {
        Ok(it) => it.flatten().collect(),
        Err(_) => Vec::new(),
    }
}

struct BundleAsset {
    filename: String,
    mime: String,
    bytes: Vec<u8>,
}

fn read_bundle_assets(conn: &Connection) -> Vec<BundleAsset> {
    if !table_exists(conn, "app_assets") {
        return Vec::new();
    }
    let Ok(mut stmt) = conn.prepare("SELECT filename, mime_type, data FROM app_assets ORDER BY id")
    else {
        return Vec::new();
    };
    let rows = stmt.query_map([], |r| {
        Ok(BundleAsset {
            filename: r.get::<_, Option<String>>(0)?.unwrap_or_default(),
            mime: r
                .get::<_, Option<String>>(1)?
                .unwrap_or_else(|| "application/octet-stream".into()),
            bytes: r.get::<_, Option<Vec<u8>>>(2)?.unwrap_or_default(),
        })
    });
    match rows {
        Ok(it) => it.flatten().collect(),
        Err(_) => Vec::new(),
    }
}

/// `.capsule` 里的附件按文件名算 ID，这样重复导入同一个包不会产生新副本。
fn bundle_asset_id(filename: &str) -> String {
    let base = {
        let mut h: u32 = 5381;
        for unit in filename.encode_utf16() {
            h = h.wrapping_mul(33) ^ (unit as u32);
        }
        base36(h as u64)
    };
    let ext = filename
        .rsplit_once('.')
        .map(|(_, e)| e.to_ascii_lowercase())
        .unwrap_or_default();
    if ext.is_empty() {
        format!("asset_bundle_{base}")
    } else {
        format!("asset_bundle_{base}.{ext}")
    }
}

fn base36(mut n: u64) -> String {
    const DIGITS: &[u8] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    if n == 0 {
        return "0".into();
    }
    let mut buf = Vec::new();
    while n > 0 {
        buf.push(DIGITS[(n % 36) as usize]);
        n /= 36;
    }
    buf.reverse();
    String::from_utf8(buf).unwrap_or_default()
}
