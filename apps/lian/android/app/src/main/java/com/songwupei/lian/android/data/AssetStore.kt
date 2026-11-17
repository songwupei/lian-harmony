package com.songwupei.lian.android.data

import android.content.ContentValues
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.util.Base64
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File
import com.songwupei.lian.android.data.LianWeb.ASSET_BASE

data class AssetRow(
    val id: String,
    val belongsTo: String,
    val mime: String,
    val bytes: Long,
    val createdAt: String,
    val updatedAt: String,
    val deleted: Int,
)

/**
 * 二进制资产。字节落在 `filesDir/assets/<appId>/<assetId>`，元数据在
 * `lian_assets`。assetId 自带扩展名，资源路由靠后缀推 MIME。
 */
class AssetStore(private val helper: LianDatabase, private val assetsRoot: File) {

    private val db: SQLiteDatabase get() = helper.writableDatabase
    private val extRe = Regex("^[a-z0-9]{1,8}$")
    private val maxBytes = 20L * 1024 * 1024

    fun dirOf(appId: String): File = File(assetsRoot, appId)

    fun pathOf(appId: String, assetId: String): File = File(dirOf(appId), assetId)

    fun add(appId: String, payload: JsonObject): JsonObject {
        val belongsTo = optString(payload, "belongsTo") ?: ""
        val mime = optString(payload, "mime") ?: "application/octet-stream"
        val ext = (optString(payload, "ext") ?: "").lowercase()
        val data = reqString(payload, "data")
        require(ext.isEmpty() || extRe.matches(ext)) { "扩展名非法: $ext" }
        val approx = data.length.toLong() * 3 / 4
        require(approx <= maxBytes) { "资产超过 ${maxBytes / 1024 / 1024}MB 上限" }

        val bytes = try {
            Base64.decode(data, Base64.NO_WRAP)
        } catch (e: IllegalArgumentException) {
            throw IllegalArgumentException("资产数据不是合法 base64")
        }
        val id = if (ext.isEmpty()) newAssetId() else "${newAssetId()}.$ext"
        val dir = dirOf(appId)
        if (!dir.exists()) dir.mkdirs()
        val file = File(dir, id)
        file.writeBytes(bytes)

        val now = nowIso()
        val values = ContentValues().apply {
            put("app_id", appId)
            put("_id", id)
            put("belongs_to", belongsTo)
            put("mime", mime)
            put("bytes", bytes.size)
            put("created_at", now)
            put("_updated_at", now)
            put("_deleted", 0)
        }
        try {
            db.insertOrThrow("lian_assets", null, values)
        } catch (e: Exception) {
            file.delete()
            throw e
        }
        return JsonObject(
            linkedMapOf(
                "id" to JsonPrimitive(id),
                "url" to JsonPrimitive(ASSET_BASE + id),
            )
        )
    }

    fun list(appId: String, belongsTo: String?): String {
        val items = mutableListOf<String>()
        val where = if (belongsTo != null) {
            "app_id = ? AND belongs_to = ? AND _deleted = 0"
        } else {
            "app_id = ? AND _deleted = 0"
        }
        val args = if (belongsTo != null) arrayOf(appId, belongsTo) else arrayOf(appId)
        db.rawQuery(
            "SELECT _id, belongs_to, mime, bytes FROM lian_assets WHERE $where ORDER BY created_at ASC, rowid ASC",
            args,
        ).use { c ->
            while (c.moveToNext()) {
                items.add(
                    "{" +
                        "\"id\":${jsonQuote(c.stringOf("_id"))}," +
                        "\"url\":${jsonQuote(ASSET_BASE + c.stringOf("_id"))}," +
                        "\"belongsTo\":${jsonQuote(c.stringOf("belongs_to"))}," +
                        "\"mime\":${jsonQuote(c.stringOf("mime"))}," +
                        "\"bytes\":${c.longOf("bytes")}" +
                        "}"
                )
            }
        }
        return items.joinToString(prefix = "[", postfix = "]", separator = ",")
    }

    fun meta(appId: String, id: String): String {
        db.rawQuery(
            "SELECT _id, belongs_to, mime, bytes FROM lian_assets " +
                "WHERE app_id = ? AND _id = ? AND _deleted = 0",
            arrayOf(appId, id),
        ).use { c ->
            if (!c.moveToFirst()) return "null"
            return "{" +
                "\"id\":${jsonQuote(id)}," +
                "\"url\":${jsonQuote(ASSET_BASE + id)}," +
                "\"belongsTo\":${jsonQuote(c.stringOf("belongs_to"))}," +
                "\"mime\":${jsonQuote(c.stringOf("mime"))}," +
                "\"bytes\":${c.longOf("bytes")}" +
                "}"
        }
    }

    fun readBase64(appId: String, id: String): String? {
        if (isTombstoned(appId, id)) return null
        val file = pathOf(appId, id)
        if (!file.exists()) return null
        return Base64.encodeToString(file.readBytes(), Base64.NO_WRAP)
    }

    fun remove(appId: String, id: String) {
        pathOf(appId, id).delete()
        val values = ContentValues().apply {
            put("_deleted", 1)
            put("_updated_at", nowIso())
        }
        db.update("lian_assets", values, "app_id = ? AND _id = ?", arrayOf(appId, id))
    }

    fun deleteAll(appId: String, belongsTo: String): Int {
        val ids = mutableListOf<String>()
        db.rawQuery(
            "SELECT _id FROM lian_assets WHERE app_id = ? AND belongs_to = ?",
            arrayOf(appId, belongsTo),
        ).use { c ->
            while (c.moveToNext()) ids.add(c.stringOf("_id"))
        }
        ids.forEach { pathOf(appId, it).delete() }
        val values = ContentValues().apply {
            put("_deleted", 1)
            put("_updated_at", nowIso())
        }
        db.update(
            "lian_assets", values,
            "app_id = ? AND belongs_to = ?", arrayOf(appId, belongsTo),
        )
        return ids.size
    }

    /** 导入 .capsule 的随包资产：元数据行只在不存在时插。 */
    fun insertIgnore(appId: String, id: String, belongsTo: String, mime: String, bytes: Long) {
        val now = nowIso()
        db.execSQL(
            "INSERT OR IGNORE INTO lian_assets " +
                "(app_id, _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted) " +
                "VALUES (?, ?, ?, ?, ?, ?, ?, 0)",
            arrayOf(appId, id, belongsTo, mime, bytes, now, now),
        )
    }

    fun count(appId: String): Int {
        db.rawQuery(
            "SELECT COUNT(*) AS n FROM lian_assets WHERE app_id = ? AND _deleted = 0",
            arrayOf(appId),
        ).use { return if (it.moveToFirst()) it.intOf("n") else 0 }
    }

    fun rawRows(appId: String): List<AssetRow> {
        val out = mutableListOf<AssetRow>()
        db.rawQuery(
            "SELECT _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted " +
                "FROM lian_assets WHERE app_id = ?",
            arrayOf(appId),
        ).use { c ->
            while (c.moveToNext()) out.add(readRow(c))
        }
        return out
    }

    fun applyAssets(appId: String, rows: List<AssetRow>): Int {
        if (rows.isEmpty()) return 0
        db.beginTransaction()
        try {
            rows.forEach { r ->
                val values = ContentValues().apply {
                    put("belongs_to", r.belongsTo)
                    put("mime", r.mime)
                    put("bytes", r.bytes)
                    put("_updated_at", r.updatedAt)
                    put("_deleted", r.deleted)
                }
                val updated = db.update(
                    "lian_assets", values,
                    "app_id = ? AND _id = ? AND _updated_at <= ?",
                    arrayOf(appId, r.id, r.updatedAt),
                )
                if (updated == 0) {
                    val insert = ContentValues().apply {
                        put("app_id", appId)
                        put("_id", r.id)
                        put("belongs_to", r.belongsTo)
                        put("mime", r.mime)
                        put("bytes", r.bytes)
                        put("created_at", r.createdAt)
                        put("_updated_at", r.updatedAt)
                        put("_deleted", r.deleted)
                    }
                    db.insertWithOnConflict(
                        "lian_assets", null, insert, SQLiteDatabase.CONFLICT_IGNORE,
                    )
                }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        return rows.size
    }

    fun assetFingerprint(appId: String): String {
        db.rawQuery(
            "SELECT MAX(_updated_at) AS t, COUNT(*) AS n FROM lian_assets WHERE app_id = ?",
            arrayOf(appId),
        ).use { c ->
            if (!c.moveToFirst()) return "|0"
            return "${c.stringOf("t")}|${c.longOf("n")}"
        }
    }

    fun hasAsset(appId: String, id: String): Boolean = pathOf(appId, id).exists()

    fun sizeOf(appId: String, id: String): Long {
        val f = pathOf(appId, id)
        return if (f.exists()) f.length() else -1
    }

    fun writeBytes(appId: String, id: String, bytes: ByteArray) {
        val dir = dirOf(appId)
        if (!dir.exists()) dir.mkdirs()
        pathOf(appId, id).writeBytes(bytes)
    }

    fun readBytes(appId: String, id: String): ByteArray? {
        val f = pathOf(appId, id)
        return if (f.exists()) f.readBytes() else null
    }

    fun deleteBytes(appId: String, id: String) {
        pathOf(appId, id).delete()
    }

    fun deleteAllBytes(appId: String) {
        dirOf(appId).deleteRecursively()
    }

    private fun isTombstoned(appId: String, id: String): Boolean {
        db.rawQuery(
            "SELECT _deleted FROM lian_assets WHERE app_id = ? AND _id = ?",
            arrayOf(appId, id),
        ).use { c ->
            if (!c.moveToFirst()) return true
            return c.intOf("_deleted") != 0
        }
    }

    private fun readRow(c: Cursor): AssetRow = AssetRow(
        id = c.stringOf("_id"),
        belongsTo = c.stringOf("belongs_to"),
        mime = c.stringOf("mime"),
        bytes = c.longOf("bytes"),
        createdAt = c.stringOf("created_at"),
        updatedAt = c.stringOf("_updated_at"),
        deleted = c.intOf("_deleted"),
    )
}
