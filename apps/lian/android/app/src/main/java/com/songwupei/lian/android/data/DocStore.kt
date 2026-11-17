package com.songwupei.lian.android.data

import android.content.ContentValues
import android.database.sqlite.SQLiteDatabase
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** 集合名规则：字母开头，字母/数字/下划线，最长 32；允许驼峰。 */
private val COLLECTION_RE = Regex("^[A-Za-z][A-Za-z0-9_]{0,31}$")
private const val RESERVED_PREFIX = "capsule_"

/** appId：反向域名风格，只允许小写字母、数字、点、连字符。 */
private val APP_ID_RE = Regex("^[a-z0-9][a-z0-9.-]{2,63}$")

fun assertCollectionName(name: String) {
    require(COLLECTION_RE.matches(name)) {
        "集合名非法（需匹配 ${COLLECTION_RE.pattern}）: $name"
    }
    require(!name.startsWith(RESERVED_PREFIX)) {
        "集合名前缀 $RESERVED_PREFIX 为容器保留: $name"
    }
}

fun assertAppId(appId: String) {
    require(APP_ID_RE.matches(appId)) { "appId 非法（需匹配 ${APP_ID_RE.pattern}）: $appId" }
}

/**
 * 结构化文档 + meta + localStorage 镜像。
 *
 * 与鸿蒙 `CollectionApi` / `MetaApi` / `LocalStorageApi` 同一套协议：
 *  - 文档原样存 `data_json`，查询返回原文（只保证带 `_id`）
 *  - 删除是软删，同步靠墓碑传播
 *  - localStorage 是 `capsule_localstorage` 集合的镜像
 */
class DocStore(private val helper: LianDatabase) {

    private val db: SQLiteDatabase get() = helper.writableDatabase

    /* ---------------- 文档 ---------------- */

    fun insert(appId: String, payload: JsonObject): String {
        val collection = reqString(payload, "c")
        assertCollectionName(collection)
        val docText = reqString(payload, "doc")
        val element = try {
            LianJson.parseToJsonElement(docText)
        } catch (e: Exception) {
            throw IllegalArgumentException("doc 不是合法 JSON: ${e.message}")
        }
        val id = newId()
        val now = nowIso()
        val doc = withId(element, id)
        val values = ContentValues().apply {
            put("app_id", appId)
            put("collection", collection)
            put("_id", id)
            put("_created_at", now)
            put("_updated_at", now)
            put("_deleted", 0)
            put("data_json", doc.toString())
        }
        db.insertOrThrow("doc_records", null, values)
        return id
    }

    fun find(appId: String, payload: JsonObject): String {
        val collection = reqString(payload, "c")
        assertCollectionName(collection)
        val query = optObject(payload, "q")
        val sort = optObject(payload, "sort")
        val includeDeleted = optBool(payload, "includeDeleted", false)
        val limit = optInt(payload, "limit", 0)
        val skip = optInt(payload, "skip", 0)

        val matched = matching(appId, collection, query, includeDeleted)
        val sorted = QueryEngine.sort(matched, sort)
        val page = sorted.drop(if (skip > 0) skip else 0).let {
            if (limit > 0) it.take(limit) else it
        }
        return page.joinToString(prefix = "[", postfix = "]") { it.row.doc }
    }

    fun findOne(appId: String, payload: JsonObject): String {
        val collection = reqString(payload, "c")
        assertCollectionName(collection)
        val query = optObject(payload, "q")
        val sort = optObject(payload, "sort")
        val includeDeleted = optBool(payload, "includeDeleted", false)
        val matched = matching(appId, collection, query, includeDeleted)
        val sorted = QueryEngine.sort(matched, sort)
        return sorted.firstOrNull()?.row?.doc ?: "null"
    }

    fun count(appId: String, payload: JsonObject): Int {
        val collection = reqString(payload, "c")
        assertCollectionName(collection)
        val query = optObject(payload, "q")
        val includeDeleted = optBool(payload, "includeDeleted", false)
        return matching(appId, collection, query, includeDeleted).size
    }

    fun update(appId: String, payload: JsonObject): Int {
        val collection = reqString(payload, "c")
        assertCollectionName(collection)
        val patchText = reqString(payload, "patch")
        val patch = LianJson.parseToJsonElement(patchText)
        val query = optObject(payload, "q")
        val includeDeleted = optBool(payload, "includeDeleted", false)
        val rows = matching(appId, collection, query, includeDeleted)
        if (rows.isEmpty()) return 0
        val now = nowIso()
        var changed = 0
        db.beginTransaction()
        try {
            for (candidate in rows) {
                val mergedRaw = mergePatch(candidate.doc, patch)
                val merged = if (mergedRaw is JsonObject) {
                    val map = LinkedHashMap<String, JsonElement>()
                    map["_id"] = JsonPrimitive(candidate.row.id)
                    for ((k, v) in mergedRaw) if (k != "_id") map[k] = v
                    JsonObject(map)
                } else {
                    JsonObject(
                        linkedMapOf(
                            "_id" to JsonPrimitive(candidate.row.id),
                            "value" to mergedRaw,
                        )
                    )
                }
                val values = ContentValues().apply {
                    put("data_json", merged.toString())
                    put("_updated_at", now)
                }
                changed += db.update(
                    "doc_records", values,
                    "app_id = ? AND collection = ? AND _id = ?",
                    arrayOf(appId, collection, candidate.row.id),
                )
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        return changed
    }

    fun remove(appId: String, payload: JsonObject): Int {
        val collection = reqString(payload, "c")
        assertCollectionName(collection)
        val query = optObject(payload, "q")
        val rows = matching(appId, collection, query, includeDeleted = false)
        if (rows.isEmpty()) return 0
        val now = nowIso()
        var changed = 0
        db.beginTransaction()
        try {
            for (candidate in rows) {
                val values = ContentValues().apply {
                    put("_deleted", 1)
                    put("_updated_at", now)
                }
                changed += db.update(
                    "doc_records", values,
                    "app_id = ? AND collection = ? AND _id = ? AND _deleted = 0",
                    arrayOf(appId, collection, candidate.row.id),
                )
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        return changed
    }

    fun totalRows(appId: String): Int {
        db.rawQuery(
            "SELECT COUNT(*) AS n FROM doc_records WHERE app_id = ? AND _deleted = 0",
            arrayOf(appId),
        ).use { return if (it.moveToFirst()) it.intOf("n") else 0 }
    }

    fun collections(appId: String): List<String> {
        val out = mutableListOf<String>()
        db.rawQuery(
            "SELECT DISTINCT collection FROM doc_records WHERE app_id = ? ORDER BY collection",
            arrayOf(appId),
        ).use { c ->
            while (c.moveToNext()) out.add(c.stringOf("collection"))
        }
        return out
    }

    private fun matching(
        appId: String,
        collection: String,
        query: JsonObject?,
        includeDeleted: Boolean,
    ): List<QueryEngine.Candidate> {
        val rows = loadRows(appId, collection)
        val candidates = rows.mapNotNull { QueryEngine.parseCandidate(it) }
        return candidates.filter { candidate ->
            (includeDeleted || candidate.row.deleted == 0) &&
                QueryEngine.matches(candidate, query)
        }
    }

    private fun loadRows(appId: String, collection: String): List<DocRow> {
        val out = mutableListOf<DocRow>()
        db.rawQuery(
            "SELECT collection, _id, _created_at, _updated_at, _deleted, data_json " +
                "FROM doc_records WHERE app_id = ? AND collection = ? ORDER BY rowid",
            arrayOf(appId, collection),
        ).use { c ->
            while (c.moveToNext()) out.add(readRow(c))
        }
        return out
    }

    /* ---------------- 同步用的原始读写 ---------------- */

    fun rawRows(appId: String): List<DocRow> {
        val out = mutableListOf<DocRow>()
        db.rawQuery(
            "SELECT collection, _id, _created_at, _updated_at, _deleted, data_json " +
                "FROM doc_records WHERE app_id = ? ORDER BY collection, _id",
            arrayOf(appId),
        ).use { c ->
            while (c.moveToNext()) out.add(readRow(c))
        }
        return out
    }

    /** 导入 .capsule 的随包记录：行只在不存在时插，保留用户删过的墓碑。 */
    fun insertIgnore(appId: String, collection: String, id: String, docJson: String) {
        val now = nowIso()
        db.execSQL(
            "INSERT OR IGNORE INTO doc_records " +
                "(app_id, collection, _id, _created_at, _updated_at, _deleted, data_json) " +
                "VALUES (?, ?, ?, ?, ?, 0, ?)",
            arrayOf(appId, collection, id, now, now, docJson),
        )
    }

    fun docAppIds(): List<String> {
        val out = mutableListOf<String>()
        db.rawQuery("SELECT DISTINCT app_id FROM doc_records", null).use { c ->
            while (c.moveToNext()) out.add(c.stringOf("app_id"))
        }
        return out
    }

    /**
     * 同步落地：只 upsert，带时间戳 guard，绝不删行。
     *
     * 不用 SQL `ON CONFLICT ... DO UPDATE`：那是 SQLite 3.24+ 的语法，
     * 而 minSdk 26 自带的 SQLite 是 3.18。这里用 update + insert 两步，
     * 语义完全一样，老系统也能跑。
     */
    fun applyRows(appId: String, rows: List<DocRow>): Int {
        if (rows.isEmpty()) return 0
        db.beginTransaction()
        try {
            rows.forEach { r ->
                val values = ContentValues().apply {
                    put("_created_at", r.createdAt)
                    put("_updated_at", r.updatedAt)
                    put("_deleted", r.deleted)
                    put("data_json", r.doc)
                }
                val updated = db.update(
                    "doc_records", values,
                    "app_id = ? AND collection = ? AND _id = ? AND _updated_at <= ?",
                    arrayOf(appId, r.collection, r.id, r.updatedAt),
                )
                if (updated == 0) {
                    val insert = ContentValues().apply {
                        put("app_id", appId)
                        put("collection", r.collection)
                        put("_id", r.id)
                        put("_created_at", r.createdAt)
                        put("_updated_at", r.updatedAt)
                        put("_deleted", r.deleted)
                        put("data_json", r.doc)
                    }
                    db.insertWithOnConflict(
                        "doc_records", null, insert, SQLiteDatabase.CONFLICT_IGNORE,
                    )
                }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        return rows.size
    }

    fun docFingerprint(appId: String): String = scalar(
        "SELECT MAX(_updated_at) AS t, COUNT(*) AS n FROM doc_records WHERE app_id = ?",
        appId,
    )

    private fun scalar(sql: String, appId: String): String {
        db.rawQuery(sql, arrayOf(appId)).use { c ->
            if (!c.moveToFirst()) return "|0"
            val t = c.stringOf("t")
            return "$t|${c.longOf("n")}"
        }
    }

    /* ---------------- meta ---------------- */

    fun metaGetAll(appId: String): JsonObject {
        val map = LinkedHashMap<String, JsonElement>()
        db.rawQuery(
            "SELECT key, value FROM app_meta WHERE app_id = ? ORDER BY key",
            arrayOf(appId),
        ).use { c ->
            while (c.moveToNext()) {
                map[c.stringOf("key")] = JsonPrimitive(c.stringOf("value"))
            }
        }
        return JsonObject(map)
    }

    fun rawMeta(appId: String): Map<String, String> {
        val map = LinkedHashMap<String, String>()
        db.rawQuery(
            "SELECT key, value FROM app_meta WHERE app_id = ?",
            arrayOf(appId),
        ).use { c ->
            while (c.moveToNext()) map[c.stringOf("key")] = c.stringOf("value")
        }
        return map
    }

    fun metaSet(appId: String, key: String, value: JsonElement?) {
        val text = metaString(value)
        val values = ContentValues().apply {
            put("app_id", appId)
            put("key", key)
            put("value", text)
        }
        db.insertWithOnConflict("app_meta", null, values, SQLiteDatabase.CONFLICT_REPLACE)
        SyncStateStore(db).put(metaTsKey(appId, key), nowIso())
    }

    fun metaRemove(appId: String, key: String) {
        db.delete("app_meta", "app_id = ? AND key = ?", arrayOf(appId, key))
        SyncStateStore(db).put(metaTsKey(appId, key), nowIso())
    }

    fun applyMeta(appId: String, puts: Map<String, String>, deletes: List<String>) {
        if (puts.isEmpty() && deletes.isEmpty()) return
        db.beginTransaction()
        try {
            for ((k, v) in puts) {
                val values = ContentValues().apply {
                    put("app_id", appId)
                    put("key", k)
                    put("value", v)
                }
                db.insertWithOnConflict("app_meta", null, values, SQLiteDatabase.CONFLICT_REPLACE)
            }
            for (k in deletes) {
                db.delete("app_meta", "app_id = ? AND key = ?", arrayOf(appId, k))
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    /* ---------------- localStorage 镜像 ---------------- */

    fun lsDump(appId: String): String {
        val pairs = mutableListOf<String>()
        db.rawQuery(
            "SELECT _id, data_json FROM doc_records " +
                "WHERE app_id = ? AND collection = ? AND _deleted = 0",
            arrayOf(appId, LS_COLLECTION),
        ).use { c ->
            while (c.moveToNext()) {
                pairs.add("${jsonQuote(c.stringOf("_id"))}:${c.stringOf("data_json")}")
            }
        }
        return pairs.joinToString(prefix = "{", postfix = "}", separator = ",")
    }

    fun lsSet(appId: String, key: String, value: String) {
        val now = nowIso()
        val values = ContentValues().apply {
            put("data_json", jsonQuote(value))
            put("_updated_at", now)
            put("_deleted", 0)
        }
        val updated = db.update(
            "doc_records", values,
            "app_id = ? AND collection = ? AND _id = ?",
            arrayOf(appId, LS_COLLECTION, key),
        )
        if (updated == 0) {
            val insert = ContentValues().apply {
                put("app_id", appId)
                put("collection", LS_COLLECTION)
                put("_id", key)
                put("_created_at", now)
                put("_updated_at", now)
                put("_deleted", 0)
                put("data_json", jsonQuote(value))
            }
            db.insertOrThrow("doc_records", null, insert)
        }
    }

    fun lsRemove(appId: String, key: String) {
        db.execSQL(
            "UPDATE doc_records SET _deleted = 1, _updated_at = ? " +
                "WHERE app_id = ? AND collection = ? AND _id = ?",
            arrayOf(nowIso(), appId, LS_COLLECTION, key),
        )
    }

    fun lsClear(appId: String) {
        db.execSQL(
            "UPDATE doc_records SET _deleted = 1, _updated_at = ? " +
                "WHERE app_id = ? AND collection = ? AND _deleted = 0",
            arrayOf(nowIso(), appId, LS_COLLECTION),
        )
    }

    /* ---------------- 删除应用数据 ---------------- */

    fun deleteAppData(appId: String) {
        db.beginTransaction()
        try {
            db.delete("doc_records", "app_id = ?", arrayOf(appId))
            db.delete("lian_assets", "app_id = ?", arrayOf(appId))
            db.delete("app_meta", "app_id = ?", arrayOf(appId))
            db.delete("lian_permissions", "app_id = ?", arrayOf(appId))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    private fun readRow(c: android.database.Cursor): DocRow = DocRow(
        collection = c.stringOf("collection"),
        id = c.stringOf("_id"),
        createdAt = c.stringOf("_created_at"),
        updatedAt = c.stringOf("_updated_at"),
        deleted = c.intOf("_deleted"),
        doc = c.stringOf("data_json"),
    )

    companion object {
        const val LS_COLLECTION = "capsule_localstorage"
    }
}

/** `_id` 塞进文档里：应用读 `record._id` 时不需要知道主键列。 */
private fun withId(element: JsonElement, id: String): JsonObject {
    val obj = when (element) {
        is JsonObject -> element
        else -> JsonObject(linkedMapOf("value" to element))
    }
    val out = LinkedHashMap<String, JsonElement>()
    out["_id"] = JsonPrimitive(id)
    for ((k, v) in obj) if (k != "_id") out[k] = v
    return JsonObject(out)
}

fun metaTsKey(appId: String, key: String): String = "metaTs.$appId.$key"
