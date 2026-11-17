package com.songwupei.lian.android.data

import android.content.ContentValues
import android.database.sqlite.SQLiteDatabase

/**
 * 同步账本 + meta 影子时间戳。
 *
 * 与鸿蒙 `SyncState` 同一套键名（`fp.<appId>`、`etag.<appId>`、
 * `metaTs.<appId>.<key>`……），所以换端时账本语义一致。
 */
class SyncStateStore(private val db: SQLiteDatabase) {

    fun get(key: String): String {
        db.rawQuery("SELECT value FROM sync_state WHERE key = ?", arrayOf(key)).use { c ->
            return if (c.moveToFirst()) c.stringOf("value") else ""
        }
    }

    fun put(key: String, value: String) {
        val values = ContentValues().apply {
            put("key", key)
            put("value", value)
        }
        db.insertWithOnConflict("sync_state", null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    fun remove(key: String) {
        db.delete("sync_state", "key = ?", arrayOf(key))
    }

    fun clear() {
        db.delete("sync_state", null, null)
    }

    /** 清掉某个应用的账本（应用被移除时用）。 */
    fun clearForApp(appId: String) {
        db.delete(
            "sync_state",
            "key = ? OR key = ? OR key = ? OR key = ? OR key LIKE ? OR key LIKE ?",
            arrayOf(
                "fp.$appId", "etag.$appId", "codeFp.$appId", "codeIso.$appId",
                "metaTs.$appId.%", "trash.%$appId",
            ),
        )
    }
}
