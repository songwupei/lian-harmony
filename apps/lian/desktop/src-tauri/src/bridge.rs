use std::fs;

use base64::Engine;
use rusqlite::Connection;
use tauri::AppHandle;
use tauri_plugin_dialog::DialogExt;

use crate::paths::Paths;
use crate::{assets, docs, meta};

/// 桥接的统一入口：**永远返回一个信封字符串，永远不抛**。
///
/// 手机端 `dispatch` 的注释解释过原因：bridge 方法本身出意外时，如果异常
/// 直接冒上去，H5 侧的回调永远不会来，只能等到 30 秒超时 —— 代码是对的、
/// 界面是空的，排查起来极其痛苦。
pub fn dispatch(
    conn: &Connection,
    paths: &Paths,
    app_id: &str,
    method: &str,
    payload: &str,
) -> String {
    let result = match method {
        "collectionInsert" => docs::insert(conn, app_id, payload),
        "collectionFind" => docs::find(conn, app_id, payload),
        "collectionFindOne" => docs::find_one(conn, app_id, payload),
        "collectionUpdate" => docs::update(conn, app_id, payload),
        "collectionDelete" => docs::delete(conn, app_id, payload),
        "collectionCount" => docs::count(conn, app_id, payload),
        "collectionCollections" => docs::collections(conn, app_id),

        "assetAdd" => assets::add(conn, paths, app_id, payload),
        "assetList" => assets::list(conn, app_id, payload),
        "assetGetMeta" => assets::get_meta(conn, app_id, payload),
        "assetReadBytes" => assets::read_bytes(conn, paths, app_id, payload),
        "assetDelete" => assets::delete(conn, paths, app_id, payload),
        "assetDeleteAll" => assets::delete_all(conn, paths, app_id, payload),

        "metaGetAll" => meta::get_all(conn, app_id),
        "metaSet" => meta::set(conn, app_id, payload),
        "metaRemove" => meta::remove(conn, app_id, payload),
        "metaInjectUi" => meta::inject_ui(conn, paths, app_id, payload),

        "lsSet" => ls_payload(payload, |key, value| docs::ls_set(conn, app_id, key, value))
            .map(|_| "true".to_string()),
        "lsRemove" => ls_payload(payload, |key, _| docs::ls_remove(conn, app_id, key))
            .map(|_| "true".to_string()),
        "lsClear" => docs::ls_clear(conn, app_id).map(|_| "true".to_string()),

        "diagnostics" => Ok(diagnostics(conn, app_id)),

        // 页面里的未捕获错误 —— 只记日志，不改变页面行为。
        // 没有这一条，页面报错在设备上完全不可见（ArkWeb/WebView 的 console
        // 不进系统日志），排「界面只渲染了静态壳」那类问题时只能靠猜。
        "pageError" => {
            eprintln!("[lian][page][{app_id}] {payload}");
            Ok("null".into())
        }

        // 需要 AppHandle（弹系统保存框），由 lib.rs 在进入 dispatch 前拦掉
        "fileSave" => Err("fileSave 必须走异步通道".into()),
        "bentoApplyRuntime" => Err("bentoApplyRuntime 必须走异步通道".into()),

        other => Err(format!("未知的桥接方法: {other}")),
    };

    match result {
        Ok(data) => format!("{{\"ok\":true,\"data\":{data}}}"),
        Err(message) => format!(
            "{{\"ok\":false,\"error\":{},\"message\":{}}}",
            json_str(error_code(method)),
            json_str(&message)
        ),
    }
}

fn ls_payload<F>(payload: &str, f: F) -> Result<String, String>
where
    F: FnOnce(&str, &str) -> Result<(), String>,
{
    let v: serde_json::Value =
        serde_json::from_str(payload).map_err(|e| format!("载荷不是合法 JSON: {e}"))?;
    let obj = v
        .as_object()
        .ok_or_else(|| "载荷必须是一个 JSON 对象".to_string())?;
    let key = obj
        .get("key")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "缺少字符串字段: key".to_string())?;
    let value = obj.get("value").and_then(|v| v.as_str()).unwrap_or("");
    f(key, value)?;
    Ok("true".into())
}

/// 桥接方法 → 对外错误码。跟鸿蒙的细粒度口径（见 CONTRACT.md 附录 A）：
/// 应用只判断 `ok` 时不受影响，排障时能一眼看出是哪一层报的。
fn error_code(method: &str) -> &'static str {
    match method {
        "collectionInsert" => "collection.insert",
        "collectionFind" => "collection.find",
        "collectionFindOne" => "collection.findOne",
        "collectionUpdate" => "collection.update",
        "collectionDelete" => "collection.delete",
        "collectionCount" => "collection.count",
        "collectionCollections" => "collection.collections",
        "assetAdd" => "assets.add",
        "assetList" => "assets.list",
        "assetGetMeta" => "assets.getMeta",
        "assetReadBytes" => "assets.readBytes",
        "assetDelete" => "assets.delete",
        "assetDeleteAll" => "assets.deleteAll",
        "metaGetAll" => "meta.get",
        "metaSet" => "meta.set",
        "metaRemove" => "meta.remove",
        "metaInjectUi" => "meta.injectUi",
        "lsSet" => "localStorage.set",
        "lsRemove" => "localStorage.removeItem",
        "lsClear" => "localStorage.clear",
        "fileSave" => "bad_request",
        "bentoApplyRuntime" => "bad_request",
        _ => "bridge_error",
    }
}

fn json_str(s: &str) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into())
}

/// SQLite/JSON1 能力自检。
///
/// `json_extract` 是否可用是整套存储方案的命门 —— 它属于 JSON1 扩展，需要
/// 编译期开启。bundled SQLite 默认带，但这行探针让「装机第一分钟」就能看到
/// 答案，而不是等业务逻辑莫名其妙出错。
fn diagnostics(conn: &Connection, app_id: &str) -> String {
    let mut checks: Vec<String> = Vec::new();

    checks.push(check(
        conn,
        "json_extract",
        "SELECT json_extract('{\"a\":1}','$.a')",
        |v| {
            if v == "1" {
                "ok(1)".into()
            } else {
                format!("意外: {v}")
            }
        },
    ));

    // 类型保真：数字必须排在字符串前面，否则数值比较会静默把字符串算进去
    checks.push(check(
        conn,
        "json 类型保真",
        "SELECT (json_extract('{\"n\":3}','$.n') < json_extract('{\"s\":\"高\"}','$.s'))",
        |v| {
            if v == "1" {
                "ok(数字<字符串)".into()
            } else {
                "失败: 比较结果与 SQLite 类型序不符".into()
            }
        },
    ));

    checks.push(check(
        conn,
        "json_patch",
        "SELECT json_extract(json_patch('{\"a\":1}','{\"b\":2}'),'$.b')",
        |v| {
            if v == "2" {
                "ok".into()
            } else {
                "失败".into()
            }
        },
    ));

    checks.push(check(
        conn,
        "changes()",
        "SELECT changes()",
        |_| "ok".into(),
    ));

    let db_version: String = conn
        .query_row("SELECT sqlite_version()", [], |r| r.get(0))
        .unwrap_or_else(|_| "?".into());
    checks.push(format!("sqlite: {db_version}"));

    format!(
        "{{\"appId\":{},\"platform\":\"desktop\",\"os\":{},\"checks\":[{}]}}",
        json_str(app_id),
        json_str(std::env::consts::OS),
        checks
            .iter()
            .map(|c| json_str(c))
            .collect::<Vec<_>>()
            .join(",")
    )
}

fn check<F>(conn: &Connection, name: &str, sql: &str, read: F) -> String
where
    F: FnOnce(&str) -> String,
{
    match conn.query_row(sql, [], |r| r.get::<_, rusqlite::types::Value>(0)) {
        Ok(v) => format!("{name}: {}", read(&sql_value_text(&v))),
        Err(e) => format!("{name}: 失败（{e}）"),
    }
}

fn sql_value_text(v: &rusqlite::types::Value) -> String {
    match v {
        rusqlite::types::Value::Null => "null".into(),
        rusqlite::types::Value::Integer(i) => i.to_string(),
        rusqlite::types::Value::Real(f) => f.to_string(),
        rusqlite::types::Value::Text(s) => s.clone(),
        rusqlite::types::Value::Blob(_) => "<blob>".into(),
    }
}

/// `fileSave`：弹系统保存框，把 base64 解出来的字节写到用户选的位置。
///
/// 用户取消时返回 `saved:false` 而**不是抛错** —— 取消是正常操作，
/// 不该和「出错了」用同一条通道。
pub async fn file_save(app: &AppHandle, payload: &str) -> String {
    let parsed: Result<serde_json::Value, _> = serde_json::from_str(payload);
    let Ok(v) = parsed else {
        return format!(
            "{{\"ok\":false,\"error\":\"fileSave\",\"message\":{}}}",
            json_str("载荷不是合法 JSON")
        );
    };
    let name = v
        .get("name")
        .and_then(|x| x.as_str())
        .unwrap_or("export.bin")
        .to_string();
    let data = v.get("data").and_then(|x| x.as_str()).unwrap_or("");

    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(data) else {
        return format!(
            "{{\"ok\":false,\"error\":\"fileSave\",\"message\":{}}}",
            json_str("内容不是合法的 base64")
        );
    };

    let handle = app.clone();
    let suggested = name.clone();
    let picked = tauri::async_runtime::spawn_blocking(move || {
        handle
            .dialog()
            .file()
            .set_file_name(&suggested)
            .blocking_save_file()
    })
    .await
    .ok()
    .flatten();

    let Some(path) = picked else {
        return format!(
            "{{\"ok\":true,\"data\":{{\"saved\":false,\"name\":{},\"uri\":\"\",\"size\":0}}}}",
            json_str(&name)
        );
    };
    let Ok(path) = path.into_path() else {
        return format!(
            "{{\"ok\":true,\"data\":{{\"saved\":false,\"name\":{},\"uri\":\"\",\"size\":0}}}}",
            json_str(&name)
        );
    };
    match fs::write(&path, &bytes) {
        Ok(()) => format!(
            "{{\"ok\":true,\"data\":{{\"saved\":true,\"name\":{},\"uri\":{},\"size\":{}}}}}",
            json_str(&name),
            json_str(&path.to_string_lossy()),
            bytes.len()
        ),
        Err(e) => format!(
            "{{\"ok\":false,\"error\":\"fileSave\",\"message\":{}}}",
            json_str(&format!("写文件失败: {e}"))
        ),
    }
}

/// `bentoApplyRuntime`：只对 Bento 文档生效，原地换运行时块。
pub fn bento_apply(paths: &Paths, app_id: &str, payload: &str) -> Result<String, String> {
    let v: serde_json::Value =
        serde_json::from_str(payload).map_err(|e| format!("载荷不是合法 JSON: {e}"))?;
    let rt = v.get("rt").and_then(|x| x.as_str()).unwrap_or("");
    let css = v.get("css").and_then(|x| x.as_str()).unwrap_or("");
    if rt.is_empty() {
        return Err("bentoApplyRuntime 没有运行时块".into());
    }
    if rt.len() > 2 * 1024 * 1024 || css.len() > 2 * 1024 * 1024 {
        return Err("运行时块过大".into());
    }

    let manifest = crate::apps::read(paths, app_id).ok_or_else(|| "应用不存在".to_string())?;
    if manifest.format != "bento" {
        return Err("这个应用不是 Bento 文档".into());
    }
    let path = paths.app_dir(app_id).join(&manifest.entry);
    let html = fs::read_to_string(&path).map_err(|e| format!("读文档失败: {e}"))?;
    let before = html.clone();
    let (out, _) = crate::bento::apply_runtime(&html, rt, css)?;
    if out == before {
        return Ok("{\"ok\":true,\"changed\":false,\"message\":\"运行时没有变化\"}".into());
    }
    crate::apps::write_atomic(&path, out.as_bytes()).map_err(|e| format!("写文档失败: {e}"))?;
    // 文档内容变了，内容指纹也要变 —— 理由同 meta.injectUi
    if let Some(mut manifest) = crate::apps::read(paths, app_id) {
        manifest.content_hash = crate::ids::content_hash(&out);
        let _ = crate::apps::write(paths, &manifest);
    }
    Ok("{\"ok\":true,\"changed\":true,\"message\":\"运行时已更新\"}".into())
}
