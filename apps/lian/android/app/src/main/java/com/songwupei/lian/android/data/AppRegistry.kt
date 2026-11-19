package com.songwupei.lian.android.data

import android.content.Context
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File
import java.text.Collator
import java.util.Locale

enum class AppFormat(val raw: String, val label: String) {
    BUILTIN("builtin", "应用"),
    CAPSULE("capsule", "CAPSULE"),
    BENTO("bento", "BENTO"),
    HTML("html", "HTML");

    companion object {
        fun parse(raw: String?): AppFormat = when (raw) {
            "capsule" -> CAPSULE
            "bento" -> BENTO
            "html" -> HTML
            else -> BUILTIN
        }

        fun note(format: AppFormat): String =
            if (format == HTML) "数据不在文件里" else ""
    }
}

data class AppManifest(
    val appId: String,
    val name: String,
    val version: String,
    val entry: String,
    val description: String,
    val format: AppFormat,
    val importedAt: String,
    val contentHash: String,
    /** 自升级源（STD-002）。空串 = 这个应用不支持「检查更新」。 */
    val updateUrl: String = "",
)

data class ImportOutcome(
    val ok: Boolean,
    val appId: String,
    val name: String,
    val message: String,
)

/**
 * 应用仓库：`filesDir/apps/<appId>/manifest.json + index.html`，与鸿蒙同布局。
 * 数据在数据库和 assets/ 里，移除应用只删代码目录，数据保留。
 */
class AppRegistry(private val context: Context) {

    val appsRoot: File = File(context.filesDir, "apps")

    fun appDirOf(appId: String): File {
        assertAppId(appId)
        return File(appsRoot, appId)
    }

    fun scan(): List<AppManifest> {
        val root = appsRoot
        if (!root.exists()) return emptyList()
        val found = (root.listFiles() ?: emptyArray())
            .filter { it.isDirectory && !it.name.startsWith("_") }
            .mapNotNull { readManifest(it.name) }
            .toMutableList()
        val collator = Collator.getInstance(Locale.CHINA)
        found.sortWith { a, b -> collator.compare(a.name, b.name) }
        return found
    }

    fun readManifest(appId: String): AppManifest? {
        if (!appId.matches(Regex("^[a-z0-9][a-z0-9.-]{2,63}$"))) return null
        val dir = File(appsRoot, appId)
        val file = File(dir, "manifest.json")
        if (!file.exists()) return null
        return try {
            val o = parseObject(file.readText())
            AppManifest(
                appId = appId,
                name = optString(o, "name") ?: appId,
                version = optString(o, "version") ?: "0.0.0",
                entry = optString(o, "entry") ?: "index.html",
                description = optString(o, "description") ?: "",
                format = AppFormat.parse(optString(o, "format")),
                importedAt = optString(o, "importedAt") ?: "",
                contentHash = optString(o, "contentHash") ?: "",
                updateUrl = optString(o, "updateUrl") ?: "",
            )
        } catch (_: Exception) {
            null
        }
    }

    fun writeManifest(appId: String, manifest: AppManifest) {
        val dir = appDirOf(appId)
        dir.mkdirs()
        val o = JsonObject(
            linkedMapOf(
                "appId" to JsonPrimitive(manifest.appId),
                "name" to JsonPrimitive(manifest.name),
                "version" to JsonPrimitive(manifest.version),
                "entry" to JsonPrimitive(manifest.entry),
                "description" to JsonPrimitive(manifest.description),
                "format" to JsonPrimitive(manifest.format.raw),
                "importedAt" to JsonPrimitive(manifest.importedAt),
                "contentHash" to JsonPrimitive(manifest.contentHash),
                "updateUrl" to JsonPrimitive(manifest.updateUrl),
            )
        )
        writeAppFile(appId, "manifest.json", o.toString())
    }

    fun readAppFile(appId: String, name: String): String? {
        val f = File(appDirOf(appId), name)
        return if (f.exists()) try {
            f.readText()
        } catch (_: Exception) {
            null
        } else null
    }

    fun writeAppFile(appId: String, name: String, text: String) {
        val dir = appDirOf(appId)
        dir.mkdirs()
        val target = File(dir, name)
        val tmp = File(dir, "$name.tmp")
        tmp.writeText(text)
        if (target.exists()) target.delete()
        if (!tmp.renameTo(target)) {
            target.writeText(text)
            tmp.delete()
        }
    }

    fun appFileMtime(appId: String, name: String): Long {
        val f = File(appDirOf(appId), name)
        return if (f.exists()) f.lastModified() else 0L
    }

    /** 只删代码目录。数据（DB / assets）故意保留，与鸿蒙 `remove()` 一致。 */
    fun remove(appId: String): Boolean {
        val dir = appDirOf(appId)
        if (!dir.exists()) return false
        dir.deleteRecursively()
        return true
    }

    fun isInstalled(appId: String): Boolean = File(appDirOf(appId), "manifest.json").exists()

    fun allAppIds(): List<String> {
        if (!appsRoot.exists()) return emptyList()
        return (appsRoot.listFiles() ?: emptyArray()).filter { it.isDirectory }.map { it.name }
    }
}
