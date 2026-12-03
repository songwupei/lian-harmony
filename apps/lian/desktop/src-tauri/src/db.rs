use std::path::Path;

use rusqlite::Connection;

/// 资产元数据（二进制在文件系统）。导入/同步/桥接都写这张表，抽成常量
/// 避免三处各写一个字符串、改一处漏两处。
pub const ASSETS_TABLE: &str = "lian_assets";
/// 应用级键值（localStorage 之外的小配置）。
pub const APP_META: &str = "app_meta";

/// 表结构版本。以后加列时在这里 +1，并在 `migrate` 里补 ALTER。
const SCHEMA_VERSION: i64 = 1;

pub fn open(path: &Path) -> rusqlite::Result<Connection> {
    let conn = Connection::open(path)?;
    // WAL：读写不互相阻塞，容器里同时有「应用在写」和「首页在列应用」。
    conn.pragma_update(None, "journal_mode", "WAL")?;
    conn.pragma_update(None, "synchronous", "NORMAL")?;
    conn.pragma_update(None, "foreign_keys", "OFF")?;
    migrate(&conn)?;
    Ok(conn)
}

fn migrate(conn: &Connection) -> rusqlite::Result<()> {
    let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version >= SCHEMA_VERSION {
        return Ok(());
    }

    // 与 Android `LianDatabase` 完全一致。**不要在这里自作主张改列名或
    // 加列**：同步快照是按行导出的，两端表结构不同就意味着同一份数据在
    // 手机上能读、在桌面上读不出来。
    conn.execute_batch(
        r#"
        CREATE TABLE IF NOT EXISTS doc_records (
            app_id      TEXT NOT NULL,
            collection  TEXT NOT NULL,
            _id         TEXT NOT NULL,
            _created_at TEXT NOT NULL,
            _updated_at TEXT NOT NULL,
            _deleted    INTEGER NOT NULL DEFAULT 0,
            data_json   TEXT NOT NULL,
            PRIMARY KEY (app_id, collection, _id)
        );
        CREATE INDEX IF NOT EXISTS idx_doc_scope ON doc_records (app_id, collection);
        CREATE INDEX IF NOT EXISTS idx_doc_scope_live ON doc_records (app_id, collection, _deleted);

        CREATE TABLE IF NOT EXISTS lian_assets (
            app_id      TEXT NOT NULL,
            _id         TEXT NOT NULL,
            belongs_to  TEXT,
            mime        TEXT NOT NULL,
            bytes       INTEGER NOT NULL DEFAULT 0,
            created_at  TEXT NOT NULL,
            _updated_at TEXT NOT NULL DEFAULT '',
            _deleted    INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (app_id, _id)
        );
        CREATE INDEX IF NOT EXISTS idx_asset_belongs ON lian_assets (app_id, belongs_to);

        CREATE TABLE IF NOT EXISTS lian_permissions (
            app_id     TEXT NOT NULL,
            permission TEXT NOT NULL,
            reason     TEXT NOT NULL DEFAULT '',
            granted    INTEGER NOT NULL DEFAULT 0,
            asked_at   TEXT,
            PRIMARY KEY (app_id, permission)
        );

        CREATE TABLE IF NOT EXISTS app_meta (
            app_id TEXT NOT NULL,
            key    TEXT NOT NULL,
            value  TEXT NOT NULL,
            PRIMARY KEY (app_id, key)
        );

        CREATE TABLE IF NOT EXISTS sync_state (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        "#,
    )?;

    conn.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    Ok(())
}

/// 集合名：字母开头，字母/数字/下划线，最长 32。
///
/// **允许大写**：桌面版 Capsule 导出的应用里有驼峰集合名（`timeEntries`），
/// 只认小写会让这类应用在打开的第一秒就抛错。集合名只作为绑定参数进 SQL，
/// 没有注入面。
pub fn check_collection(name: &str) -> Result<(), String> {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() > 32 {
        return Err(format!("集合名长度非法: {name}"));
    }
    if !(bytes[0] as char).is_ascii_alphabetic() {
        return Err(format!("集合名必须以字母开头: {name}"));
    }
    if !bytes
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || *b == b'_')
    {
        return Err(format!("集合名只能含字母、数字、下划线: {name}"));
    }
    // `capsule_` 是容器自己用的（localStorage 镜像、同步簿记）
    if name.starts_with("capsule_") {
        return Err(format!("集合名前缀 capsule_ 为容器保留: {name}"));
    }
    Ok(())
}

/// 测试用：在内存库上跑同一套迁移。
#[cfg(test)]
pub fn open_in_memory_for_test(conn: &Connection) {
    migrate(conn).expect("迁移失败");
}

/// 权限的中文说明。写进 `lian_permissions.reason`，权限页直接展示。
pub fn permission_reason(permission: &str) -> &'static str {
    match permission {
        "network" => "访问网络",
        "ai" => "使用 AI 功能",
        _ => "应用声明的权限",
    }
}

/// 已授予的权限名。
pub fn granted_permissions(conn: &Connection, app_id: &str) -> Vec<String> {
    let mut stmt = match conn.prepare(
        "SELECT permission FROM lian_permissions WHERE app_id = ? AND granted = 1 ORDER BY permission",
    ) {
        Ok(s) => s,
        Err(_) => return Vec::new(),
    };
    let rows = stmt.query_map([app_id], |r| r.get::<_, String>(0));
    match rows {
        Ok(it) => it.filter_map(|r| r.ok()).collect(),
        Err(_) => Vec::new(),
    }
}

pub fn is_granted(conn: &Connection, app_id: &str, permission: &str) -> bool {
    conn.query_row(
        "SELECT granted FROM lian_permissions WHERE app_id = ? AND permission = ?",
        [app_id, permission],
        |r| r.get::<_, i64>(0),
    )
    .map(|v| v != 0)
    .unwrap_or(false)
}

pub fn set_permission(
    conn: &Connection,
    app_id: &str,
    permission: &str,
    granted: bool,
) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT INTO lian_permissions (app_id, permission, reason, granted, asked_at)
         VALUES (?1, ?2, ?5, ?3, ?4)
         ON CONFLICT(app_id, permission) DO UPDATE SET granted = ?3, asked_at = ?4",
        rusqlite::params![
            app_id,
            permission,
            if granted { 1 } else { 0 },
            crate::ids::now_iso(),
            permission_reason(permission)
        ],
    )?;
    Ok(())
}
