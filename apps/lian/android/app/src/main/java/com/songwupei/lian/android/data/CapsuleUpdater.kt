package com.songwupei.lian.android.data

import android.content.Context
import com.songwupei.lian.android.sync.DavClient
import com.songwupei.lian.android.sync.SyncConfig
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

/**
 * 胶囊应用的自升级（协议：STD-002）。
 *
 * 和鸿蒙那边 `CapsuleUpdater.ets` 是同一套行为，**不要各改一套**：
 *
 *   读 manifest.json → 比 version → 下载胶囊 → 校验 sha256 → 导入器换代码
 *
 * 胶囊是「代码在文件里、数据在数据库里」，所以整份换掉就行 ——
 * `Importer.importFile()` 本来就是「只换代码、保留用户数据」，
 * 和用户手动重新导入走同一条路。
 */
class CapsuleUpdater(
    private val context: Context,
    private val registry: AppRegistry,
    private val importer: Importer,
) {
    data class Result(val ok: Boolean, val changed: Boolean, val message: String)

    private val client: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()

    fun update(appId: String): Result {
        val app = registry.readManifest(appId) ?: return fail("找不到这个应用")
        val base = app.updateUrl.trim().trimEnd('/')
        if (base.isEmpty()) return fail("这个应用没有声明更新地址")
        val useDav = base.startsWith("dav://")
        var dav: DavClient? = null
        var davPath = ""
        if (useDav) {
            /*
             * 私有/作者自测更新源：`dav://updates/<slug>` 相对奁的网盘同步根目录，
             * 用设备上已经配置好的 WebDAV 凭据鉴权下载。公开源继续用 HTTPS。
             */
            davPath = base.removePrefix("dav://").trimStart('/')
            if (!isSafeRelativePath(davPath)) {
                return fail("更新地址里的网盘路径不合法，已放弃")
            }
            val cfg = try {
                SyncConfig(context).load()
            } catch (e: Exception) {
                return fail("读取网盘配置失败：${describe(e)}")
            }
            if (cfg == null || cfg.base.isBlank() || cfg.user.isBlank() || cfg.secret.isBlank()) {
                return fail("这个应用的更新源在网盘里，请先在「设置 → 网盘同步」配置网盘")
            }
            dav = DavClient(cfg.base, cfg.user, cfg.secret, cfg.root)
        }

        // ---- 1. 远端清单 ----
        val manifestText = try {
            if (dav != null) {
                dav.readText("$davPath/manifest.json")
                    ?: return fail("读取更新清单失败：网盘上没有这份清单")
            } else {
                getText("$base/manifest.json")
            }
        } catch (e: Exception) {
            return fail("读取更新清单失败：${describe(e)}")
        }
        val remote = try {
            parseObject(manifestText)
        } catch (e: Exception) {
            return fail("更新清单不是合法 JSON，已放弃")
        }
        val version = optString(remote, "version") ?: ""
        val file = optString(remote, "file") ?: ""
        val sha = (optString(remote, "sha256") ?: "").lowercase()
        if (version.isEmpty() || file.isEmpty()) {
            return fail("更新清单缺 version 或 file，已放弃")
        }
        if (!isSafeFileName(file)) {
            return fail("更新清单的 file 不合法，已放弃")
        }

        // ---- 2. 版本相同就不下载 ----
        if (version == app.version) {
            return Result(true, false, "已经是最新的（v$version）")
        }

        // ---- 3. 下载 ----
        val bytes = try {
            if (dav != null) {
                dav.readBytes("$davPath/$file")
                    ?: return fail("下载失败：网盘上没有这个文件")
            } else {
                getBytes("$base/$file")
            }
        } catch (e: Exception) {
            return fail("下载失败：${describe(e)}")
        }
        if (bytes.isEmpty()) return fail("下载到的是空文件，已放弃")

        // ---- 4. 校验 ----
        if (sha.isNotEmpty()) {
            val actual = sha256Hex(bytes)
            if (actual != sha) {
                return fail("校验和不匹配，已放弃（没动你的应用）")
            }
        }

        // ---- 5. 落暂存，交给导入器 ----
        val staged = File(context.cacheDir, "update-${sanitize(appId)}.capsule")
        return try {
            staged.writeBytes(bytes)
            val outcome = importer.importFile(staged, staged.name)
            if (outcome.ok) Result(true, true, outcome.message)
            else Result(false, false, outcome.message)
        } catch (e: Exception) {
            fail("导入失败：${describe(e)}")
        } finally {
            staged.delete()
        }
    }

    private fun getBytes(url: String): ByteArray {
        val request = Request.Builder().url(url).build()
        client.newCall(request).execute().use { response ->
            if (!response.isSuccessful) {
                throw IOException("HTTP ${response.code}")
            }
            return response.body?.bytes() ?: throw IOException("空响应")
        }
    }

    private fun getText(url: String): String = String(getBytes(url), Charsets.UTF_8)

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val out = StringBuilder(digest.size * 2)
        for (b in digest) {
            out.append("%02x".format(b.toInt() and 0xFF))
        }
        return out.toString()
    }

    private fun sanitize(id: String): String =
        id.map { if (it.isLetterOrDigit() || it == '-' || it == '_' || it == '.') it else '-' }
            .joinToString("")

    private fun describe(e: Exception): String = e.message ?: e.javaClass.simpleName

    private fun fail(message: String): Result = Result(false, false, message)

    private fun isSafeRelativePath(path: String): Boolean {
        if (path.isEmpty()) return false
        return path.split('/').all { it.isNotEmpty() && it != "." && it != ".." }
    }

    /** STD-002 R2：清单里的 file 只能是同目录下的纯文件名。 */
    private fun isSafeFileName(name: String): Boolean =
        name.isNotEmpty() && !name.contains('/') && !name.contains('\\') &&
            !name.contains("..") && !name.contains("://") && !name.contains('?')
}
