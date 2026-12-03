use std::fs;

use base64::Engine;
use rusqlite::Connection;
use serde_json::Value;

use crate::db::ASSETS_TABLE;
use crate::ids::{new_asset_id, now_iso};
use crate::paths::{safe_join, Paths};

/// 单个资产上限。桥接只传字符串，二进制走 base64 会膨胀 33%，太大容易 OOM。
const MAX_ASSET_BYTES: usize = 20 * 1024 * 1024;

/// 扩展名白名单，同时决定 assetId 的后缀 —— `lian://` 路由靠路径后缀推 MIME，
/// 不带后缀 `<img>` 会收到 application/octet-stream 而显示不出来。
fn valid_ext(ext: &str) -> bool {
    !ext.is_empty() && ext.len() <= 8 && ext.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
}

fn json_text(v: &Value) -> String {
    serde_json::to_string(v).unwrap_or_else(|_| "null".into())
}

/// 资产的 URL。手机端是 `lian://asset/<id>`，桌面端把 appId 带进路径 ——
/// 桌面的自定义协议只有一个 host，资产又必须按应用隔离，所以隔离信息
/// 只能放在路径里。应用侧拿到的都是 `assets.getUrl()` 的返回值，不拼 URL。
pub fn asset_url(app_id: &str, id: &str) -> String {
    format!("lian://localhost/asset/{app_id}/{id}")
}

fn parse(payload: &str) -> Result<serde_json::Map<String, Value>, String> {
    let v: Value = serde_json::from_str(payload).map_err(|e| format!("载荷不是合法 JSON: {e}"))?;
    match v {
        Value::Object(m) => Ok(m),
        _ => Err("载荷必须是一个 JSON 对象".into()),
    }
}

pub fn add(
    conn: &Connection,
    paths: &Paths,
    app_id: &str,
    payload: &str,
) -> Result<String, String> {
    let p = parse(payload)?;
    let belongs_to = p.get("belongsTo").and_then(Value::as_str).unwrap_or("");
    let mime = p
        .get("mime")
        .and_then(Value::as_str)
        .unwrap_or("application/octet-stream");
    let ext = p
        .get("ext")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();
    let data = p
        .get("data")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少字符串字段: data".to_string())?;

    if !ext.is_empty() && !valid_ext(&ext) {
        return Err(format!("扩展名非法: {ext}"));
    }
    // 先按 base64 长度粗算，避免解出一个巨大 buffer 才发现超限
    if data.len() / 4 * 3 > MAX_ASSET_BYTES {
        return Err(format!(
            "资产超过 {}MB 上限",
            MAX_ASSET_BYTES / 1024 / 1024
        ));
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data)
        .map_err(|e| format!("base64 解码失败: {e}"))?;
    if bytes.len() > MAX_ASSET_BYTES {
        return Err(format!(
            "资产超过 {}MB 上限",
            MAX_ASSET_BYTES / 1024 / 1024
        ));
    }

    let base = new_asset_id();
    let id = if ext.is_empty() {
        base
    } else {
        format!("{base}.{ext}")
    };

    let dir = paths.asset_dir(app_id);
    fs::create_dir_all(&dir).map_err(|e| format!("建资产目录失败: {e}"))?;
    let file = safe_join(&dir, &id).ok_or_else(|| "资产 ID 非法".to_string())?;
    fs::write(&file, &bytes).map_err(|e| format!("写资产失败: {e}"))?;

    // created_at 和 _updated_at 必须一起写：同步靠 _updated_at 判胜负，
    // 留空的话这一行在所有比较里都是最旧的，永远输给云端任何版本。
    let now = now_iso();
    conn.execute(
        &format!(
            "INSERT INTO {ASSETS_TABLE}
               (app_id, _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6, 0)"
        ),
        rusqlite::params![app_id, id, belongs_to, mime, bytes.len() as i64, now],
    )
    .map_err(|e| format!("assets.add: {e}"))?;

    Ok(format!(
        "{{\"id\":{},\"url\":{}}}",
        json_text(&Value::String(id.clone())),
        json_text(&Value::String(asset_url(app_id, &id)))
    ))
}

pub fn list(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse(payload)?;
    let belongs_to = p.get("belongsTo").and_then(Value::as_str);

    let mut sql = format!(
        "SELECT _id, belongs_to, mime, bytes FROM {ASSETS_TABLE} WHERE app_id = ? AND _deleted = 0"
    );
    let mut args: Vec<rusqlite::types::Value> =
        vec![rusqlite::types::Value::Text(app_id.into())];
    if let Some(b) = belongs_to {
        sql.push_str(" AND belongs_to = ?");
        args.push(rusqlite::types::Value::Text(b.into()));
    }
    // created_at 相同是常态（同一批导入），再按 rowid 排才稳定
    sql.push_str(" ORDER BY created_at ASC, rowid ASC");

    let mut stmt = conn.prepare(&sql).map_err(|e| format!("assets.list: {e}"))?;
    let rows = stmt
        .query_map(rusqlite::params_from_iter(args.iter()), |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
            ))
        })
        .map_err(|e| format!("assets.list: {e}"))?;

    let mut items = Vec::new();
    for row in rows {
        let (id, bt, mime, bytes) = row.map_err(|e| format!("assets.list: {e}"))?;
        items.push(format!(
            "{{\"id\":{},\"url\":{},\"belongsTo\":{},\"mime\":{},\"bytes\":{}}}",
            json_text(&Value::String(id.clone())),
            json_text(&Value::String(asset_url(app_id, &id))),
            json_text(&Value::String(bt.unwrap_or_default())),
            json_text(&Value::String(mime)),
            bytes
        ));
    }
    Ok(format!("[{}]", items.join(",")))
}

pub fn get_meta(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse(payload)?;
    let id = p
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少字符串字段: id".to_string())?;

    let mut stmt = conn
        .prepare(&format!(
            "SELECT _id, belongs_to, mime, bytes FROM {ASSETS_TABLE}
              WHERE app_id = ? AND _id = ? AND _deleted = 0"
        ))
        .map_err(|e| format!("assets.getMeta: {e}"))?;
    let mut rows = stmt
        .query_map(rusqlite::params![app_id, id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, i64>(3)?,
            ))
        })
        .map_err(|e| format!("assets.getMeta: {e}"))?;

    match rows.next() {
        Some(Ok((id, bt, mime, bytes))) => Ok(format!(
            "{{\"id\":{},\"url\":{},\"belongsTo\":{},\"mime\":{},\"bytes\":{}}}",
            json_text(&Value::String(id.clone())),
            json_text(&Value::String(asset_url(app_id, &id))),
            json_text(&Value::String(bt.unwrap_or_default())),
            json_text(&Value::String(mime)),
            bytes
        )),
        Some(Err(e)) => Err(format!("assets.getMeta: {e}")),
        None => Ok("null".into()),
    }
}

pub fn read_bytes(
    conn: &Connection,
    paths: &Paths,
    app_id: &str,
    payload: &str,
) -> Result<String, String> {
    let p = parse(payload)?;
    let id = p
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少字符串字段: id".to_string())?;

    // 墓碑行读不出内容 —— 文件已经被删了
    let deleted: i64 = conn
        .query_row(
            &format!("SELECT _deleted FROM {ASSETS_TABLE} WHERE app_id = ? AND _id = ?"),
            rusqlite::params![app_id, id],
            |r| r.get(0),
        )
        .unwrap_or(1);
    if deleted != 0 {
        return Ok("null".into());
    }

    let dir = paths.asset_dir(app_id);
    let Some(file) = safe_join(&dir, id) else {
        return Ok("null".into());
    };
    let Ok(bytes) = fs::read(file) else {
        return Ok("null".into());
    };
    Ok(format!(
        "{{\"dataBase64\":{}}}",
        json_text(&Value::String(
            base64::engine::general_purpose::STANDARD.encode(bytes)
        ))
    ))
}

pub fn delete(conn: &Connection, paths: &Paths, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse(payload)?;
    let id = p
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少字符串字段: id".to_string())?;
    delete_file(paths, app_id, id);
    conn.execute(
        &format!(
            "UPDATE {ASSETS_TABLE} SET _deleted = 1, _updated_at = ?
              WHERE app_id = ? AND _id = ?"
        ),
        rusqlite::params![now_iso(), app_id, id],
    )
    .map_err(|e| format!("assets.delete: {e}"))?;
    Ok("true".into())
}

pub fn delete_all(
    conn: &Connection,
    paths: &Paths,
    app_id: &str,
    payload: &str,
) -> Result<String, String> {
    let p = parse(payload)?;
    let belongs_to = p
        .get("belongsTo")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少字符串字段: belongsTo".to_string())?;

    let mut stmt = conn
        .prepare(&format!(
            "SELECT _id FROM {ASSETS_TABLE} WHERE app_id = ? AND belongs_to = ?"
        ))
        .map_err(|e| format!("assets.deleteAll: {e}"))?;
    let ids: Vec<String> = stmt
        .query_map(rusqlite::params![app_id, belongs_to], |r| r.get(0))
        .map_err(|e| format!("assets.deleteAll: {e}"))?
        .flatten()
        .collect();
    drop(stmt);

    // 文件先删，行后改：反过来一旦中途失败，就成了「文件在但没人知道」的垃圾
    for id in &ids {
        delete_file(paths, app_id, id);
    }
    conn.execute(
        &format!(
            "UPDATE {ASSETS_TABLE} SET _deleted = 1, _updated_at = ?
              WHERE app_id = ? AND belongs_to = ?"
        ),
        rusqlite::params![now_iso(), app_id, belongs_to],
    )
    .map_err(|e| format!("assets.deleteAll: {e}"))?;

    Ok(ids.len().to_string())
}

/// 文件不存在不算失败 —— 目标状态已经达成。
fn delete_file(paths: &Paths, app_id: &str, id: &str) {
    let dir = paths.asset_dir(app_id);
    if let Some(file) = safe_join(&dir, id) {
        let _ = fs::remove_file(file);
    }
}
