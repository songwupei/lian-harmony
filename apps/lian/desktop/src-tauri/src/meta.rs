use rusqlite::Connection;
use serde_json::Value;

use crate::apps;
use crate::db::APP_META;
use crate::ids::now_iso;
use crate::paths::Paths;

fn json_text(v: &Value) -> String {
    serde_json::to_string(v).unwrap_or_else(|_| "null".into())
}

fn parse(payload: &str) -> Result<serde_json::Map<String, Value>, String> {
    let v: Value = serde_json::from_str(payload).map_err(|e| format!("载荷不是合法 JSON: {e}"))?;
    match v {
        Value::Object(m) => Ok(m),
        _ => Err("载荷必须是一个 JSON 对象".into()),
    }
}

/// 读出全部键值。返回字符串映射 —— 和手机端 `meta.get()` 的形状一致。
pub fn get_all(conn: &Connection, app_id: &str) -> Result<String, String> {
    let mut stmt = conn
        .prepare(&format!(
            "SELECT key, value FROM {APP_META} WHERE app_id = ? ORDER BY key"
        ))
        .map_err(|e| format!("meta.get: {e}"))?;
    let rows = stmt
        .query_map([app_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .map_err(|e| format!("meta.get: {e}"))?;
    let mut map = serde_json::Map::new();
    for row in rows {
        let (k, v) = row.map_err(|e| format!("meta.get: {e}"))?;
        map.insert(k, Value::String(v));
    }
    Ok(Value::Object(map).to_string())
}

/// `{ key, value }`。值不是字符串时 `JSON.stringify` 成文本再存 ——
/// `meta.get()` 交给应用的永远是字符串映射。
pub fn set(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse(payload)?;
    let key = p
        .get("key")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少字符串字段: key".to_string())?;
    let raw = p.get("value").cloned().unwrap_or(Value::Null);
    let value = match raw {
        Value::String(s) => s,
        other => other.to_string(),
    };
    conn.execute(
        &format!(
            "INSERT INTO {APP_META} (app_id, key, value) VALUES (?1, ?2, ?3)
             ON CONFLICT(app_id, key) DO UPDATE SET value = ?3"
        ),
        rusqlite::params![app_id, key, value],
    )
    .map_err(|e| format!("meta.set: {e}"))?;

    // 影子时间戳。应用自己的 meta 里没有时间信息，同步层拿不到「这个键是
    // 什么时候写的」，LWW 就无从谈起。**绝不能塞进应用那份 meta 里** ——
    // `meta.get()` 把整个对象交给应用，多出来的键应用看得见。
    let _ = crate::sync_state_set(
        conn,
        &format!("metaTs.{app_id}.{key}"),
        &now_iso(),
    );
    Ok("true".into())
}

pub fn remove(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse(payload)?;
    let key = p
        .get("key")
        .and_then(Value::as_str)
        .ok_or_else(|| "缺少字符串字段: key".to_string())?;
    conn.execute(
        &format!("DELETE FROM {APP_META} WHERE app_id = ? AND key = ?"),
        rusqlite::params![app_id, key],
    )
    .map_err(|e| format!("meta.remove: {e}"))?;
    // 删也要记时间戳：值没了但时间戳还在，另一台设备才不会拿它那份旧值
    // 把它覆盖回来（墓碑靠时间戳传播）。
    let _ = crate::sync_state_set(
        conn,
        &format!("metaTs.{app_id}.{key}"),
        &now_iso(),
    );
    Ok("true".into())
}

/// 应用把自己的界面交给宿主，同时声明它需要哪些权限。
///
/// 权限「只增不改」：这里只登记应用**声明**了什么，不替用户授权。
/// 授权在权限页由用户点，CSP 按已授予的算。
pub fn inject_ui(
    conn: &Connection,
    paths: &Paths,
    app_id: &str,
    payload: &str,
) -> Result<String, String> {
    let p = parse(payload)?;
    let html = p
        .get("html")
        .and_then(Value::as_str)
        .ok_or_else(|| "meta.injectUi 需要一段 HTML".to_string())?;
    if html.is_empty() {
        return Err("界面内容是空的".into());
    }

    // ---- 1. 写界面 ----
    let path = paths.app_dir(app_id).join("index.html");
    apps::write_atomic(&path, html.as_bytes()).map_err(|e| format!("写界面失败: {e}"))?;

    // 界面换了就是代码换了。不更新指纹的话，同步会一直认为「代码没变」，
    // 这台设备上改的新界面永远推不上去（CONTRACT.md 附录 C9）。
    if let Some(mut manifest) = apps::read(paths, app_id) {
        manifest.content_hash = crate::ids::content_hash(html);
        let _ = apps::write(paths, &manifest);
    }

    // ---- 2. 记权限（只增不改）----
    let mut added = Vec::new();
    if let Some(Value::Array(items)) = p.get("permissions") {
        for item in items {
            let Some(name) = item.as_str() else { continue };
            if !valid_permission(name) {
                continue;
            }
            let exists: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM lian_permissions WHERE app_id = ? AND permission = ?",
                    rusqlite::params![app_id, name],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            if exists == 0 {
                let _ = conn.execute(
                    "INSERT INTO lian_permissions (app_id, permission, reason, granted, asked_at)
                     VALUES (?, ?, '', 0, ?)",
                    rusqlite::params![app_id, name, now_iso()],
                );
                added.push(name.to_string());
            }
        }
    }

    // ---- 3. 挑出容器给不了的 ----
    let unavailable: Vec<&str> = added
        .iter()
        .map(String::as_str)
        .filter(|n| !known_permission(n))
        .collect();

    Ok(format!(
        "{{\"newPermissions\":{},\"unavailable\":{}}}",
        json_text(&Value::Array(
            added.iter().cloned().map(Value::String).collect()
        )),
        json_text(&Value::Array(
            unavailable.iter().map(|s| Value::String(s.to_string())).collect()
        ))
    ))
}

/// 容器认识、且能落到执行层的权限名。
///
/// 现在只有 `network` 这一项是**真有约束力**的：它直接决定 CSP 的
/// `connect-src`。别的名字先接受声明，但不会有实际效果 ——
/// 与其假装支持，不如在设置页标成「这个版本不支持」。
pub fn known_permission(name: &str) -> bool {
    matches!(name, "network")
}

fn valid_permission(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '_')
}
