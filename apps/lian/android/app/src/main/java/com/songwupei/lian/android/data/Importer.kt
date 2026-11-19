package com.songwupei.lian.android.data

import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.util.Log
import androidx.sqlite.SQLiteConnection
import androidx.sqlite.SQLiteStatement
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import android.provider.OpenableColumns
import kotlinx.serialization.json.JsonPrimitive
import java.io.File

/**
 * 三种格式的导入，语义照搬鸿蒙：
 *  - `.html`       → appId `html.app-<nameHash>`，数据在容器
 *  - `.bento.html` → appId `bento.app-<nameHash>`，内容即数据
 *  - `.capsule`    → appId `capsule.app-<nameHash>`，代码 + 存档 + 资产一起搬
 */
private const val TAG = "LianImport"

class Importer(
    private val context: Context,
    private val registry: AppRegistry,
    private val docs: DocStore,
    private val assets: AssetStore,
) {

    private val importDir: File = File(context.cacheDir, "import").apply { mkdirs() }

    /**
     * 扫描 `filesDir/import/` 里等待导入的文件。
     *
     * 和鸿蒙侧同名方法一样：这是 `hdc`/`adb` 能直接投递文件的唯一入口
     * （应用沙箱普通文件管理器进不去）。导入成功的文件移到 `import/done/`，
     * 避免每次启动重复导入。
     */
    fun importPending(): List<ImportOutcome> {
        val dir = File(context.filesDir, "import")
        if (!dir.exists()) dir.mkdirs()
        val done = File(dir, "done").apply { mkdirs() }
        val results = mutableListOf<ImportOutcome>()
        val pending = (dir.listFiles() ?: emptyArray()).filter { it.isFile && !it.name.startsWith(".") }
        Log.i(TAG, "importPending: ${pending.size} 个文件（${pending.joinToString { it.name }}）")
        pending
            .filter { it.isFile && !it.name.startsWith(".") }
            .sortedBy { it.name }
            .forEach { file ->
                val r = try {
                    importFile(file, file.name)
                } catch (e: Throwable) {
                    Log.e(TAG, "importPending 失败: ${file.name}", e)
                    ImportOutcome(false, "", file.name, "导入异常：${e.message}")
                }
                Log.i(TAG, "import ${file.name} ok=${r.ok} msg=${r.message}")
                results.add(r)
                if (r.ok) {
                    try {
                        file.renameTo(File(done, file.name))
                    } catch (_: Exception) {
                    }
                }
            }
        return results
    }

    /** 从系统选择器 / 分享给的 Uri 导入。 */
    fun importUri(uri: Uri): ImportOutcome {
        val name = displayNameOf(uri) ?: uri.lastPathSegment ?: "未命名"
        val temp = File(importDir, "up-${System.currentTimeMillis()}-${sanitize(name)}")
        try {
            context.contentResolver.openInputStream(uri)?.use { input ->
                temp.outputStream().use { out -> input.copyTo(out) }
            } ?: return ImportOutcome(false, "", name, "打不开这个文件")
            return importFile(temp, name)
        } catch (e: Exception) {
            return ImportOutcome(false, "", name, "打不开「$name」：${e.message ?: "未知错误"}")
        } finally {
            temp.delete()
        }
    }

    /** 从沙箱里的文件导入（分享 Intent 会先落到 cache）。 */
    fun importFile(file: File, displayName: String): ImportOutcome {
        Log.i(TAG, "importFile: $displayName (${file.length()} 字节)")
        if (!file.exists()) return ImportOutcome(false, "", displayName, "文件不存在")
        val lower = displayName.lowercase()
        return try {
            when {
                lower.endsWith(".capsule") -> importCapsule(file, displayName)
                lower.endsWith(".bento.html") -> importBento(file.readText(), displayName)
                lower.endsWith(".html") || lower.endsWith(".htm") -> {
                    // 下载器/微信转存常把 .bento.html 改成 .html；按内容嗅探，
                    // 否则会当普通网页导入，丢掉 BENTO 的长按「更新运行时」。
                    val html = file.readText()
                    if (html.contains("application/bento+json")) {
                        importBento(html, displayName)
                    } else {
                        importHtml(html, displayName)
                    }
                }
                looksLikeSqlite(file) -> importCapsule(file, displayName)
                else -> {
                    val head = readHead(file, 512)
                    val text = String(head, Charsets.UTF_8).trimStart().lowercase()
                    if (text.startsWith("<!doctype") || text.startsWith("<html")) {
                        importHtml(file.readText(), displayName)
                    } else {
                        ImportOutcome(
                            false, "", displayName,
                            "奁只认 .html / .bento.html / .capsule 三种文件",
                        )
                    }
                }
            }
        } catch (e: Exception) {
            ImportOutcome(false, "", displayName, "读不懂「$displayName」：${e.message ?: "格式不对"}")
        }
    }

    fun importHtml(html: String, fileName: String): ImportOutcome {
        val fallback = fileName.replace(Regex("\\.html?$", RegexOption.IGNORE_CASE), "")
        val title = readHtmlTitle(html)
        val name = title.ifEmpty { fallback }.ifEmpty { "未命名" }
        val appId = "html.app-${shortHash(name)}"
        return installHtmlLike(
            appId = appId,
            name = name,
            html = html,
            format = AppFormat.HTML,
            version = "1.0.0",
            description = humanSize(html.toByteArray().size.toLong()),
        )
    }

    fun importBento(html: String, fileName: String): ImportOutcome {
        val fallback = fileName.replace(Regex("\\.bento\\.html$", RegexOption.IGNORE_CASE), "")
        val title = readBentoTitle(html)
        val name = title.ifEmpty { fallback }.ifEmpty { "未命名文档" }
        val appId = "bento.app-${shortHash(name)}"
        return installHtmlLike(
            appId = appId,
            name = name,
            html = html,
            format = AppFormat.BENTO,
            version = "1.0.0",
            description = humanSize(html.toByteArray().size.toLong()),
        )
    }

    private fun installHtmlLike(
        appId: String,
        name: String,
        html: String,
        format: AppFormat,
        version: String,
        description: String,
    ): ImportOutcome {
        val isFirst = !registry.isInstalled(appId)
        registry.writeAppFile(appId, "index.html", html)
        registry.writeManifest(
            appId,
            AppManifest(
                appId = appId,
                name = name,
                version = version,
                entry = "index.html",
                description = description,
                format = format,
                importedAt = nowIso(),
                contentHash = contentHash(html),
            )
        )
        return ImportOutcome(
            true, appId, name,
            if (isFirst) "已导入「$name」" else "已更新「$name」",
        )
    }

    /* ---------------- .capsule ---------------- */

    private fun importCapsule(file: File, displayName: String): ImportOutcome {
        val displayGuess = displayName.replace(Regex("\\.capsule$", RegexOption.IGNORE_CASE), "")
        var reader: CapsuleReader? = null
        return try {
            // 系统 SQLite 在部分 Android 版本上不支持 STRICT 表（3.37+ 才有），
            // 而 .capsule 的 schema 用了 STRICT。用 AndroidX 自带的 SQLite 打开。
            reader = CapsuleReader(BundledSQLiteDriver().open(file.absolutePath))
            val meta = reader.readKeyValue("app_meta")
            val name = meta["app_name"] ?: displayGuess
            val version = meta["app_version"] ?: "1.0.0"
            val html = reader.readActiveUi()
            if (html.isEmpty()) {
                return ImportOutcome(false, "", name, "这个 .capsule 里没有可用的界面（app_ui 没有 is_active=1 的行）")
            }
            val storage = reader.readKeyValue("doc_storage")
            val records = reader.readRecords()
            val bundleAssets = reader.readBundleAssets()

            val appId = "capsule.app-${shortHash(name)}"
            val isFirst = !registry.isInstalled(appId)
            // 新包没声明 update_url 时沿用旧地址 —— 作者漏了参数，
            // 不能让这个应用从此再也检查不了更新（STD-002 R7）
            val previous = registry.readManifest(appId)
            val description = describeBundle(storage.size, records.size)

            registry.writeAppFile(appId, "index.html", html)
            registry.writeManifest(
                appId,
                AppManifest(
                    appId = appId,
                    name = name,
                    version = version,
                    entry = "index.html",
                    description = description,
                    format = AppFormat.CAPSULE,
                    importedAt = nowIso(),
                    contentHash = contentHash(html),
                    updateUrl = meta["update_url"] ?: previous?.updateUrl ?: "",
                )
            )

            // 资产：文件每次重铺，行只在不存在时插
            if (bundleAssets.isNotEmpty()) {
                val dir = assets.dirOf(appId)
                if (!dir.exists()) dir.mkdirs()
                bundleAssets.forEach { a ->
                    val id = bundleAssetId(a.filename)
                    File(dir, id).writeBytes(a.bytes)
                    assets.insertIgnore(appId, id, "bundle", a.mime, a.bytes.size.toLong())
                }
            }

            // 随包结构化记录：行只在不存在时插
            var importedRecords = 0
            records.forEach { r ->
                try {
                    assertCollectionName(r.collection)
                    docs.insertIgnore(appId, r.collection, r.id, r.dataJson)
                    importedRecords++
                } catch (_: IllegalArgumentException) {
                    // 一条非法集合名不值得让整个应用导入失败
                }
            }

            // localStorage 只在首次导入时灌，之后归应用自己管
            var seeded = 0
            if (isFirst) {
                storage.forEach { (k, v) ->
                    docs.lsSet(appId, k, v)
                    seeded++
                }
            }
            val carried = describeBundle(seeded, importedRecords)
            ImportOutcome(
                true, appId, name,
                if (isFirst) {
                    "已导入「$name」v$version" + if (carried == "Capsule 应用") "" else "，$carried"
                } else {
                    "已更新「$name」v$version，数据保留"
                },
            )
        } catch (e: Exception) {
            ImportOutcome(false, "", displayGuess, "读不懂「$displayName」：${e.message ?: "不是有效的 capsule"}")
        } finally {
            try {
                reader?.close()
            } catch (_: Exception) {
            }
        }
    }

    private data class CapsuleRecord(val collection: String, val id: String, val dataJson: String)
    private data class BundleAsset(val filename: String, val mime: String, val bytes: ByteArray)

    /** 用 AndroidX 自带的 SQLite 读外部 .capsule；只读几条固定表。 */
    private class CapsuleReader(private val conn: SQLiteConnection) : AutoCloseable {

        fun tableExists(table: String): Boolean {
            val st = conn.prepare(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?"
            )
            try {
                st.bindText(1, table)
                return st.step()
            } finally {
                st.close()
            }
        }

        fun readKeyValue(table: String): Map<String, String> {
            if (!tableExists(table)) return emptyMap()
            val out = LinkedHashMap<String, String>()
            val st = conn.prepare("SELECT key, value FROM $table")
            try {
                while (st.step()) {
                    if (st.isNull(0)) continue
                    out[st.getText(0)] = if (st.isNull(1)) "" else st.getText(1)
                }
            } finally {
                st.close()
            }
            return out
        }

        fun readActiveUi(): String {
            if (!tableExists("app_ui")) return ""
            val st = conn.prepare(
                "SELECT html FROM app_ui WHERE is_active = 1 ORDER BY version DESC LIMIT 1"
            )
            try {
                return if (st.step() && !st.isNull(0)) st.getText(0) else ""
            } finally {
                st.close()
            }
        }

        fun readRecords(): List<CapsuleRecord> {
            if (!tableExists("doc_records")) return emptyList()
            val out = mutableListOf<CapsuleRecord>()
            val st = conn.prepare("SELECT collection, _id, data_json FROM doc_records")
            try {
                while (st.step()) {
                    out.add(
                        CapsuleRecord(
                            if (st.isNull(0)) "" else st.getText(0),
                            if (st.isNull(1)) "" else st.getText(1),
                            if (st.isNull(2)) "{}" else st.getText(2),
                        )
                    )
                }
            } finally {
                st.close()
            }
            return out
        }

        fun readBundleAssets(): List<BundleAsset> {
            if (!tableExists("app_assets")) return emptyList()
            val out = mutableListOf<BundleAsset>()
            val st = conn.prepare("SELECT filename, mime_type, data FROM app_assets ORDER BY id")
            try {
                while (st.step()) {
                    out.add(
                        BundleAsset(
                            if (st.isNull(0)) "" else st.getText(0),
                            if (st.isNull(1)) "application/octet-stream" else st.getText(1),
                            if (st.isNull(2)) ByteArray(0) else st.getBlob(2),
                        )
                    )
                }
            } finally {
                st.close()
            }
            return out
        }

        override fun close() {
            conn.close()
        }
    }

    /* ---------------- 小工具 ---------------- */

    private fun displayNameOf(uri: Uri): String? {
        if (uri.scheme == "file") return uri.lastPathSegment
        return try {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { c: Cursor ->
                    if (c.moveToFirst()) c.getString(0) else null
                }
        } catch (_: Exception) {
            null
        }
    }

    private fun looksLikeSqlite(file: File): Boolean {
        if (file.length() < 16) return false
        val head = readHead(file, 16)
        return String(head, Charsets.US_ASCII) == "SQLite format 3\u0000"
    }

    private fun readHead(file: File, max: Int): ByteArray {
        val buf = ByteArray(max)
        file.inputStream().use { input ->
            var n = 0
            while (n < max) {
                val read = input.read(buf, n, max - n)
                if (read <= 0) break
                n += read
            }
            return buf.copyOf(n)
        }
    }

    private fun sanitize(name: String): String =
        name.replace(Regex("[^A-Za-z0-9._-]"), "_").take(80).ifEmpty { "upload" }

    private fun describeBundle(storageKeys: Int, recordCount: Int): String {
        val parts = mutableListOf<String>()
        if (storageKeys > 0) parts.add("$storageKeys 项存档")
        if (recordCount > 0) parts.add("$recordCount 条记录")
        return if (parts.isEmpty()) "Capsule 应用" else "带 ${parts.joinToString("、")}"
    }

    private fun readHtmlTitle(html: String): String {
        val m = Regex("<title[^>]*>([\\s\\S]{0,200}?)</title>", RegexOption.IGNORE_CASE).find(html)
            ?: return ""
        return m.groupValues[1].replace(Regex("\\s+"), " ").trim()
    }

    private fun readBentoTitle(html: String): String {
        val at = html.indexOf("id=\"bento-doc\"")
        if (at >= 0) {
            val gt = html.indexOf('>', at)
            if (gt >= 0) {
                val end = minOf(gt + 4096, html.length)
                val head = html.substring(gt + 1, end)
                val m = Regex("\"title\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"").find(head)
                if (m != null) {
                    val unescaped = try {
                        (LianJson.parseToJsonElement("\"${m.groupValues[1]}\"") as JsonPrimitive).content
                    } catch (_: Exception) {
                        m.groupValues[1]
                    }
                    if (unescaped.isNotBlank()) return unescaped.trim()
                }
            }
        }
        val open = html.indexOf("<title>", ignoreCase = true)
        if (open >= 0) {
            val close = html.indexOf("</title>", open, ignoreCase = true)
            if (close > open) {
                val t = html.substring(open + 7, close).trim()
                if (t.isNotEmpty() && t != "bento/slides") return t
            }
        }
        return ""
    }

    private fun shortHash(s: String): String {
        var h = 5381L
        for (ch in s) {
            h = ((h * 33) xor ch.code.toLong()) and 0xFFFFFFFFL
        }
        return java.lang.Long.toHexString(h).padStart(8, '0')
    }

    private fun bundleAssetId(filename: String): String {
        var h = 5381L
        for (ch in filename) {
            h = ((h * 33) xor ch.code.toLong()) and 0xFFFFFFFFL
        }
        val dot = filename.lastIndexOf('.')
        val ext = if (dot > 0) filename.substring(dot + 1).lowercase() else ""
        val base = java.lang.Long.toString(h, 36)
        return if (ext.isEmpty()) "asset_bundle_$base" else "asset_bundle_$base.$ext"
    }
}
