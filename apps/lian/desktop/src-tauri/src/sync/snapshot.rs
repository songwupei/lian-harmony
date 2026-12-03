use std::cmp::Ordering;

use rusqlite::Connection;


/// 快照格式版本。改它等于让所有旧客户端的文件都变成「另一个版本」，
/// 除非真的不兼容，否则不要动。
pub const SNAPSHOT_VERSION: u32 = 1;

pub const META_TS_PREFIX: &str = "metaTs.";

/* ─────────────────────────────────────────────────────────────────────────
 * 为什么这个文件里所有字符串都手写转义、所有排序都用 UTF-16
 *
 * `canonical()` 的输出是**跨设备共识**，不是「语义相等的 JSON」。错一个字节
 * 的后果不是崩溃：两台设备每轮都判定内容不同 → 轮流上传、互相覆盖、烧光
 * 网盘额度，而且永远收敛不了。
 *
 * 两个最容易踩的坑：
 *   1. Rust 的 `str::cmp` 是 UTF-8 字节序；JS 的 `<` 和 Kotlin 的
 *      `compareTo` 是 UTF-16 码元序。对 emoji / 增补平面字符，两者相反。
 *   2. `serde_json` 把 BS 写成 `\b`、FF 写成 `\f`；手机端写的是
 *      `\u0008` / `\u000c`。字节不同，快照就不同。
 * ───────────────────────────────────────────────────────────────────────── */

/// JS / Kotlin 的字符串比较：UTF-16 码元序。
pub fn cmp_utf16(a: &str, b: &str) -> Ordering {
    a.encode_utf16().cmp(b.encode_utf16())
}

/// JSON 字符串字面量。转义规则**逐字**照 `SyncMerge.ts` 的 `jstr`：
///
/// | 输入 | 输出 |
/// |---|---|
/// | `"` `\` | `\"` `\\` |
/// | LF / CR / TAB | `\n` `\r` `\t` |
/// | 其它 `< 0x20` | `\u00XX`（小写 hex） |
/// | `/`、DEL、非 ASCII | 原样 |
pub fn jstr(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

#[derive(Debug, Clone)]
pub struct Row {
    pub collection: String,
    pub id: String,
    pub created_at: String,
    pub updated_at: String,
    pub deleted: i64,
    /// `data_json` 的原文。**不 parse、不重新序列化** —— 快照里它是字符串值。
    pub doc: String,
}

#[derive(Debug, Clone)]
pub struct MetaEntry {
    pub key: String,
    pub value: String,
    pub ts: String,
}

#[derive(Debug, Clone)]
pub struct AssetRow {
    pub id: String,
    pub belongs_to: String,
    pub mime: String,
    pub bytes: i64,
    pub created_at: String,
    pub updated_at: String,
    pub deleted: i64,
}

#[derive(Debug, Clone)]
pub struct AppSnapshot {
    pub app_id: String,
    pub name: String,
    pub format: String,
    pub code_version: String,
    pub code_updated_at: String,
    pub rows: Vec<Row>,
    pub meta: Vec<MetaEntry>,
    pub assets: Vec<AssetRow>,
}

/// 生成一个应用的快照文本。**没有尾随换行**，键序写死。
pub fn canonical(s: &AppSnapshot) -> String {
    let mut out = String::with_capacity(1024);
    out.push_str("{\"v\":");
    out.push_str(&SNAPSHOT_VERSION.to_string());
    out.push_str(",\"appId\":");
    out.push_str(&jstr(&s.app_id));
    out.push_str(",\"name\":");
    out.push_str(&jstr(&s.name));
    out.push_str(",\"format\":");
    out.push_str(&jstr(&s.format));
    out.push_str(",\"code\":{\"version\":");
    out.push_str(&jstr(&s.code_version));
    out.push_str(",\"updatedAt\":");
    out.push_str(&jstr(&s.code_updated_at));
    out.push_str("},\"collections\":{");

    // 行按（集合名, _id）排，两者都是 UTF-16 码元序
    let mut rows: Vec<&Row> = s.rows.iter().collect();
    rows.sort_by(|a, b| {
        cmp_utf16(&a.collection, &b.collection).then_with(|| cmp_utf16(&a.id, &b.id))
    });

    let mut current: Option<&str> = None;
    let mut first_collection = true;
    for row in rows {
        if current != Some(row.collection.as_str()) {
            if !first_collection {
                out.push(']');
            }
            if !first_collection {
                out.push(',');
            }
            out.push_str(&jstr(&row.collection));
            out.push_str(":[");
            current = Some(row.collection.as_str());
            first_collection = false;
        } else {
            out.push(',');
        }
        out.push_str("{\"_id\":");
        out.push_str(&jstr(&row.id));
        out.push_str(",\"_created_at\":");
        out.push_str(&jstr(&row.created_at));
        out.push_str(",\"_updated_at\":");
        out.push_str(&jstr(&row.updated_at));
        out.push_str(",\"_deleted\":");
        out.push_str(&row.deleted.to_string());
        out.push_str(",\"doc\":");
        out.push_str(&jstr(&row.doc));
        out.push('}');
    }
    if !first_collection {
        out.push(']');
    }
    out.push_str("},\"meta\":{");

    let mut meta: Vec<&MetaEntry> = s.meta.iter().collect();
    meta.sort_by(|a, b| cmp_utf16(&a.key, &b.key));
    for (i, m) in meta.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&jstr(&m.key));
        out.push(':');
        out.push_str(&jstr(&m.value));
    }
    out.push_str("},\"metaTs\":{");
    for (i, m) in meta.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&jstr(&m.key));
        out.push(':');
        out.push_str(&jstr(&m.ts));
    }
    out.push_str("},\"assets\":[");

    let mut assets: Vec<&AssetRow> = s.assets.iter().collect();
    assets.sort_by(|a, b| cmp_utf16(&a.id, &b.id));
    for (i, a) in assets.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str("{\"_id\":");
        out.push_str(&jstr(&a.id));
        out.push_str(",\"belongsTo\":");
        out.push_str(&jstr(&a.belongs_to));
        out.push_str(",\"mime\":");
        out.push_str(&jstr(&a.mime));
        out.push_str(",\"bytes\":");
        out.push_str(&a.bytes.to_string());
        out.push_str(",\"_created_at\":");
        out.push_str(&jstr(&a.created_at));
        out.push_str(",\"_updated_at\":");
        out.push_str(&jstr(&a.updated_at));
        out.push_str(",\"_deleted\":");
        out.push_str(&a.deleted.to_string());
        out.push('}');
    }
    out.push_str("]}");
    out
}

/// 从本机数据库读出一个应用的快照。
///
/// 注意 `code_updated_at` 固定空串 —— 与手机端 `SyncEngine.ets:749-750`
/// 一致：本机不知道「这份代码是什么时候更新的」，这个时间由远端快照带回来。
pub fn load_rows(conn: &Connection, app_id: &str) -> Vec<Row> {
    let mut rows = Vec::new();
    if let Ok(mut stmt) = conn.prepare(
        "SELECT collection, _id, _created_at, _updated_at, _deleted, data_json
           FROM doc_records WHERE app_id = ?",
    ) {
        if let Ok(it) = stmt.query_map([app_id], |r| {
            Ok(Row {
                collection: r.get(0)?,
                id: r.get(1)?,
                created_at: r.get(2)?,
                updated_at: r.get(3)?,
                deleted: r.get(4)?,
                doc: r.get(5)?,
            })
        }) {
            rows.extend(it.flatten());
        }
    }

    rows
}

/// meta + 影子时间戳。没有时间戳的老数据现场盖一个并记下来 —— 后果有界：
/// 那一刻两边都有这个键的话，最后同步的设备赢。
pub fn load_meta(conn: &Connection, app_id: &str) -> Vec<MetaEntry> {
    let mut meta = Vec::new();
    if let Ok(mut stmt) = conn.prepare("SELECT key, value FROM app_meta WHERE app_id = ?") {
        if let Ok(it) = stmt.query_map([app_id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        }) {
            for (key, value) in it.flatten() {
                let ts = conn
                    .query_row(
                        "SELECT value FROM sync_state WHERE key = ?",
                        [format!("{META_TS_PREFIX}{app_id}.{key}")],
                        |r| r.get::<_, String>(0),
                    )
                    .unwrap_or_default();
                meta.push(MetaEntry { key, value, ts });
            }
        }
    }

    meta
}

pub fn load_assets(conn: &Connection, app_id: &str) -> Vec<AssetRow> {
    let mut assets = Vec::new();
    if let Ok(mut stmt) = conn.prepare(
        "SELECT _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted
           FROM lian_assets WHERE app_id = ?",
    ) {
        if let Ok(it) = stmt.query_map([app_id], |r| {
            Ok(AssetRow {
                id: r.get(0)?,
                belongs_to: r.get::<_, Option<String>>(1)?.unwrap_or_default(),
                mime: r.get(2)?,
                bytes: r.get(3)?,
                created_at: r.get(4)?,
                updated_at: r.get(5)?,
                deleted: r.get(6)?,
            })
        }) {
            assets.extend(it.flatten());
        }
    }

    assets
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 黄金样例：契约 §7.7.5，640 个 UTF-8 字节。**逐字节比较**，
    /// 不用 serde 解析后再比语义 —— 那样正好漏掉这类 bug。
    const GOLDEN: &str = r#"{"v":1,"appId":"capsule.app-1a2b3c4d","name":"电梯小司机","format":"capsule","code":{"version":"1.0.0","updatedAt":"2026-10-15T01:00:00.000Z"},"collections":{"items":[{"_id":"lx3k9a2_b2c1","_created_at":"2026-10-15T01:00:00.000Z","_updated_at":"2026-10-15T01:05:00.000Z","_deleted":0,"doc":"{\"_id\":\"lx3k9a2_b2c1\",\"title\":\"买牛奶\",\"done\":false}"}]},"meta":{"schemaVersion":"2"},"metaTs":{"schemaVersion":"2026-10-15T01:01:00.000Z"},"assets":[{"_id":"asset_lx3k9a2_b2c1.png","belongsTo":"items","mime":"image/png","bytes":2048,"_created_at":"2026-10-15T01:02:00.000Z","_updated_at":"2026-10-15T01:02:00.000Z","_deleted":0}]}"#;

    fn golden_snapshot() -> AppSnapshot {
        AppSnapshot {
            app_id: "capsule.app-1a2b3c4d".into(),
            name: "电梯小司机".into(),
            format: "capsule".into(),
            code_version: "1.0.0".into(),
            code_updated_at: "2026-10-15T01:00:00.000Z".into(),
            rows: vec![Row {
                collection: "items".into(),
                id: "lx3k9a2_b2c1".into(),
                created_at: "2026-10-15T01:00:00.000Z".into(),
                updated_at: "2026-10-15T01:05:00.000Z".into(),
                deleted: 0,
                doc: r#"{"_id":"lx3k9a2_b2c1","title":"买牛奶","done":false}"#.into(),
            }],
            meta: vec![MetaEntry {
                key: "schemaVersion".into(),
                value: "2".into(),
                ts: "2026-10-15T01:01:00.000Z".into(),
            }],
            assets: vec![AssetRow {
                id: "asset_lx3k9a2_b2c1.png".into(),
                belongs_to: "items".into(),
                mime: "image/png".into(),
                bytes: 2048,
                created_at: "2026-10-15T01:02:00.000Z".into(),
                updated_at: "2026-10-15T01:02:00.000Z".into(),
                deleted: 0,
            }],
        }
    }

    #[test]
    fn golden_bytes() {
        let out = canonical(&golden_snapshot());
        assert_eq!(out, GOLDEN);
        assert_eq!(out.len(), 640, "UTF-8 字节数必须与契约一致");
    }

    /// 和**手机端那份实现**（`SyncMerge.ts`，真机上跑的同一个文件）逐字节对拍。
    ///
    /// 样例由 `tools/gen-canonical-fixtures.mjs` 生成，覆盖：空应用、单行、
    /// 多集合多行、UTF-16 排序（emoji vs U+FFFD）、控制字符转义、meta 墓碑。
    /// 这一条比黄金字符串更重要：它证明的是「我们和手机一致」，而不只是
    /// 「我们和文档一致」。
    #[test]
    fn matches_phone_implementation() {
        #[derive(serde::Deserialize)]
        struct Fixture {
            label: String,
            snapshot: FxSnapshot,
            canonical: String,
        }
        #[derive(serde::Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct FxSnapshot {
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

        let raw = include_str!("../../../tests/fixtures/canonical.json");
        let fixtures: Vec<Fixture> = serde_json::from_str(raw).expect("样例文件坏了");
        assert!(fixtures.len() >= 6, "样例太少");

        for f in fixtures {
            let s = AppSnapshot {
                app_id: f.snapshot.app_id,
                name: f.snapshot.name,
                format: f.snapshot.format,
                code_version: f.snapshot.code_version,
                code_updated_at: f.snapshot.code_updated_at,
                rows: f
                    .snapshot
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
                    .snapshot
                    .meta
                    .into_iter()
                    .map(|m| MetaEntry {
                        key: m.key,
                        value: m.value,
                        ts: m.ts,
                    })
                    .collect(),
                assets: f
                    .snapshot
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
            };
            assert_eq!(canonical(&s), f.canonical, "对不上：{}", f.label);
        }
    }

    #[test]
    fn empty_app() {
        let s = AppSnapshot {
            app_id: "html.app-00000000".into(),
            name: "空".into(),
            format: "html".into(),
            code_version: String::new(),
            code_updated_at: String::new(),
            rows: vec![],
            meta: vec![],
            assets: vec![],
        };
        assert_eq!(
            canonical(&s),
            r#"{"v":1,"appId":"html.app-00000000","name":"空","format":"html","code":{"version":"","updatedAt":""},"collections":{},"meta":{},"metaTs":{},"assets":[]}"#
        );
    }

    #[test]
    fn escapes_match_js() {
        assert_eq!(jstr("a\"/b"), r#""a\"/b""#);
        assert_eq!(jstr("\u{8}\u{c}"), r#""\u0008\u000c""#);
        assert_eq!(jstr("中\n"), r#""中\n""#);
    }

    #[test]
    fn utf16_order_differs_from_bytes() {
        // U+FFFD 与 U+1F600：UTF-8 字节序与 UTF-16 码元序相反
        assert_eq!(cmp_utf16("\u{1F600}", "\u{FFFD}"), Ordering::Less);
        assert_eq!("\u{1F600}".cmp("\u{FFFD}"), Ordering::Greater);
    }
}
