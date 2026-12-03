use std::collections::HashSet;

use rusqlite::Connection;
use serde::Serialize;

use crate::ids::now_iso;
use crate::state::AppState;

use super::merge::apply_to_local;
use super::snapshot::{
    cmp_utf16, load_assets, load_meta, load_rows, AppSnapshot, AssetRow, MetaEntry, Row,
};
use super::webdav::DavClient;

/// 远端历史里的一条数据快照。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryEntry {
    pub name: String,
    pub bytes: i64,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RestoreOutcome {
    /// 从历史里写回的行
    pub rows: usize,
    /// 本机有、历史里没有 → 立墓碑的行
    pub tombstones: usize,
    /// 写回的 meta 键
    pub meta: usize,
    /// 删掉的 meta 键（历史里的空值 + 历史里没有的本机键）
    pub removed_meta: usize,
}

fn lock<'a>(state: &'a AppState) -> Result<std::sync::MutexGuard<'a, Connection>, String> {
    state.db.lock().map_err(|_| "数据库不可用".to_string())
}

/// 列出某个应用在远端的历史数据快照，最新的在前。
pub async fn list(
    client: &DavClient,
    root: &str,
    app_id: &str,
) -> Result<Vec<HistoryEntry>, String> {
    let entries = client.propfind(&[root, ".history", app_id], 1).await?;
    let mut out: Vec<HistoryEntry> = entries
        .into_iter()
        .filter(|e| !e.is_dir && e.name.ends_with(".json"))
        .map(|e| HistoryEntry {
            name: e.name,
            bytes: e.size,
        })
        .collect();
    out.sort_by(|a, b| cmp_utf16(&b.name, &a.name));
    Ok(out)
}

/// 把历史快照和本机现状拼成「回滚后应该是什么样」。
///
/// 三条规则（契约 §7.12），每条都挡一个具体后果：
///
/// 1. **历史里的行，时间戳盖成 now**。照抄旧时间戳的话，下一轮合并立刻又
///    输给当前版本，回滚等于没做。
/// 2. **本机有、历史里没有的行，立墓碑**。不立的话回滚后数据比那一版还多。
/// 3. **meta 同理**：历史里没有的本机键删掉，历史里的空值当删除。
///
/// 这是纯函数，网络和数据库都在外面 —— 这样它能被单测直接验证。
// 参数确实多，但它们都是「回滚前的本机现状 + 目标历史」，拆成结构体反而
// 让调用点更长；这个函数是纯函数，单测直接摆参数最清楚。
#[allow(clippy::too_many_arguments)]
fn build_restored(
    app_id: &str,
    name: &str,
    format: &str,
    version: &str,
    local_rows: Vec<Row>,
    local_meta: Vec<MetaEntry>,
    local_assets: Vec<AssetRow>,
    old: &AppSnapshot,
    now: &str,
) -> (AppSnapshot, RestoreOutcome) {
    let mut outcome = RestoreOutcome::default();

    // ---- 行 ----
    let mut rows: Vec<Row> = old
        .rows
        .iter()
        .map(|r| Row {
            updated_at: now.to_string(),
            ..r.clone()
        })
        .collect();
    outcome.rows = rows.len();

    let seen: HashSet<(String, String)> = old
        .rows
        .iter()
        .map(|r| (r.collection.clone(), r.id.clone()))
        .collect();
    for l in local_rows {
        if !seen.contains(&(l.collection.clone(), l.id.clone())) {
            outcome.tombstones += 1;
            rows.push(Row {
                deleted: 1,
                updated_at: now.to_string(),
                ..l
            });
        }
    }

    // ---- meta ----
    let old_keys: HashSet<String> = old.meta.iter().map(|m| m.key.clone()).collect();
    let mut meta: Vec<MetaEntry> = old
        .meta
        .iter()
        .map(|m| MetaEntry {
            key: m.key.clone(),
            value: m.value.clone(),
            ts: now.to_string(),
        })
        .collect();
    outcome.removed_meta = old.meta.iter().filter(|m| m.value.is_empty()).count();
    for l in local_meta {
        if !old_keys.contains(&l.key) {
            outcome.removed_meta += 1;
            meta.push(MetaEntry {
                key: l.key,
                value: String::new(),
                ts: now.to_string(),
            });
        }
    }
    outcome.meta = meta.iter().filter(|m| !m.value.is_empty()).count();

    (
        AppSnapshot {
            app_id: app_id.to_string(),
            name: name.to_string(),
            format: format.to_string(),
            code_version: version.to_string(),
            code_updated_at: String::new(),
            rows,
            meta,
            // 附件不参与回滚：历史里只有元数据，字节在远端只增不删。
            // 原样带过去，让 apply 做一次无变化的 upsert。
            assets: local_assets,
        },
        outcome,
    )
}

/// 把某一版历史写回本机。**只动本机，不动远端。**
pub async fn restore(
    client: &DavClient,
    state: &AppState,
    root: &str,
    app_id: &str,
    name: &str,
) -> Result<RestoreOutcome, String> {
    if name.is_empty() || name.contains('/') || !name.ends_with(".json") {
        return Err("历史版本名非法".into());
    }
    let Some(bytes) = client.get(&[root, ".history", app_id, name]).await? else {
        return Err(format!("历史版本不存在：{name}"));
    };
    let text = String::from_utf8_lossy(&bytes);
    let old = super::parse_snapshot(&text)?;

    let (local_rows, local_meta, local_assets, manifest) = {
        let conn = lock(state)?;
        (
            load_rows(&conn, app_id),
            load_meta(&conn, app_id),
            load_assets(&conn, app_id),
            crate::apps::read(&state.paths, app_id),
        )
    };

    let (restored, outcome) = build_restored(
        app_id,
        manifest.as_ref().map(|m| m.name.as_str()).unwrap_or_default(),
        manifest
            .as_ref()
            .map(|m| m.format.as_str())
            .unwrap_or_default(),
        manifest
            .as_ref()
            .map(|m| m.version.as_str())
            .unwrap_or_default(),
        local_rows,
        local_meta,
        local_assets,
        &old,
        &now_iso(),
    );

    {
        let mut conn = lock(state)?;
        apply_to_local(&mut conn, app_id, &restored)
            .map_err(|e| format!("写回本机失败: {e}"))?;
        // 账本清掉，下一轮才会真的去比、去推
        conn.execute(
            "DELETE FROM sync_state WHERE key = ? OR key = ?",
            rusqlite::params![format!("etag.{app_id}"), format!("fp.{app_id}")],
        )
        .map_err(|e| format!("清账本失败: {e}"))?;
    }

    Ok(outcome)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: &str, updated: &str) -> Row {
        Row {
            collection: "items".into(),
            id: id.into(),
            created_at: "2026-01-01T00:00:00.000Z".into(),
            updated_at: updated.into(),
            deleted: 0,
            doc: format!("{{\"_id\":\"{id}\"}}"),
        }
    }

    fn meta(key: &str, value: &str) -> MetaEntry {
        MetaEntry {
            key: key.into(),
            value: value.into(),
            ts: "2026-01-02T00:00:00.000Z".into(),
        }
    }

    fn old_snapshot() -> AppSnapshot {
        AppSnapshot {
            app_id: "html.app-restore".into(),
            name: "回滚".into(),
            format: "html".into(),
            code_version: "1.0.0".into(),
            code_updated_at: String::new(),
            rows: vec![row("a", "2026-01-02T00:00:00.000Z")],
            meta: vec![meta("keep", "1"), meta("empty", "")],
            assets: vec![],
        }
    }

    #[test]
    fn tombstones_local_only_rows() {
        let old = old_snapshot();
        let (restored, outcome) = build_restored(
            "html.app-restore",
            "回滚",
            "html",
            "1.0.0",
            vec![row("a", "2026-01-05T00:00:00.000Z"), row("b", "2026-01-06T00:00:00.000Z")],
            vec![],
            vec![],
            &old,
            "2026-02-01T00:00:00.000Z",
        );
        assert_eq!(outcome.rows, 1);
        assert_eq!(outcome.tombstones, 1);

        let a = restored.rows.iter().find(|r| r.id == "a").unwrap();
        assert_eq!(a.deleted, 0);
        // 时间戳必须盖成 now，否则下一轮又输
        assert_eq!(a.updated_at, "2026-02-01T00:00:00.000Z");

        let b = restored.rows.iter().find(|r| r.id == "b").unwrap();
        assert_eq!(b.deleted, 1);
        assert_eq!(b.updated_at, "2026-02-01T00:00:00.000Z");
    }

    #[test]
    fn removes_local_only_and_empty_meta() {
        let old = old_snapshot();
        let (restored, outcome) = build_restored(
            "html.app-restore",
            "回滚",
            "html",
            "1.0.0",
            vec![],
            vec![meta("keep", "1"), meta("extra", "2")],
            vec![],
            &old,
            "2026-02-01T00:00:00.000Z",
        );
        // 历史里的空值 + 历史里没有的本机键，都算删除
        assert_eq!(outcome.removed_meta, 2);
        assert_eq!(outcome.meta, 1);
        let keys: Vec<&str> = restored.meta.iter().map(|m| m.key.as_str()).collect();
        assert!(keys.contains(&"keep"));
        let extra = restored.meta.iter().find(|m| m.key == "extra").unwrap();
        assert!(extra.value.is_empty(), "本机独有的键必须变成墓碑");
        let empty = restored.meta.iter().find(|m| m.key == "empty").unwrap();
        assert!(empty.value.is_empty());
        // 所有 ts 都盖成 now
        assert!(restored.meta.iter().all(|m| m.ts == "2026-02-01T00:00:00.000Z"));
    }

    #[test]
    fn keeps_assets_untouched() {
        let old = old_snapshot();
        let asset = AssetRow {
            id: "a.png".into(),
            belongs_to: "items".into(),
            mime: "image/png".into(),
            bytes: 10,
            created_at: "2026-01-01T00:00:00.000Z".into(),
            updated_at: "2026-01-01T00:00:00.000Z".into(),
            deleted: 0,
        };
        let (restored, _) = build_restored(
            "html.app-restore",
            "回滚",
            "html",
            "1.0.0",
            vec![],
            vec![],
            vec![asset.clone()],
            &old,
            "2026-02-01T00:00:00.000Z",
        );
        assert_eq!(restored.assets.len(), 1);
        assert_eq!(restored.assets[0].id, "a.png");
    }
}
