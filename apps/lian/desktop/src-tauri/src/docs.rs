use rusqlite::types::Value as SqlValue;
use rusqlite::{params_from_iter, Connection};
use serde_json::{Map, Value};

use crate::db::check_collection;
use crate::ids::{new_id, now_iso};

/// 字段名白名单。挡住 `{ "a' OR 1=1 --": 1 }` 这类键名注进 json_extract 的
/// 路径字符串里 —— 路径是拼在单引号里的，没法参数绑定。
fn valid_field(name: &str) -> bool {
    let b = name.as_bytes();
    if b.is_empty() || b.len() > 64 {
        return false;
    }
    let head = b[0] as char;
    if !(head.is_ascii_alphabetic() || head == '_') {
        return false;
    }
    b.iter().all(|c| c.is_ascii_alphanumeric() || *c == b'_')
}

/// 四个保留字段是表上的真实列，其余从 `data_json` 里抽。
///
/// 必须单独认出来：`{_id: id}` 翻成 `json_extract(doc,'$._id')` 会恒为 NULL，
/// `findOne({_id})` 就永远查不到东西。
fn col_expr(field: &str) -> String {
    match field {
        "_id" | "_created_at" | "_updated_at" | "_deleted" => field.to_string(),
        _ => format!("json_extract(data_json,'$.{field}')"),
    }
}

fn json_text(v: &Value) -> String {
    serde_json::to_string(v).unwrap_or_else(|_| "null".into())
}

fn normalize(v: &Value) -> SqlValue {
    match v {
        Value::Null => SqlValue::Null,
        Value::Bool(b) => SqlValue::Integer(if *b { 1 } else { 0 }),
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                SqlValue::Integer(i)
            } else {
                SqlValue::Real(n.as_f64().unwrap_or(0.0))
            }
        }
        Value::String(s) => SqlValue::Text(s.clone()),
        other => SqlValue::Text(json_text(other)),
    }
}

fn escape_like(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c == '\\' || c == '%' || c == '_' {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

fn translate_operators(col: &str, ops: &Map<String, Value>, args: &mut Vec<SqlValue>) -> Result<String, String> {
    let mut parts = Vec::new();
    for (op, v) in ops {
        match op.as_str() {
            "$gt" | "$gte" | "$lt" | "$lte" => {
                let mark = match op.as_str() {
                    "$gt" => ">",
                    "$gte" => ">=",
                    "$lt" => "<",
                    _ => "<=",
                };
                args.push(normalize(v));
                parts.push(format!("{col} {mark} ?"));
            }
            "$ne" => {
                if v.is_null() {
                    parts.push(format!("{col} IS NOT NULL"));
                } else {
                    args.push(normalize(v));
                    // 与文档 §3.5 一致：字段不存在也算「不等于」
                    parts.push(format!("({col} IS NULL OR {col} != ?)"));
                }
            }
            "$in" => {
                let arr = v.as_array().ok_or_else(|| "$in 需要一个数组".to_string())?;
                if arr.is_empty() {
                    parts.push("0 = 1".into());
                } else {
                    let marks = vec!["?"; arr.len()].join(",");
                    for item in arr {
                        args.push(normalize(item));
                    }
                    parts.push(format!("{col} IN ({marks})"));
                }
            }
            "$contains" => {
                let s = v
                    .as_str()
                    .ok_or_else(|| "$contains 需要字符串".to_string())?;
                args.push(SqlValue::Text(format!("%{}%", escape_like(s))));
                parts.push(format!("{col} LIKE ? ESCAPE '\\'"));
            }
            other => return Err(format!("不支持的运算符: {other}")),
        }
    }
    Ok(if parts.is_empty() {
        "1 = 1".into()
    } else {
        parts.join(" AND ")
    })
}

fn translate_field(field: &str, value: &Value, args: &mut Vec<SqlValue>) -> Result<String, String> {
    if !valid_field(field) {
        return Err(format!(
            "字段名非法（需匹配 ^[A-Za-z_][A-Za-z0-9_]{{0,63}}$）: {field}"
        ));
    }
    let col = col_expr(field);
    if let Value::Object(map) = value {
        return translate_operators(&col, map, args);
    }
    if value.is_null() {
        return Ok(format!("{col} IS NULL"));
    }
    args.push(normalize(value));
    Ok(format!("{col} = ?"))
}

fn translate_node(node: &Map<String, Value>, args: &mut Vec<SqlValue>) -> Result<String, String> {
    let mut parts = Vec::new();
    for (key, value) in node {
        if key == "$and" || key == "$or" {
            let arr = value
                .as_array()
                .ok_or_else(|| format!("{key} 需要一个数组"))?;
            if arr.is_empty() {
                continue;
            }
            let mut subs = Vec::new();
            for item in arr {
                let obj = item
                    .as_object()
                    .ok_or_else(|| format!("{key} 的每一项都必须是对象"))?;
                subs.push(format!("({})", translate_node(obj, args)?));
            }
            let joiner = if key == "$and" { " AND " } else { " OR " };
            parts.push(format!("({})", subs.join(joiner)));
        } else if key.starts_with('$') {
            return Err(format!("不支持的顶层运算符: {key}"));
        } else {
            parts.push(translate_field(key, value, args)?);
        }
    }
    Ok(if parts.is_empty() {
        "1 = 1".into()
    } else {
        parts.join(" AND ")
    })
}

/// 把查询翻成 WHERE 片段。值永远参数绑定，字段名走白名单。
fn build_where(query: Option<&Value>, args: &mut Vec<SqlValue>) -> Result<String, String> {
    match query {
        Some(Value::Object(map)) => translate_node(map, args),
        // 非对象一律当作「没有条件」：两端都是忽略，报错会让一个本来能跑的
        // 应用在桌面挂掉
        _ => Ok("1 = 1".into()),
    }
}

fn build_order_by(sort: Option<&Value>) -> Result<String, String> {
    let Some(Value::Object(map)) = sort else {
        return Ok(String::new());
    };
    let mut parts = Vec::new();
    for (field, dir) in map {
        if !valid_field(field) {
            return Err(format!("排序字段名非法: {field}"));
        }
        let desc = matches!(dir.as_i64(), Some(-1))
            || dir.as_str() == Some("-1")
            || dir.as_str() == Some("desc")
            || dir.as_str() == Some("DESC");
        parts.push(format!("{} {}", col_expr(field), if desc { "DESC" } else { "ASC" }));
    }
    Ok(if parts.is_empty() {
        // 没有 sort 时按 rowid 排：顺序可复现，也和 Android 一致
        " ORDER BY rowid".into()
    } else {
        format!(" ORDER BY {}", parts.join(", "))
    })
}

/// `_id` 塞进文档文本里（手机端读 `record._id` 直接读文档）。
///
/// 用字符串拼接而不是 parse → 改 → stringify：文档本来就是合法 JSON 文本，
/// 省一次深拷贝，更重要的是**保持原文的字节** —— 同步快照里 doc 是原文。
fn with_id(doc: &str, id: &str) -> String {
    let head = format!("{{\"_id\":{}", json_text(&Value::String(id.to_string())));
    let t = doc.trim();
    if t.len() >= 2 && t.starts_with('{') && !t[1..].starts_with('}') {
        format!("{},{}", head, &t[1..])
    } else if t == "{}" {
        format!("{head}}}")
    } else {
        let body = if t.is_empty() { "null" } else { t };
        format!("{head},\"value\":{body}}}")
    }
}

fn parse_payload(payload: &str) -> Result<Map<String, Value>, String> {
    let v: Value = serde_json::from_str(payload).map_err(|e| format!("载荷不是合法 JSON: {e}"))?;
    match v {
        Value::Object(m) => Ok(m),
        _ => Err("载荷必须是一个 JSON 对象".into()),
    }
}

fn req_str<'a>(p: &'a Map<String, Value>, key: &str) -> Result<&'a str, String> {
    p.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| format!("缺少字符串字段: {key}"))
}

fn opt_bool(p: &Map<String, Value>, key: &str, def: bool) -> bool {
    p.get(key).and_then(Value::as_bool).unwrap_or(def)
}

fn opt_num(p: &Map<String, Value>, key: &str, def: i64) -> i64 {
    p.get(key).and_then(Value::as_i64).unwrap_or(def)
}

fn collection_of(p: &Map<String, Value>) -> Result<String, String> {
    let c = req_str(p, "c")?.to_string();
    check_collection(&c)?;
    Ok(c)
}

/// `{ c, doc }` → 新记录的 `_id`。
pub fn insert(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse_payload(payload)?;
    let c = collection_of(&p)?;
    let doc = req_str(&p, "doc")?;
    let id = new_id();
    let now = now_iso();
    let full = with_id(doc, &id);
    conn.execute(
        "INSERT INTO doc_records
           (app_id, collection, _id, _created_at, _updated_at, _deleted, data_json)
         VALUES (?1, ?2, ?3, ?4, ?4, 0, ?5)",
        rusqlite::params![app_id, c, id, now, full],
    )
    .map_err(|e| format!("collection.insert: {e}"))?;
    Ok(json_text(&Value::String(id)))
}

/// `{ c, q?, sort?, limit?, skip?, includeDeleted? }` → 文档原文数组。
pub fn find(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse_payload(payload)?;
    let c = collection_of(&p)?;
    let mut args: Vec<SqlValue> = vec![SqlValue::Text(app_id.into()), SqlValue::Text(c)];
    let where_sql = build_where(p.get("q"), &mut args)?;

    let mut sql = format!("SELECT data_json FROM doc_records WHERE app_id = ? AND collection = ? AND ({where_sql})");
    if !opt_bool(&p, "includeDeleted", false) {
        sql.push_str(" AND _deleted = 0");
    }
    sql.push_str(&build_order_by(p.get("sort"))?);

    let limit = opt_num(&p, "limit", 0);
    let skip = opt_num(&p, "skip", 0);
    if limit > 0 {
        sql.push_str(" LIMIT ?");
        args.push(SqlValue::Integer(limit));
    } else if skip > 0 {
        sql.push_str(" LIMIT -1");
    }
    if skip > 0 {
        sql.push_str(" OFFSET ?");
        args.push(SqlValue::Integer(skip));
    }

    let mut stmt = conn.prepare(&sql).map_err(|e| format!("collection.find: {e}"))?;
    let rows = stmt
        .query_map(params_from_iter(args.iter()), |row| row.get::<_, String>(0))
        .map_err(|e| format!("collection.find: {e}"))?;
    let mut docs = Vec::new();
    for row in rows {
        docs.push(row.map_err(|e| format!("collection.find: {e}"))?);
    }
    Ok(format!("[{}]", docs.join(",")))
}

pub fn find_one(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse_payload(payload)?;
    let c = collection_of(&p)?;
    let mut args: Vec<SqlValue> = vec![SqlValue::Text(app_id.into()), SqlValue::Text(c)];
    let where_sql = build_where(p.get("q"), &mut args)?;

    let mut sql = format!("SELECT data_json FROM doc_records WHERE app_id = ? AND collection = ? AND ({where_sql})");
    if !opt_bool(&p, "includeDeleted", false) {
        sql.push_str(" AND _deleted = 0");
    }
    sql.push_str(&build_order_by(p.get("sort"))?);
    sql.push_str(" LIMIT 1");

    let mut stmt = conn.prepare(&sql).map_err(|e| format!("collection.findOne: {e}"))?;
    let mut rows = stmt
        .query_map(params_from_iter(args.iter()), |row| row.get::<_, String>(0))
        .map_err(|e| format!("collection.findOne: {e}"))?;
    match rows.next() {
        Some(Ok(doc)) => Ok(doc),
        Some(Err(e)) => Err(format!("collection.findOne: {e}")),
        None => Ok("null".into()),
    }
}

/// `{ c, q, patch }` → 改动行数。patch 走 json_patch（RFC 7396 递归合并），
/// 是**合并**不是替换；RFC 7396 里 `null` 表示删除该字段。
pub fn update(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse_payload(payload)?;
    let c = collection_of(&p)?;
    let patch = req_str(&p, "patch")?;
    let mut args: Vec<SqlValue> = vec![
        SqlValue::Text(patch.into()),
        SqlValue::Text(now_iso()),
        SqlValue::Text(app_id.into()),
        SqlValue::Text(c),
    ];
    let where_sql = build_where(p.get("q"), &mut args)?;
    let mut sql = format!(
        "UPDATE doc_records SET data_json = json_patch(data_json, ?), _updated_at = ? \
         WHERE app_id = ? AND collection = ? AND ({where_sql})"
    );
    if !opt_bool(&p, "includeDeleted", false) {
        sql.push_str(" AND _deleted = 0");
    }
    let n = conn
        .execute(&sql, params_from_iter(args.iter()))
        .map_err(|e| format!("collection.update: {e}"))?;
    Ok(n.to_string())
}

/// 软删除：置 `_deleted = 1`，行还在。
///
/// 硬删会让「删除」这个事件在同步里消失：另一端下次上传就把它复活了。
pub fn delete(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse_payload(payload)?;
    let c = collection_of(&p)?;
    let mut args: Vec<SqlValue> = vec![
        SqlValue::Text(now_iso()),
        SqlValue::Text(app_id.into()),
        SqlValue::Text(c),
    ];
    let where_sql = build_where(p.get("q"), &mut args)?;
    let sql = format!(
        "UPDATE doc_records SET _deleted = 1, _updated_at = ? \
         WHERE app_id = ? AND collection = ? AND ({where_sql}) AND _deleted = 0"
    );
    let n = conn
        .execute(&sql, params_from_iter(args.iter()))
        .map_err(|e| format!("collection.delete: {e}"))?;
    Ok(n.to_string())
}

pub fn count(conn: &Connection, app_id: &str, payload: &str) -> Result<String, String> {
    let p = parse_payload(payload)?;
    let c = collection_of(&p)?;
    let mut args: Vec<SqlValue> = vec![SqlValue::Text(app_id.into()), SqlValue::Text(c)];
    let where_sql = build_where(p.get("q"), &mut args)?;
    let mut sql = format!("SELECT COUNT(*) FROM doc_records WHERE app_id = ? AND collection = ? AND ({where_sql})");
    if !opt_bool(&p, "includeDeleted", false) {
        sql.push_str(" AND _deleted = 0");
    }
    let n: i64 = conn
        .query_row(&sql, params_from_iter(args.iter()), |r| r.get(0))
        .map_err(|e| format!("collection.count: {e}"))?;
    Ok(n.to_string())
}

pub fn collections(conn: &Connection, app_id: &str) -> Result<String, String> {
    let mut stmt = conn
        .prepare("SELECT DISTINCT collection FROM doc_records WHERE app_id = ? ORDER BY collection")
        .map_err(|e| format!("collection.collections: {e}"))?;
    let rows = stmt
        .query_map([app_id], |row| row.get::<_, String>(0))
        .map_err(|e| format!("collection.collections: {e}"))?;
    let mut names = Vec::new();
    for row in rows {
        names.push(row.map_err(|e| format!("collection.collections: {e}"))?);
    }
    Ok(json_text(&Value::Array(
        names.into_iter().map(Value::String).collect(),
    )))
}

/// 入口 HTML 的 localStorage 种子。必须在页面第一个脚本执行前给出，
/// 所以是同步读、拼成 `{k: rawJson}`。
pub fn local_storage_dump(conn: &Connection, app_id: &str) -> String {
    let mut stmt = match conn.prepare(
        "SELECT _id, data_json FROM doc_records
          WHERE app_id = ? AND collection = 'capsule_localstorage' AND _deleted = 0
          ORDER BY _id",
    ) {
        Ok(s) => s,
        Err(_) => return "{}".into(),
    };
    let rows = stmt.query_map([app_id], |row| {
        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
    });
    let Ok(rows) = rows else {
        return "{}".into();
    };
    let mut pairs = Vec::new();
    for row in rows.flatten() {
        pairs.push(format!("{}:{}", json_text(&Value::String(row.0)), row.1));
    }
    format!("{{{}}}", pairs.join(","))
}

/// localStorage 镜像的写入。值按 JSON 字符串字面量存（`data_json` 必须是
/// 合法 JSON，而 LS 的值本来就是字符串）。
pub fn ls_set(conn: &Connection, app_id: &str, key: &str, value: &str) -> Result<(), String> {
    let now = now_iso();
    let raw = json_text(&Value::String(value.to_string()));
    let n = conn
        .execute(
            "UPDATE doc_records SET data_json = ?, _updated_at = ?, _deleted = 0
              WHERE app_id = ? AND collection = 'capsule_localstorage' AND _id = ?",
            rusqlite::params![raw, now, app_id, key],
        )
        .map_err(|e| format!("ls.set: {e}"))?;
    if n == 0 {
        conn.execute(
            "INSERT INTO doc_records
               (app_id, collection, _id, _created_at, _updated_at, _deleted, data_json)
             VALUES (?, 'capsule_localstorage', ?, ?, ?, 0, ?)",
            rusqlite::params![app_id, key, now, now, raw],
        )
        .map_err(|e| format!("ls.set: {e}"))?;
    }
    Ok(())
}

pub fn ls_remove(conn: &Connection, app_id: &str, key: &str) -> Result<(), String> {
    conn.execute(
        "UPDATE doc_records SET _deleted = 1, _updated_at = ?
          WHERE app_id = ? AND collection = 'capsule_localstorage' AND _id = ?",
        rusqlite::params![now_iso(), app_id, key],
    )
    .map_err(|e| format!("ls.remove: {e}"))?;
    Ok(())
}

pub fn ls_clear(conn: &Connection, app_id: &str) -> Result<(), String> {
    conn.execute(
        "UPDATE doc_records SET _deleted = 1, _updated_at = ?
          WHERE app_id = ? AND collection = 'capsule_localstorage' AND _deleted = 0",
        rusqlite::params![now_iso(), app_id],
    )
    .map_err(|e| format!("ls.clear: {e}"))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mem() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        crate::db::open_in_memory_for_test(&conn);
        conn
    }

    #[test]
    fn crud_roundtrip() {
        let conn = mem();
        let id = insert(&conn, "html.app-1", r#"{"c":"items","doc":"{\"title\":\"a\"}"}"#).unwrap();
        let id = serde_json::from_str::<String>(&id).unwrap();
        let found = find(&conn, "html.app-1", r#"{"c":"items","q":{"title":"a"}}"#).unwrap();
        assert!(found.contains("title"));
        let n = update(
            &conn,
            "html.app-1",
            &format!(r#"{{"c":"items","q":{{"_id":"{id}"}},"patch":"{{\"done\":true}}"}}"#),
        )
        .unwrap();
        assert_eq!(n, "1");
        let one = find_one(
            &conn,
            "html.app-1",
            &format!(r#"{{"c":"items","q":{{"_id":"{id}"}}}}"#),
        )
        .unwrap();
        assert!(one.contains("\"done\":true"));
        delete(&conn, "html.app-1", r#"{"c":"items","q":{}}"#).unwrap();
        let after = count(&conn, "html.app-1", r#"{"c":"items"}"#).unwrap();
        assert_eq!(after, "0");
    }
}
