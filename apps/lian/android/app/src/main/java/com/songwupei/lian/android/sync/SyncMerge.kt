package com.songwupei.lian.android.sync

import com.songwupei.lian.android.data.AssetRow
import com.songwupei.lian.android.data.DocRow
import com.songwupei.lian.android.data.jsonQuote
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * 远端快照的编解码与合并 —— 逐条移植鸿蒙 `services/sync/SyncMerge.ts`。
 *
 * 这个文件是两端互通的**格式契约**：canonical() 的输出必须逐字节一致，
 * 否则两端会一直互相覆盖、每次同步都白写一次网盘。改任何一条比较规则前，
 * 先读鸿蒙文件头的注释——那些规则旁边写的都是它挡住的具体后果。
 */
const val SNAPSHOT_VERSION = 1

data class MetaEntry(val key: String, val value: String, val ts: String)

data class AppSnapshot(
    val v: Int = SNAPSHOT_VERSION,
    val appId: String,
    val name: String,
    val format: String,
    val codeVersion: String,
    val codeUpdatedAt: String,
    val rows: List<DocRow>,
    val meta: List<MetaEntry>,
    val assets: List<AssetRow>,
)

data class MergeResult(val merged: AppSnapshot, val conflicts: Int)

data class ParseOutcome(val snapshot: AppSnapshot?, val error: String)

fun rowKey(r: DocRow): String = r.collection + "\u0000" + r.id

/** 行胜负：先比 _updated_at，平局比 doc 字节序——两端必须算出同一个赢家。 */
fun cmpRow(l: DocRow, r: DocRow): Int {
    if (l.updatedAt != r.updatedAt) return if (l.updatedAt > r.updatedAt) 1 else -1
    if (l.doc == r.doc) return 0
    return if (l.doc > r.doc) 1 else -1
}

fun cmpMeta(l: MetaEntry, r: MetaEntry): Int {
    if (l.ts != r.ts) return if (l.ts > r.ts) 1 else -1
    if (l.value == r.value) return 0
    return if (l.value > r.value) 1 else -1
}

fun cmpAsset(l: AssetRow, r: AssetRow): Int {
    if (l.updatedAt != r.updatedAt) return if (l.updatedAt > r.updatedAt) 1 else -1
    return l.deleted.compareTo(r.deleted)
}

private fun <T> unionByKey(
    local: List<T>,
    remote: List<T>,
    keyOf: (T) -> String,
    cmp: (T, T) -> Int,
    sameContent: (T, T) -> Boolean,
): Pair<List<T>, Int> {
    val index = LinkedHashMap<String, T>()
    local.forEach { index[keyOf(it)] = it }
    var conflicts = 0
    remote.forEach { r ->
        val k = keyOf(r)
        val l = index[k]
        if (l == null) {
            index[k] = r
        } else {
            val verdict = cmp(l, r)
            if (verdict < 0) {
                if (!sameContent(l, r)) conflicts++
                index[k] = r
            } else if (verdict > 0 && !sameContent(l, r)) {
                conflicts++
            }
        }
    }
    return index.values.toList() to conflicts
}

private fun sameRowContent(a: DocRow, b: DocRow): Boolean =
    a.collection == b.collection && a.id == b.id && a.createdAt == b.createdAt &&
        a.deleted == b.deleted && a.doc == b.doc

private fun sameMetaContent(a: MetaEntry, b: MetaEntry): Boolean =
    a.key == b.key && a.value == b.value

private fun sameAssetContent(a: AssetRow, b: AssetRow): Boolean =
    a.id == b.id && a.belongsTo == b.belongsTo && a.mime == b.mime &&
        a.bytes == b.bytes && a.createdAt == b.createdAt && a.deleted == b.deleted

fun mergeSnapshot(local: AppSnapshot, remote: AppSnapshot?): MergeResult {
    if (remote == null) return MergeResult(local, 0)
    val (rows, rowConflicts) = unionByKey(local.rows, remote.rows, ::rowKey, ::cmpRow, ::sameRowContent)
    val (meta, metaConflicts) = unionByKey(local.meta, remote.meta, { it.key }, ::cmpMeta, ::sameMetaContent)
    val (assets, assetConflicts) = unionByKey(local.assets, remote.assets, { it.id }, ::cmpAsset, ::sameAssetContent)
    return MergeResult(
        AppSnapshot(
            v = SNAPSHOT_VERSION,
            appId = local.appId,
            name = local.name.ifEmpty { remote.name },
            format = local.format.ifEmpty { remote.format },
            codeVersion = local.codeVersion,
            codeUpdatedAt = local.codeUpdatedAt,
            rows = rows,
            meta = meta,
            assets = assets,
        ),
        rowConflicts + metaConflicts + assetConflicts,
    )
}

/**
 * 快照 → 文本。
 *
 * 手写拼接而不是 JSON.stringify：键顺序必须由这里写死，同样的内容在两端
 * 得到逐字节同样的文本，才能用一次字符串比较跳过 PUT。
 */
fun canonical(s: AppSnapshot): String {
    val parts = mutableListOf<String>()
    parts.add("{\"v\":$SNAPSHOT_VERSION")
    parts.add(",\"appId\":${jsonQuote(s.appId)}")
    parts.add(",\"name\":${jsonQuote(s.name)}")
    parts.add(",\"format\":${jsonQuote(s.format)}")
    parts.add(",\"code\":{\"version\":${jsonQuote(s.codeVersion)},\"updatedAt\":${jsonQuote(s.codeUpdatedAt)}}")

    val byCollection = LinkedHashMap<String, MutableList<DocRow>>()
    s.rows.forEach { byCollection.getOrPut(it.collection) { mutableListOf() }.add(it) }
    val names = byCollection.keys.sorted()
    parts.add(",\"collections\":{")
    names.forEachIndexed { i, name ->
        val rows = byCollection[name]!!.sortedBy { it.id }
        if (i > 0) parts.add(",")
        parts.add("${jsonQuote(name)}:[")
        rows.forEachIndexed { j, r ->
            if (j > 0) parts.add(",")
            parts.add(
                "{\"_id\":${jsonQuote(r.id)}" +
                    ",\"_created_at\":${jsonQuote(r.createdAt)}" +
                    ",\"_updated_at\":${jsonQuote(r.updatedAt)}" +
                    ",\"_deleted\":${r.deleted}" +
                    ",\"doc\":${jsonQuote(r.doc)}}"
            )
        }
        parts.add("]")
    }
    parts.add("}")

    val meta = s.meta.sortedBy { it.key }
    parts.add(",\"meta\":{")
    meta.forEachIndexed { i, m ->
        if (i > 0) parts.add(",")
        parts.add("${jsonQuote(m.key)}:${jsonQuote(m.value)}")
    }
    parts.add("}")
    parts.add(",\"metaTs\":{")
    meta.forEachIndexed { i, m ->
        if (i > 0) parts.add(",")
        parts.add("${jsonQuote(m.key)}:${jsonQuote(m.ts)}")
    }
    parts.add("}")

    val assets = s.assets.sortedBy { it.id }
    parts.add(",\"assets\":[")
    assets.forEachIndexed { i, a ->
        if (i > 0) parts.add(",")
        parts.add(
            "{\"_id\":${jsonQuote(a.id)}" +
                ",\"belongsTo\":${jsonQuote(a.belongsTo)}" +
                ",\"mime\":${jsonQuote(a.mime)}" +
                ",\"bytes\":${a.bytes}" +
                ",\"_created_at\":${jsonQuote(a.createdAt)}" +
                ",\"_updated_at\":${jsonQuote(a.updatedAt)}" +
                ",\"_deleted\":${a.deleted}}"
        )
    }
    parts.add("]}")
    return parts.joinToString("")
}

private fun asArray(value: kotlinx.serialization.json.JsonElement?): JsonArray =
    value as? JsonArray ?: JsonArray(emptyList())

private fun asObject(value: kotlinx.serialization.json.JsonElement?): JsonObject? =
    value as? JsonObject

private fun str(value: kotlinx.serialization.json.JsonElement?): String =
    (value as? JsonPrimitive)?.takeIf { it.isString }?.content ?: ""

private fun num(value: kotlinx.serialization.json.JsonElement?): Int =
    (value as? JsonPrimitive)?.content?.toDoubleOrNull()?.toInt() ?: 0

private fun lng(value: kotlinx.serialization.json.JsonElement?): Long =
    (value as? JsonPrimitive)?.content?.toDoubleOrNull()?.toLong() ?: 0L

fun parseSnapshot(text: String): ParseOutcome {
    val raw = try {
        com.songwupei.lian.android.data.LianJson.parseToJsonElement(text) as? JsonObject
    } catch (_: Exception) {
        null
    } ?: return ParseOutcome(null, "云端文件不是合法的 JSON")

    val v = num(raw["v"])
    if (v > SNAPSHOT_VERSION) {
        return ParseOutcome(null, "云端数据来自更新版本的奁（格式 v$v），本机读不了")
    }
    if (v < 1) return ParseOutcome(null, "云端文件缺少格式版本号")

    val rows = mutableListOf<DocRow>()
    asObject(raw["collections"])?.forEach { (name, list) ->
        asArray(list).forEach { item ->
            val o = item as? JsonObject ?: return@forEach
            val id = str(o["_id"])
            if (id.isEmpty()) return@forEach
            rows.add(
                DocRow(
                    collection = name,
                    id = id,
                    createdAt = str(o["_created_at"]),
                    updatedAt = str(o["_updated_at"]),
                    deleted = num(o["_deleted"]),
                    doc = str(o["doc"]),
                )
            )
        }
    }

    val meta = mutableListOf<MetaEntry>()
    val metaObj = asObject(raw["meta"])
    val tsObj = asObject(raw["metaTs"])
    if (metaObj != null) {
        metaObj.forEach { (key, value) ->
            meta.add(MetaEntry(key, str(value), str(tsObj?.get(key))))
        }
        val alive = meta.map { it.key }.toSet()
        tsObj?.forEach { (key, ts) ->
            if (key !in alive) meta.add(MetaEntry(key, "", str(ts)))
        }
    }

    val assets = mutableListOf<AssetRow>()
    asArray(raw["assets"]).forEach { item ->
        val o = item as? JsonObject ?: return@forEach
        val id = str(o["_id"])
        if (id.isEmpty()) return@forEach
        assets.add(
            AssetRow(
                id = id,
                belongsTo = str(o["belongsTo"]),
                mime = str(o["mime"]),
                bytes = lng(o["bytes"]),
                createdAt = str(o["_created_at"]),
                updatedAt = str(o["_updated_at"]),
                deleted = num(o["_deleted"]),
            )
        )
    }

    val code = asObject(raw["code"])
    return ParseOutcome(
        AppSnapshot(
            v = v,
            appId = str(raw["appId"]),
            name = str(raw["name"]),
            format = str(raw["format"]),
            codeVersion = str(code?.get("version")),
            codeUpdatedAt = str(code?.get("updatedAt")),
            rows = rows,
            meta = meta,
            assets = assets,
        ),
        "",
    )
}

/** manifest 里的内容指纹。读不到返回空串。 */
fun hashOf(manifest: String): String =
    Regex("\"contentHash\"\\s*:\\s*\"([^\"]*)\"").find(manifest)?.groupValues?.get(1) ?: ""

fun versionOf(manifest: String): String {
    val o = try {
        com.songwupei.lian.android.data.LianJson.parseToJsonElement(manifest) as? JsonObject
    } catch (_: Exception) {
        null
    }
    return str(o?.get("version"))
}

/**
 * 两侧应用本体是不是同一份。
 * 只有一侧有指纹 → false（判为不同）：否则云端那份会永远停在没指纹的旧版本。
 */
fun sameCode(localHash: String, remoteHash: String, localVersion: String, remoteVersion: String): Boolean {
    if (localHash.isNotEmpty() && remoteHash.isNotEmpty()) return localHash == remoteHash
    if (localHash.isEmpty() && remoteHash.isEmpty()) {
        return localVersion.isNotEmpty() && localVersion == remoteVersion
    }
    return false
}

fun maxRowTime(s: AppSnapshot): String {
    var max = ""
    s.rows.forEach { if (it.updatedAt > max) max = it.updatedAt }
    s.meta.forEach { if (it.ts > max) max = it.ts }
    if (s.codeUpdatedAt > max) max = s.codeUpdatedAt
    return max
}

fun countTombstones(s: AppSnapshot): Int =
    s.rows.count { it.deleted != 0 } + s.assets.count { it.deleted != 0 }
