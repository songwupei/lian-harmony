use std::fs;
use std::path::{Path, PathBuf};

use rusqlite::Connection;

use crate::apps;
use crate::paths::Paths;

/// 把应用导出成 `.capsule`（桌面版 Capsule 的单文件 SQLite 格式）。
///
/// 只有鸿蒙实现过这一块，桌面端照 `CapsuleExporter` 逐字复刻。两件事最容易
/// 做错，都写在下面：
///
/// 1. **DDL 必须逐字**，包括 `STRICT` / `WITHOUT ROWID`。少一个关键字，文件
///    还是能打开、表名也对，但 Capsule 那边会当成「长得像但不是」。
/// 2. **写完必须 `wal_checkpoint(TRUNCATE)`**。不 checkpoint 的话数据还在
///    `-wal` 里，导出的文件只有建表语句 —— 打开不报错，但是空的。
///
/// 已知缺口（和鸿蒙一致）：附件不导出。`app_assets` / `doc_assets` /
/// `doc_asset_blobs` 三张表建出来保持结构合法，但里面是空的。
const DDL: &str = r#"
CREATE TABLE app_meta (
  key TEXT PRIMARY KEY,
  value TEXT
) STRICT, WITHOUT ROWID;

CREATE TABLE app_permissions (
  permission TEXT PRIMARY KEY,
  reason TEXT
) STRICT, WITHOUT ROWID;

CREATE TABLE app_ui (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  version INTEGER NOT NULL DEFAULT 1,
  html TEXT NOT NULL,
  source_bundle TEXT,
  source_framework TEXT,
  created_at TEXT DEFAULT (datetime('now')),
  is_active INTEGER DEFAULT 1
) STRICT;

CREATE UNIQUE INDEX idx_app_ui_single_active ON app_ui(is_active) WHERE is_active = 1;

CREATE TABLE doc_records (
  collection TEXT NOT NULL,
  _id TEXT NOT NULL,
  data_json TEXT NOT NULL,
  PRIMARY KEY (collection, _id)
) STRICT;

CREATE TABLE doc_storage (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
) STRICT;

CREATE TABLE app_assets (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  filename TEXT NOT NULL UNIQUE,
  mime_type TEXT NOT NULL,
  data BLOB NOT NULL,
  size_bytes INTEGER,
  hash_sha256 TEXT,
  created_at TEXT DEFAULT (datetime('now'))
) STRICT;

CREATE TABLE doc_assets (
  id TEXT PRIMARY KEY,
  display_name TEXT,
  belongs_to TEXT,
  mime_type TEXT NOT NULL,
  size_bytes INTEGER,
  hash_sha256 TEXT,
  created_at TEXT DEFAULT (datetime('now'))
) STRICT, WITHOUT ROWID;

CREATE INDEX idx_doc_assets_belongs_to ON doc_assets(belongs_to);

CREATE TABLE doc_asset_blobs (
  id TEXT PRIMARY KEY,
  data BLOB NOT NULL
) STRICT;
"#;

fn temp_path(paths: &Paths, app_id: &str) -> PathBuf {
    paths.root().join(format!(".export-{app_id}.db"))
}

/// `data_json` 存的是 JSON 字符串字面量（`"..."`），`doc_storage` 要的是裸字符串。
fn unquote(data_json: &str) -> String {
    match serde_json::from_str::<serde_json::Value>(data_json) {
        Ok(serde_json::Value::String(s)) => s,
        _ => data_json.to_string(),
    }
}

/// 生成 `.capsule` 的字节。返回 `(字节, 摘要)`。
///
/// `conn` 是容器自己的库（只读地用），`paths` 用来定位应用代码。
pub fn build(conn: &Connection, paths: &Paths, app_id: &str) -> Result<(Vec<u8>, String), String> {
    let manifest = apps::read(paths, app_id).ok_or_else(|| "应用不存在".to_string())?;
    let html = fs::read_to_string(paths.app_dir(app_id).join(&manifest.entry))
        .map_err(|e| format!("读 {} 失败: {e}", manifest.entry))?;

    let tmp = temp_path(paths, app_id);
    cleanup(&tmp);

    let result = write_db(conn, app_id, &manifest, &html, &tmp).and_then(|()| {
        let bytes = fs::read(&tmp).map_err(|e| format!("读导出结果失败: {e}"))?;
        // 完整性断言：文件必须装得下 HTML 本身
        if bytes.len() <= html.len() {
            return Err(format!(
                "打包结果不完整（文件 {} 字节，装不下 {} 字节的内容）",
                bytes.len(),
                html.len()
            ));
        }
        Ok(bytes)
    });
    cleanup(&tmp);
    let bytes = result?;

    let storage: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM doc_records
              WHERE app_id = ? AND collection = 'capsule_localstorage' AND _deleted = 0",
            [app_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let records: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM doc_records
              WHERE app_id = ? AND collection <> 'capsule_localstorage' AND _deleted = 0",
            [app_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let mut summary = format!("{storage} 项存档");
    if records > 0 {
        summary.push_str(&format!(" + {records} 条记录"));
    }

    Ok((bytes, summary))
}

fn write_db(
    src: &Connection,
    app_id: &str,
    manifest: &apps::Manifest,
    html: &str,
    tmp: &Path,
) -> Result<(), String> {
    let db = Connection::open(tmp).map_err(|e| format!("建临时库失败: {e}"))?;
    db.execute_batch(DDL).map_err(|e| format!("建表失败: {e}"))?;

    // ---- app_meta ----
    // datetime(importedAt) 认不了带 Z 的 ISO 时回退到 now，不让 created_at 变成 NULL
    let created_at: String = db
        .query_row(
            "SELECT COALESCE(datetime(?1), datetime('now'))",
            [&manifest.imported_at],
            |r| r.get(0),
        )
        .unwrap_or_default();
    let updated_at: String = db
        .query_row("SELECT datetime('now')", [], |r| r.get(0))
        .unwrap_or_default();
    for (key, value) in [
        ("created_at", created_at.as_str()),
        ("app_name", manifest.name.as_str()),
        ("app_version", manifest.version.as_str()),
        ("schema_version", "9"),
        ("ui_version", "1"),
        ("updated_at", updated_at.as_str()),
    ] {
        db.execute(
            "INSERT INTO app_meta (key, value) VALUES (?1, ?2)",
            rusqlite::params![key, value],
        )
        .map_err(|e| format!("写 app_meta 失败: {e}"))?;
    }

    // ---- app_ui ----
    db.execute(
        "INSERT INTO app_ui (version, html, is_active) VALUES (1, ?1, 1)",
        [html],
    )
    .map_err(|e| format!("写 app_ui 失败: {e}"))?;

    // ---- doc_storage（localStorage 镜像，解一层引号）----
    {
        let mut stmt = src
            .prepare(
                "SELECT _id, data_json FROM doc_records
                  WHERE app_id = ? AND collection = 'capsule_localstorage' AND _deleted = 0",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([app_id], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
            })
            .map_err(|e| e.to_string())?;
        for row in rows.flatten() {
            db.execute(
                "INSERT OR REPLACE INTO doc_storage (key, value) VALUES (?1, ?2)",
                rusqlite::params![row.0, unquote(&row.1)],
            )
            .map_err(|e| format!("写 doc_storage 失败: {e}"))?;
        }
    }

    // ---- doc_records（排除 localStorage 镜像）----
    {
        let mut stmt = src
            .prepare(
                "SELECT collection, _id, data_json FROM doc_records
                  WHERE app_id = ? AND _deleted = 0 AND collection <> 'capsule_localstorage'",
            )
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([app_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })
            .map_err(|e| e.to_string())?;
        for row in rows.flatten() {
            db.execute(
                "INSERT OR REPLACE INTO doc_records (collection, _id, data_json)
                 VALUES (?1, ?2, ?3)",
                rusqlite::params![row.0, row.1, row.2],
            )
            .map_err(|e| format!("写 doc_records 失败: {e}"))?;
        }
    }

    // ---- 收尾 ----
    let _ = db.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get::<_, i64>(0));
    drop(db);
    // 读整份字节时不能有 -wal / -shm 陪着
    let _ = fs::remove_file(format!("{}-wal", tmp.display()));
    let _ = fs::remove_file(format!("{}-shm", tmp.display()));
    Ok(())
}

fn cleanup(tmp: &Path) {
    let _ = fs::remove_file(tmp);
    let _ = fs::remove_file(format!("{}-wal", tmp.display()));
    let _ = fs::remove_file(format!("{}-shm", tmp.display()));
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Fixture {
        root: PathBuf,
        paths: Paths,
        conn: Connection,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    fn fixture() -> Fixture {
        let root = std::env::temp_dir().join(format!(
            "lian-capsule-test-{}-{}",
            std::process::id(),
            crate::ids::new_id()
        ));
        let _ = fs::remove_dir_all(&root);
        let paths = Paths::new(root.clone()).unwrap();
        let app_id = "html.app-test";
        let app_dir = paths.app_dir(app_id);
        fs::create_dir_all(&app_dir).unwrap();
        fs::write(app_dir.join("index.html"), "<!doctype html><title>T</title>").unwrap();
        apps::write(
            &paths,
            &apps::Manifest {
                app_id: app_id.into(),
                name: "测试".into(),
                version: "1.0.0".into(),
                entry: "index.html".into(),
                description: String::new(),
                format: "html".into(),
                imported_at: "2026-01-01T00:00:00.000Z".into(),
                content_hash: String::new(),
                update_url: String::new(),
                origin: String::new(),
            },
        )
        .unwrap();

        let conn = crate::db::open(&paths.db_file()).unwrap();
        conn.execute(
            "INSERT INTO doc_records
               (app_id,collection,_id,_created_at,_updated_at,_deleted,data_json)
             VALUES (?1,'capsule_localstorage','k',
                     '2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z',0,'\"v\"')",
            [app_id],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO doc_records
               (app_id,collection,_id,_created_at,_updated_at,_deleted,data_json)
             VALUES (?1,'items','r1',
                     '2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z',0,
                     '{\"_id\":\"r1\",\"title\":\"t\"}')",
            [app_id],
        )
        .unwrap();

        Fixture { root, paths, conn }
    }

    #[test]
    fn capsule_round_trip() {
        let f = fixture();
        let (bytes, summary) = build(&f.conn, &f.paths, "html.app-test").unwrap();
        assert!(summary.contains("1 项存档"), "{summary}");

        let out = f.root.join("out.capsule");
        fs::write(&out, &bytes).unwrap();

        // 三张关键表都有内容，且 doc_storage 解掉了 JSON 引号
        let check = Connection::open(&out).unwrap();
        let html: String = check
            .query_row("SELECT html FROM app_ui WHERE is_active = 1", [], |r| r.get(0))
            .unwrap();
        assert!(html.contains("<!doctype html>"));
        let storage: String = check
            .query_row("SELECT value FROM doc_storage WHERE key='k'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(storage, "v");
        let n: i64 = check
            .query_row("SELECT COUNT(*) FROM doc_records", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 1);

        // 必须能被我们自己的导入器读回来（和手机端同一套判定）
        let manifest = crate::import::import_file(&f.conn, &f.paths, &out, "out.capsule").unwrap();
        assert_eq!(manifest.format, "capsule");
    }
}
