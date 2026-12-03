use std::cmp::Ordering;
use std::collections::HashMap;

use serde_json::Value;

use super::snapshot::{cmp_utf16, AppSnapshot, AssetRow, MetaEntry, Row};

/* ─────────────────────────────────────────────────────────────────────────
 * 合并规则：并集 + LWW，平局用内容本身打破
 *
 * **绝不做减法。** 结果里不能丢掉「只有一边有的键」—— 这是同步中断后重跑
 * 还能收敛的全部依据。平局规则必须对称（不能「远端优先」），否则两台设备
 * 各自保留自己的版本，每轮互相覆盖，永远收敛不了。
 * ───────────────────────────────────────────────────────────────────────── */

pub struct MergeResult {
    pub merged: AppSnapshot,
    pub conflicts: usize,
}

fn ordering(a: &str, b: &str) -> Ordering {
    cmp_utf16(a, b)
}

fn cmp_row(l: &Row, r: &Row) -> Ordering {
    match ordering(&l.updated_at, &r.updated_at) {
        Ordering::Equal => ordering(&l.doc, &r.doc),
        other => other,
    }
}

fn cmp_meta(l: &MetaEntry, r: &MetaEntry) -> Ordering {
    match ordering(&l.ts, &r.ts) {
        Ordering::Equal => ordering(&l.value, &r.value),
        other => other,
    }
}

fn cmp_asset(l: &AssetRow, r: &AssetRow) -> Ordering {
    match ordering(&l.updated_at, &r.updated_at) {
        Ordering::Equal => l.deleted.cmp(&r.deleted),
        other => other,
    }
}

/// 内容是否相同。**忽略时间戳** —— 冲突计数只统计「真的不一样」。
fn same_row(l: &Row, r: &Row) -> bool {
    l.collection == r.collection
        && l.id == r.id
        && l.created_at == r.created_at
        && l.deleted == r.deleted
        && l.doc == r.doc
}

fn same_meta(l: &MetaEntry, r: &MetaEntry) -> bool {
    l.key == r.key && l.value == r.value
}

fn same_asset(l: &AssetRow, r: &AssetRow) -> bool {
    l.id == r.id
        && l.belongs_to == r.belongs_to
        && l.mime == r.mime
        && l.bytes == r.bytes
        && l.created_at == r.created_at
        && l.deleted == r.deleted
}

macro_rules! merge_list {
    ($local:expr, $remote:expr, $key:expr, $cmp:expr, $same:expr) => {{
        let mut out = $local;
        let mut index: HashMap<String, usize> = HashMap::with_capacity(out.len());
        for (i, item) in out.iter().enumerate() {
            index.insert($key(item), i);
        }
        let mut conflicts = 0usize;
        for item in $remote {
            let key = $key(&item);
            match index.get(&key).copied() {
                None => {
                    index.insert(key, out.len());
                    out.push(item);
                }
                Some(i) => {
                    let ord = $cmp(&out[i], &item);
                    if ord != Ordering::Equal {
                        if !$same(&out[i], &item) {
                            conflicts += 1;
                        }
                        if ord == Ordering::Less {
                            out[i] = item;
                        }
                    }
                }
            }
        }
        (out, conflicts)
    }};
}

fn row_key(r: &Row) -> String {
    // 组合键，用 NUL 分隔：两个字段都不允许 NUL，不会撞
    format!("{}\0{}", r.collection, r.id)
}

fn meta_key(m: &MetaEntry) -> String {
    m.key.clone()
}

fn asset_key(a: &AssetRow) -> String {
    a.id.clone()
}

pub fn merge(local: &AppSnapshot, remote: Option<&AppSnapshot>) -> MergeResult {
    let Some(remote) = remote else {
        return MergeResult {
            merged: local.clone(),
            conflicts: 0,
        };
    };

    let (rows, rc) = merge_list!(
        local.rows.clone(),
        remote.rows.clone(),
        row_key,
        cmp_row,
        same_row
    );
    let (meta, mc) = merge_list!(
        local.meta.clone(),
        remote.meta.clone(),
        meta_key,
        cmp_meta,
        same_meta
    );
    let (assets, ac) = merge_list!(
        local.assets.clone(),
        remote.assets.clone(),
        asset_key,
        cmp_asset,
        same_asset
    );

    MergeResult {
        merged: AppSnapshot {
            app_id: local.app_id.clone(),
            // 本机名字非空就用自己的；本地化过的名字不该被远端盖回去
            name: if local.name.trim().is_empty() {
                remote.name.clone()
            } else {
                local.name.clone()
            },
            format: if local.format.trim().is_empty() {
                remote.format.clone()
            } else {
                local.format.clone()
            },
            code_version: local.code_version.clone(),
            code_updated_at: local.code_updated_at.clone(),
            rows,
            meta,
            assets,
        },
        conflicts: rc + mc + ac,
    }
}

/* ---------------- 解析远端 ---------------- */

fn text_of(v: Option<&Value>) -> String {
    v.and_then(Value::as_str).unwrap_or_default().to_string()
}

/// `_deleted` / `bytes` 只认有限数字。字符串 `"1"` 会变成 0 —— 这是契约
/// §7.10 明写的行为，照抄，不要「顺手修正」。
fn int_of(v: Option<&Value>) -> i64 {
    v.and_then(Value::as_f64)
        .filter(|f| f.is_finite())
        .map(|f| f as i64)
        .unwrap_or(0)
}

/// 解析云端快照。**宽容，但失败必须中止这个应用**：
/// 把坏文件当成空快照会让「本机全赢」的合并立刻覆盖掉它，用户手改坏的那份
/// 就永久消失了。
pub fn parse_snapshot(text: &str) -> Result<AppSnapshot, String> {
    let v: Value = serde_json::from_str(text).map_err(|_| "云端文件不是合法的 JSON".to_string())?;
    let obj = v
        .as_object()
        .ok_or_else(|| "云端文件顶层不是对象".to_string())?;

    let version = obj.get("v").and_then(Value::as_f64).unwrap_or(0.0);
    if version > 1.0 {
        return Err(format!(
            "云端数据来自更新版本的奁（格式 v{}），本机读不了",
            version as i64
        ));
    }
    if version < 1.0 {
        return Err("云端文件缺少格式版本号".into());
    }

    let app_id = text_of(obj.get("appId"));
    let name = text_of(obj.get("name"));
    let format = text_of(obj.get("format"));

    let (code_version, code_updated_at) = match obj.get("code").and_then(Value::as_object) {
        Some(code) => (text_of(code.get("version")), text_of(code.get("updatedAt"))),
        None => (String::new(), String::new()),
    };

    let mut rows = Vec::new();
    if let Some(Value::Object(collections)) = obj.get("collections") {
        for (collection, list) in collections {
            let Some(items) = list.as_array() else { continue };
            for item in items {
                let Some(row) = item.as_object() else { continue };
                let id = text_of(row.get("_id"));
                if id.is_empty() {
                    // 没有 id 的行无法参与合并，跳过
                    continue;
                }
                rows.push(Row {
                    collection: collection.clone(),
                    id,
                    created_at: text_of(row.get("_created_at")),
                    updated_at: text_of(row.get("_updated_at")),
                    deleted: int_of(row.get("_deleted")),
                    doc: text_of(row.get("doc")),
                });
            }
        }
    }

    let mut meta = Vec::new();
    if let Some(Value::Object(items)) = obj.get("meta") {
        for (key, value) in items {
            meta.push(MetaEntry {
                key: key.clone(),
                value: value.as_str().unwrap_or_default().to_string(),
                ts: String::new(),
            });
        }
    }
    // metaTs 可能比 meta 多出「已删除的键」：那是墓碑，必须还原，
    // 否则另一端会拿自己的旧值把它覆盖回来（记录复活）。
    if let Some(Value::Object(items)) = obj.get("metaTs") {
        for (key, ts) in items {
            let ts = ts.as_str().unwrap_or_default().to_string();
            match meta.iter_mut().find(|m| &m.key == key) {
                Some(entry) => entry.ts = ts,
                None => meta.push(MetaEntry {
                    key: key.clone(),
                    value: String::new(),
                    ts,
                }),
            }
        }
    }

    let mut assets = Vec::new();
    if let Some(items) = obj.get("assets").and_then(Value::as_array) {
        for item in items {
            let Some(a) = item.as_object() else { continue };
            let id = text_of(a.get("_id"));
            if id.is_empty() {
                continue;
            }
            assets.push(AssetRow {
                id,
                belongs_to: text_of(a.get("belongsTo")),
                mime: text_of(a.get("mime")),
                bytes: int_of(a.get("bytes")),
                created_at: text_of(a.get("_created_at")),
                updated_at: text_of(a.get("_updated_at")),
                deleted: int_of(a.get("_deleted")),
            });
        }
    }

    Ok(AppSnapshot {
        app_id,
        name,
        format,
        code_version,
        code_updated_at,
        rows,
        meta,
        assets,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sync::snapshot::canonical;

    fn row(id: &str, updated: &str, doc: &str) -> Row {
        Row {
            collection: "items".into(),
            id: id.into(),
            created_at: "2026-01-01T00:00:00.000Z".into(),
            updated_at: updated.into(),
            deleted: 0,
            doc: doc.into(),
        }
    }

    fn snap(rows: Vec<Row>) -> AppSnapshot {
        AppSnapshot {
            app_id: "html.app-1".into(),
            name: "测试".into(),
            format: "html".into(),
            code_version: "1.0.0".into(),
            code_updated_at: String::new(),
            rows,
            meta: vec![],
            assets: vec![],
        }
    }

    #[test]
    fn union_keeps_both_sides() {
        let local = snap(vec![row("a", "2026-01-02T00:00:00.000Z", r#"{"t":"a"}"#)]);
        let remote = snap(vec![row("b", "2026-01-03T00:00:00.000Z", r#"{"t":"b"}"#)]);
        let merged = merge(&local, Some(&remote));
        assert_eq!(merged.merged.rows.len(), 2);
        assert_eq!(merged.conflicts, 0);
    }

    #[test]
    fn newer_wins() {
        let local = snap(vec![row("a", "2026-01-02T00:00:00.000Z", r#"{"t":"old"}"#)]);
        let remote = snap(vec![row("a", "2026-01-03T00:00:00.000Z", r#"{"t":"new"}"#)]);
        let merged = merge(&local, Some(&remote));
        assert_eq!(merged.merged.rows.len(), 1);
        assert!(merged.merged.rows[0].doc.contains("new"));
        assert_eq!(merged.conflicts, 1);
    }

    #[test]
    fn tie_breaks_on_doc_not_side() {
        let local = snap(vec![row("a", "2026-01-02T00:00:00.000Z", r#"{"t":"b"}"#)]);
        let remote = snap(vec![row("a", "2026-01-02T00:00:00.000Z", r#"{"t":"a"}"#)]);
        // doc "b" > "a"，本机赢
        let merged = merge(&local, Some(&remote));
        assert!(merged.merged.rows[0].doc.contains("\"b\""));

        // 反过来：远端内容更大，远端赢 —— 规则必须对称
        let merged2 = merge(&remote, Some(&local));
        assert!(merged2.merged.rows[0].doc.contains("\"b\""));
    }

    #[test]
    fn meta_tombstone_survives() {
        let text = r#"{"v":1,"appId":"html.app-1","name":"n","format":"html",
            "code":{"version":"","updatedAt":""},
            "collections":{},"meta":{},"metaTs":{"gone":"2026-01-05T00:00:00.000Z"},"assets":[]}"#;
        let parsed = parse_snapshot(text).unwrap();
        assert_eq!(parsed.meta.len(), 1);
        assert_eq!(parsed.meta[0].key, "gone");
        assert_eq!(parsed.meta[0].value, "");
        assert_eq!(parsed.meta[0].ts, "2026-01-05T00:00:00.000Z");
    }

    #[test]
    fn parse_rejects_future_version() {
        assert!(parse_snapshot(r#"{"v":2}"#).unwrap_err().contains("更新版本"));
        assert!(parse_snapshot(r#"{"v":0}"#).unwrap_err().contains("缺少格式版本号"));
        assert!(parse_snapshot("not json").unwrap_err().contains("合法的 JSON"));
        assert!(parse_snapshot("[]").unwrap_err().contains("顶层不是对象"));
    }

    #[test]
    fn parse_is_tolerant() {
        // _deleted 是字符串 → 0；缺字段 → 空串；没有 id 的行跳过
        let text = r#"{"v":1,"appId":"html.app-1","name":"n","format":"html",
            "collections":{"items":[{"_id":"a","_deleted":"1","doc":"{}"},{"doc":"{}"}]},
            "meta":{"k":123},"assets":[{"mime":"image/png"}]}"#;
        let parsed = parse_snapshot(text).unwrap();
        assert_eq!(parsed.rows.len(), 1);
        assert_eq!(parsed.rows[0].deleted, 0);
        assert!(parsed.assets.is_empty());
        assert_eq!(parsed.meta[0].value, "");
    }

    /// 和手机端 `mergeSnapshot` 对拍：并集、双向 LWW、doc 平局、meta 墓碑、
    /// 附件墓碑、名字回退，连 `conflicts` 计数一起比。
    #[test]
    fn matches_phone_merge() {
        #[derive(serde::Deserialize)]
        struct Case {
            label: String,
            local: Fx,
            remote: Fx,
            conflicts: usize,
            merged: String,
        }
        #[derive(serde::Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Fx {
            app_id: String,
            name: String,
            format: String,
            code_version: String,
            code_updated_at: String,
            rows: Vec<FxRow>,
            meta: Vec<FxMeta>,
            assets: Vec<FxAsset>,
        }
        #[derive(serde::Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct FxRow {
            collection: String,
            id: String,
            created_at: String,
            updated_at: String,
            deleted: i64,
            doc: String,
        }
        #[derive(serde::Deserialize)]
        struct FxMeta {
            key: String,
            value: String,
            ts: String,
        }
        #[derive(serde::Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct FxAsset {
            id: String,
            belongs_to: String,
            mime: String,
            bytes: i64,
            created_at: String,
            updated_at: String,
            deleted: i64,
        }

        fn snap(f: Fx) -> AppSnapshot {
            AppSnapshot {
                app_id: f.app_id,
                name: f.name,
                format: f.format,
                code_version: f.code_version,
                code_updated_at: f.code_updated_at,
                rows: f
                    .rows
                    .into_iter()
                    .map(|r| Row {
                        collection: r.collection,
                        id: r.id,
                        created_at: r.created_at,
                        updated_at: r.updated_at,
                        deleted: r.deleted,
                        doc: r.doc,
                    })
                    .collect(),
                meta: f
                    .meta
                    .into_iter()
                    .map(|m| MetaEntry {
                        key: m.key,
                        value: m.value,
                        ts: m.ts,
                    })
                    .collect(),
                assets: f
                    .assets
                    .into_iter()
                    .map(|a| AssetRow {
                        id: a.id,
                        belongs_to: a.belongs_to,
                        mime: a.mime,
                        bytes: a.bytes,
                        created_at: a.created_at,
                        updated_at: a.updated_at,
                        deleted: a.deleted,
                    })
                    .collect(),
            }
        }

        let raw = include_str!("../../../tests/fixtures/merge.json");
        let cases: Vec<Case> = serde_json::from_str(raw).expect("合并样例文件坏了");
        assert!(cases.len() >= 6, "样例太少");
        for c in cases {
            let local = snap(c.local);
            let remote = snap(c.remote);
            let result = merge(&local, Some(&remote));
            assert_eq!(result.conflicts, c.conflicts, "冲突计数对不上：{}", c.label);
            assert_eq!(canonical(&result.merged), c.merged, "合并结果对不上：{}", c.label);
        }
    }

    #[test]
    fn merged_snapshot_is_canonical() {
        let local = snap(vec![row("a", "2026-01-02T00:00:00.000Z", r#"{"t":"a"}"#)]);
        let merged = merge(&local, None);
        assert_eq!(canonical(&merged.merged), canonical(&local));
    }
}

/* ---------------- 把合并结果写回本机 ---------------- */

/// 把合并后的快照落到本机数据库。
///
/// 只做 upsert + 墓碑删除：合并结果是两边并集，本机不会出现「合并结果里没有
/// 但本机还有」的行 —— 除非用户在同步过程中又删了东西，下一轮会再对齐。
pub fn apply_to_local(
    conn: &mut rusqlite::Connection,
    app_id: &str,
    merged: &AppSnapshot,
) -> rusqlite::Result<()> {
    let tx = conn.transaction()?;

    for row in &merged.rows {
        tx.execute(
            "INSERT INTO doc_records
               (app_id, collection, _id, _created_at, _updated_at, _deleted, data_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(app_id, collection, _id) DO UPDATE SET
               _created_at = excluded._created_at,
               _updated_at = excluded._updated_at,
               _deleted    = excluded._deleted,
               data_json   = excluded.data_json",
            rusqlite::params![
                app_id,
                row.collection,
                row.id,
                row.created_at,
                row.updated_at,
                row.deleted,
                row.doc
            ],
        )?;
    }

    for entry in &merged.meta {
        // 空值 = 墓碑（契约 §7.9）：值删掉，时间戳留着，删除才会传播
        if entry.value.is_empty() {
            tx.execute(
                "DELETE FROM app_meta WHERE app_id = ? AND key = ?",
                rusqlite::params![app_id, entry.key],
            )?;
        } else {
            tx.execute(
                "INSERT INTO app_meta (app_id, key, value) VALUES (?1, ?2, ?3)
                 ON CONFLICT(app_id, key) DO UPDATE SET value = ?3",
                rusqlite::params![app_id, entry.key, entry.value],
            )?;
        }
        tx.execute(
            "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = ?2",
            rusqlite::params![
                format!("{}{}.{}", super::snapshot::META_TS_PREFIX, app_id, entry.key),
                entry.ts
            ],
        )?;
    }

    for a in &merged.assets {
        tx.execute(
            "INSERT INTO lian_assets
               (app_id, _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(app_id, _id) DO UPDATE SET
               belongs_to  = excluded.belongs_to,
               mime        = excluded.mime,
               bytes       = excluded.bytes,
               created_at  = excluded.created_at,
               _updated_at = excluded._updated_at,
               _deleted    = excluded._deleted",
            rusqlite::params![
                app_id,
                a.id,
                a.belongs_to,
                a.mime,
                a.bytes,
                a.created_at,
                a.updated_at,
                a.deleted
            ],
        )?;
    }

    tx.commit()
}
