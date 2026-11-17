package com.songwupei.lian.android.data

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

/**
 * 奁在 Android 上的主库。
 *
 * 表结构与鸿蒙侧 `db/RdbManager.ets` 对齐：
 *  - `doc_records` 单表装所有集合，按 app_id 隔离
 *  - `lian_assets` 只存元数据，字节在 filesDir/assets/<appId>/
 *  - `lian_permissions` 是执行依据（CSP / WebView 断网），不是记录
 *  - `app_meta` 替代鸿蒙的 per-app preferences
 *  - `sync_state` 存同步账本与本机影子时间戳
 *
 * 同步的远端快照只认 `doc_records` / `lian_assets` / `app_meta` / 代码目录，
 * 所以这张表就是两端互通的那一层。
 */
class LianDatabase private constructor(context: Context) :
    SQLiteOpenHelper(context.applicationContext, DB_NAME, null, DB_VERSION) {

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        db.setForeignKeyConstraintsEnabled(false)
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS doc_records (
                app_id      TEXT NOT NULL,
                collection  TEXT NOT NULL,
                _id         TEXT NOT NULL,
                _created_at TEXT NOT NULL,
                _updated_at TEXT NOT NULL,
                _deleted    INTEGER NOT NULL DEFAULT 0,
                data_json   TEXT NOT NULL,
                PRIMARY KEY (app_id, collection, _id)
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_doc_scope ON doc_records (app_id, collection)")
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_doc_scope_live ON doc_records (app_id, collection, _deleted)")

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS lian_assets (
                app_id      TEXT NOT NULL,
                _id         TEXT NOT NULL,
                belongs_to  TEXT,
                mime        TEXT NOT NULL,
                bytes       INTEGER NOT NULL DEFAULT 0,
                created_at  TEXT NOT NULL,
                _updated_at TEXT NOT NULL DEFAULT '',
                _deleted    INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (app_id, _id)
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_asset_belongs ON lian_assets (app_id, belongs_to)")

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS lian_permissions (
                app_id     TEXT NOT NULL,
                permission TEXT NOT NULL,
                reason     TEXT NOT NULL DEFAULT '',
                granted    INTEGER NOT NULL DEFAULT 0,
                asked_at   TEXT,
                PRIMARY KEY (app_id, permission)
            )
            """.trimIndent()
        )

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS app_meta (
                app_id TEXT NOT NULL,
                key    TEXT NOT NULL,
                value  TEXT NOT NULL,
                PRIMARY KEY (app_id, key)
            )
            """.trimIndent()
        )

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_state (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            )
            """.trimIndent()
        )
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        // 1.1.0 首发，没有历史版本需要迁移。以后加列时在这里写 ALTER。
        onCreate(db)
    }

    companion object {
        private const val DB_NAME = "lian.db"
        private const val DB_VERSION = 1

        @Volatile
        private var instance: LianDatabase? = null

        fun get(context: Context): LianDatabase = instance ?: synchronized(this) {
            instance ?: LianDatabase(context).also {
                it.writableDatabase
                instance = it
            }
        }
    }
}

/** 小工具：把 Cursor 用成一行行 Map，避免每处都记 index。 */
fun Cursor.stringOf(column: String): String {
    val i = getColumnIndexOrThrow(column)
    return if (isNull(i)) "" else getString(i)
}

fun Cursor.intOf(column: String): Int {
    val i = getColumnIndexOrThrow(column)
    return if (isNull(i)) 0 else getInt(i)
}

fun Cursor.longOf(column: String): Long {
    val i = getColumnIndexOrThrow(column)
    return if (isNull(i)) 0L else getLong(i)
}

fun SQLiteDatabase.insertOrThrowValues(table: String, values: ContentValues): Long =
    insertOrThrow(table, null, values)
