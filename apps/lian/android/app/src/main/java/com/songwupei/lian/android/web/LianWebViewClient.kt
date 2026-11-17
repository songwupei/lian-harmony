package com.songwupei.lian.android.web

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import com.songwupei.lian.android.data.AppRegistry
import com.songwupei.lian.android.data.AssetStore
import com.songwupei.lian.android.data.DocStore
import com.songwupei.lian.android.data.LianWeb
import com.songwupei.lian.android.data.PermissionStore
import java.io.ByteArrayInputStream
import java.io.File

/**
 * 容器的资源出口：`https://lian.local` 下的所有请求都从这里出。
 *
 * 与鸿蒙 `SchemeRouter` 同一套安全边界：
 *  - appId 只认构造时传入的当前应用，不认 URL 里的 host
 *  - 任何 `..` / 反斜杠 / NUL 一律拒绝，不做"规范化后放行"
 *  - `/v1/` 只映射到随包 assets，`/asset/` 只映射到当前应用的附件目录
 */
class LianWebViewClient(
    private val context: Context,
    private val appId: String,
    private val entry: String,
    private val registry: AppRegistry,
    private val assets: AssetStore,
    private val docs: DocStore,
    private val permissions: PermissionStore,
    private val onError: (String) -> Unit,
) : WebViewClient() {

    private fun networkGranted(): Boolean = permissions.isGranted(appId, "network")

    override fun shouldInterceptRequest(
        view: WebView,
        request: WebResourceRequest,
    ): WebResourceResponse? {
        val url = request.url.toString()
        if (url.startsWith(LianWeb.ORIGIN)) {
            return try {
                serve(request.url)
            } catch (e: Exception) {
                plain(500, "500 ${e.message ?: "读取失败"}")
            }
        }
        val scheme = request.url.scheme?.lowercase()
        if ((scheme == "http" || scheme == "https") && !networkGranted()) {
            return plain(403, "这个应用没有联网权限")
        }
        return null
    }

    private fun serve(uri: Uri): WebResourceResponse {
        val path = uri.path ?: return plain(404, "404 Not Found")

        if (path.startsWith("/v1/")) {
            val rel = path.removePrefix("/v1/")
            if (unsafeRel(rel)) return plain(403, "403 Forbidden")
            return try {
                val bytes = context.assets.open("v1/$rel").use { it.readBytes() }
                respond(mimeOf(rel), bytes, null)
            } catch (_: Exception) {
                plain(404, "404 $rel")
            }
        }

        if (path.startsWith("/asset/")) {
            val id = path.removePrefix("/asset/")
            if (id.isEmpty() || id.contains('/') || id.contains('\\')) {
                return plain(403, "403 Forbidden")
            }
            val file = assets.pathOf(appId, id)
            if (!file.exists()) return plain(404, "404 $id")
            return respond(mimeOf(id), file.readBytes(), null)
        }

        if (path.startsWith("/app/")) {
            val rest = path.removePrefix("/app/")
            val slash = rest.indexOf('/')
            if (slash <= 0) return plain(404, "404 Not Found")
            val hostApp = rest.substring(0, slash)
            if (hostApp != appId) return plain(403, "403 跨应用访问被拒")
            val rel = rest.substring(slash + 1)
            if (unsafeRel(rel)) return plain(403, "403 Forbidden")
            val dir = registry.appDirOf(appId)
            val file = File(dir, rel)
            val canonical = file.canonicalFile
            if (!canonical.path.startsWith(dir.canonicalFile.path + File.separator)) {
                return plain(403, "403 Forbidden")
            }
            if (!canonical.exists() || !canonical.isFile) return plain(404, "404 $rel")
            val mime = mimeOf(rel)
            if (rel == entry) {
                val html = canonical.readText()
                val injected = ShimInjector.inject(html, docs.lsDump(appId))
                val granted = permissions.granted(appId)
                return respond(mime, injected.toByteArray(Charsets.UTF_8), Csp.build(granted))
            }
            val bytes = canonical.readBytes()
            return respond(mime, bytes, null)
        }

        return plain(404, "404 Not Found")
    }

    private fun unsafeRel(rel: String): Boolean {
        if (rel.isEmpty() || rel.contains('\\') || rel.contains('\u0000')) return true
        return rel.split('/').any { it == ".." }
    }

    private fun respond(mime: String, bytes: ByteArray, csp: String?): WebResourceResponse {
        val headers = mutableMapOf(
            "Cache-Control" to "no-store",
            "X-Content-Type-Options" to "nosniff",
        )
        if (csp != null) headers["Content-Security-Policy"] = csp
        // 文本一律按 UTF-8 交给 WebView；二进制给 null 让它自己判断
        val encoding = if (isText(mime)) "UTF-8" else null
        return WebResourceResponse(mime, encoding, 200, "OK", headers, ByteArrayInputStream(bytes))
    }

    private fun plain(code: Int, body: String): WebResourceResponse {
        val headers = mapOf("Cache-Control" to "no-store")
        return WebResourceResponse(
            "text/plain", "UTF-8", code, if (code == 200) "OK" else "Error",
            headers, ByteArrayInputStream(body.toByteArray(Charsets.UTF_8)),
        )
    }

    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
        val url = request.url
        val s = url.toString()
        if (s.startsWith(LianWeb.ORIGIN)) return false
        val scheme = url.scheme?.lowercase()
        if (scheme == "http" || scheme == "https") {
            if (!networkGranted()) {
                onError("这个应用没有联网权限，已拦下外部链接")
                return true
            }
            return false // 留在容器 WebView 里，应用自己的导航
        }
        if (scheme == "mailto" || scheme == "tel") {
            return try {
                context.startActivity(Intent(Intent.ACTION_VIEW, url).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                true
            } catch (_: Exception) {
                true
            }
        }
        return true
    }

    override fun onReceivedError(
        view: WebView,
        request: WebResourceRequest,
        error: android.webkit.WebResourceError,
    ) {
        if (request.isForMainFrame) {
            onError("页面打不开：${error.description}")
        }
    }

    companion object {
        private val MIME = mapOf(
            "html" to "text/html",
            "htm" to "text/html",
            "js" to "application/javascript",
            "mjs" to "application/javascript",
            "css" to "text/css",
            "json" to "application/json",
            "txt" to "text/plain",
            "md" to "text/plain",
            "png" to "image/png",
            "jpg" to "image/jpeg",
            "jpeg" to "image/jpeg",
            "gif" to "image/gif",
            "webp" to "image/webp",
            "svg" to "image/svg+xml",
            "ico" to "image/x-icon",
            "woff" to "font/woff",
            "woff2" to "font/woff2",
            "ttf" to "font/ttf",
            "otf" to "font/otf",
            "mp3" to "audio/mpeg",
            "wav" to "audio/wav",
            "mp4" to "video/mp4",
            "pdf" to "application/pdf",
            "wasm" to "application/wasm",
        )

        fun mimeOf(path: String): String {
            val dot = path.lastIndexOf('.')
            if (dot < 0) return "application/octet-stream"
            return MIME[path.substring(dot + 1).lowercase()] ?: "application/octet-stream"
        }

        fun isText(mime: String): Boolean =
            mime.startsWith("text/") ||
                mime == "application/javascript" ||
                mime == "application/json" ||
                mime == "image/svg+xml"
    }
}
