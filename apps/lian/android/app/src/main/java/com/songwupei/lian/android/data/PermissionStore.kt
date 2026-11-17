package com.songwupei.lian.android.data

import android.content.ContentValues
import android.database.sqlite.SQLiteDatabase

data class PermissionRow(
    val permission: String,
    val reason: String,
    val granted: Boolean,
    val askedAt: String,
)

data class PermissionInfo(val id: String, val reason: String, val available: Boolean)

/**
 * 权限是**执行依据**，不是记录。
 *
 * Android 版与鸿蒙版有一处有意的不同：**默认拒绝**。鸿蒙为了不打断已装应用
 * 采用了"没问过就算给"，Android 是新平台，没有历史包袱，从第一天就按
 * 最小权限来 —— 每个应用默认断网，用户在权限页明确打开才放行。
 */
class PermissionStore(private val helper: LianDatabase) {

    private val db: SQLiteDatabase get() = helper.writableDatabase

    fun declare(appId: String, ids: List<String>, reason: String): List<String> {
        val added = mutableListOf<String>()
        for (id in ids) {
            if (id.isEmpty()) continue
            val exists = db.rawQuery(
                "SELECT 1 FROM lian_permissions WHERE app_id = ? AND permission = ?",
                arrayOf(appId, id),
            ).use { it.moveToFirst() }
            if (exists) continue
            val values = ContentValues().apply {
                put("app_id", appId)
                put("permission", id)
                put("reason", reason.ifEmpty { describe(id) })
                put("granted", 0)
                putNull("asked_at")
            }
            db.insertWithOnConflict("lian_permissions", null, values, SQLiteDatabase.CONFLICT_IGNORE)
            added.add(id)
        }
        return added
    }

    fun decide(appId: String, permission: String, granted: Boolean) {
        val values = ContentValues().apply {
            put("app_id", appId)
            put("permission", permission)
            put("reason", describe(permission))
            put("granted", if (granted) 1 else 0)
            put("asked_at", nowIso())
        }
        db.insertWithOnConflict("lian_permissions", null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    fun list(appId: String): List<PermissionRow> {
        val rows = mutableMapOf<String, PermissionRow>()
        db.rawQuery(
            "SELECT permission, reason, granted, asked_at FROM lian_permissions " +
                "WHERE app_id = ? ORDER BY permission",
            arrayOf(appId),
        ).use { c ->
            while (c.moveToNext()) {
                val id = c.stringOf("permission")
                rows[id] = PermissionRow(
                    id, c.stringOf("reason"), c.intOf("granted") != 0, c.stringOf("asked_at"),
                )
            }
        }
        // 已知权限即使没有行也要出现在界面上：用户要能主动打开/关闭。
        return KNOWN_PERMISSIONS.map { info ->
            rows[info.id] ?: PermissionRow(info.id, info.reason, false, "")
        } + rows.values.filter { r -> KNOWN_PERMISSIONS.none { it.id == r.permission } }
    }

    /** 实际生效的权限。默认拒绝，只有显式 granted=1 才放行。 */
    fun granted(appId: String): Set<String> {
        val out = mutableSetOf<String>()
        db.rawQuery(
            "SELECT permission FROM lian_permissions WHERE app_id = ? AND granted = 1",
            arrayOf(appId),
        ).use { c ->
            while (c.moveToNext()) out.add(c.stringOf("permission"))
        }
        return out
    }

    fun isGranted(appId: String, permission: String): Boolean =
        db.rawQuery(
            "SELECT 1 FROM lian_permissions WHERE app_id = ? AND permission = ? AND granted = 1",
            arrayOf(appId, permission),
        ).use { it.moveToFirst() }

    fun deleteForApp(appId: String) {
        db.delete("lian_permissions", "app_id = ?", arrayOf(appId))
    }

    companion object {
        val KNOWN_PERMISSIONS = listOf(
            PermissionInfo("network", "访问网络", true),
            PermissionInfo("ai", "使用 AI 功能", false),
        )

        fun describe(id: String): String =
            KNOWN_PERMISSIONS.firstOrNull { it.id == id }?.reason ?: id

        fun isAvailable(id: String): Boolean =
            KNOWN_PERMISSIONS.firstOrNull { it.id == id }?.available == true
    }
}
