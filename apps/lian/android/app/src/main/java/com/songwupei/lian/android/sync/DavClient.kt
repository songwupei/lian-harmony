package com.songwupei.lian.android.sync

import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.w3c.dom.Element
import java.io.ByteArrayInputStream
import java.net.URLDecoder
import java.net.URLEncoder
import java.util.concurrent.TimeUnit
import javax.xml.parsers.DocumentBuilderFactory

data class StorageEntry(
    val name: String,
    val path: String,
    val isDir: Boolean,
    val size: Long,
    val etag: String,
)

data class WriteOutcome(
    val ok: Boolean,
    val conflict: Boolean,
    val code: Int,
    val etag: String,
    val raceCaught: Boolean = false,
)

data class CheckStep(val label: String, val ok: Boolean, val detail: String)

class DavException(val code: Int, message: String) : Exception(message)

/**
 * WebDAV 后端。与鸿蒙 `WebDavBackend` 同一组语义：
 *  - etag 三态：`""` 无条件写、`"*"` 必须不存在、其他为 If-Match
 *  - 列表一次 PROPFIND 拿全量，同步稳态只发这一条
 *  - 412 当冲突信号，由上层重读重合并
 */
class DavClient(
    base: String,
    private val user: String,
    private val password: String,
    private val root: String,
) {
    private val base = if (base.endsWith('/')) base else "$base/"
    private val rootClean = root.trim('/').ifEmpty { "奁" }

    private val client = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(30, TimeUnit.SECONDS)
        .build()

    private fun auth(): String {
        val raw = "$user:$password"
        return "Basic " + android.util.Base64.encodeToString(
            raw.toByteArray(Charsets.UTF_8), android.util.Base64.NO_WRAP
        )
    }

    /** 逐段 encode —— 整串编码会把 `/` 也编掉，中文目录名就拼不出来了。 */
    private fun url(path: String): String {
        val parts = (rootClean + "/" + path).split('/').filter { it.isNotEmpty() }
        val sb = StringBuilder(base)
        for (p in parts) {
            sb.append(URLEncoder.encode(p, "UTF-8").replace("+", "%20")).append('/')
        }
        return sb.toString()
    }

    private fun fileUrl(path: String): String = url(path).trimEnd('/')

    private fun request(method: String, path: String, body: okhttp3.RequestBody? = null,
                        headers: Map<String, String> = emptyMap(), asFile: Boolean = true): okhttp3.Response {
        val builder = Request.Builder()
            .url(if (asFile) fileUrl(path) else url(path))
            .header("Authorization", auth())
            .header("User-Agent", "LianAndroid/1.1.0")
        headers.forEach { (k, v) -> builder.header(k, v) }
        builder.method(method, body)
        try {
            val response = client.newCall(builder.build()).execute()
            val code = response.code
            if (code == 0 || code == 408 || code == 429 || code >= 500) {
                response.close()
                // 一次重试足够；上层还有自己的重试
                val retry = client.newCall(builder.build()).execute()
                return retry
            }
            return response
        } catch (e: Exception) {
            throw DavException(0, "网络不通，检查一下有没有连网（${e.message}）")
        }
    }

    fun ensureDirs(dirs: List<String>) {
        for (dir in dirs) {
            val r = request("MKCOL", dir, asFile = false)
            r.use {
                if (it.code in 200..299 || it.code == 405 || it.code == 301 || it.code == 409) return@use
                if (it.code == 401) throw DavException(401, describe(401))
                // 目录已存在时不同服务端返回 405/301；其他状态不致命，继续
            }
        }
    }

    fun list(dir: String): List<StorageEntry> {
        val body = """<?xml version="1.0" encoding="utf-8"?>
            <d:propfind xmlns:d="DAV:">
              <d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/></d:prop>
            </d:propfind>""".trimIndent()
            .toRequestBody("application/xml; charset=utf-8".toMediaType())
        val r = request("PROPFIND", dir, body, mapOf("Depth" to "1"), asFile = false)
        r.use {
            if (it.code == 404) return emptyList()
            if (!it.isSuccessful) throw DavException(it.code, describe(it.code))
            return parseList(it.body?.bytes() ?: ByteArray(0), dir)
        }
    }

    fun readText(path: String): String? {
        val r = request("GET", path)
        r.use {
            if (it.code == 404) return null
            if (!it.isSuccessful) throw DavException(it.code, describe(it.code))
            return it.body?.string()
        }
    }

    fun readBytes(path: String): ByteArray? {
        val r = request("GET", path)
        r.use {
            if (it.code == 404) return null
            if (!it.isSuccessful) throw DavException(it.code, describe(it.code))
            return it.body?.bytes()
        }
    }

    fun writeText(path: String, text: String, etag: String): WriteOutcome =
        put(path, text.toByteArray(Charsets.UTF_8), "text/plain; charset=utf-8", etag)

    fun writeBytes(path: String, bytes: ByteArray, etag: String): WriteOutcome =
        put(path, bytes, "application/octet-stream", etag)

    private fun put(path: String, bytes: ByteArray, mime: String, etag: String): WriteOutcome {
        // If-None-Match 在坚果云上会被忽略，所以"必须不存在"由自己先查一次。
        if (etag == "*") {
            val exists = try {
                list(parentOf(path)).any { it.name == nameOf(path) }
            } catch (_: Exception) {
                false
            }
            if (exists) {
                return WriteOutcome(false, true, 412, "", raceCaught = true)
            }
        }
        val headers = mutableMapOf<String, String>()
        if (etag == "*") headers["If-None-Match"] = "*"
        else if (etag.isNotEmpty()) headers["If-Match"] = etag
        val r = request(
            "PUT", path, bytes.toRequestBody(mime.toMediaType()), headers
        )
        r.use {
            val newEtag = it.header("ETag") ?: ""
            return when {
                it.isSuccessful -> WriteOutcome(true, false, it.code, newEtag)
                it.code == 412 || it.code == 409 -> WriteOutcome(false, true, it.code, newEtag)
                else -> WriteOutcome(false, false, it.code, newEtag)
            }
        }
    }

    fun remove(path: String): Boolean {
        val r = request("DELETE", path)
        r.use { return it.isSuccessful || it.code == 404 }
    }

    fun check(): List<CheckStep> {
        val steps = mutableListOf<CheckStep>()
        try {
            val entries = list("")
            steps.add(CheckStep("目录可读", true, "根目录 ${entries.size} 项"))
        } catch (e: DavException) {
            steps.add(CheckStep("目录可读", false, describe(e.code)))
            return steps
        }
        try {
            ensureDirs(listOf("", ".lian-check"))
            steps.add(CheckStep("目录可写", true, "MKCOL 正常"))
        } catch (e: DavException) {
            steps.add(CheckStep("目录可写", false, describe(e.code)))
        }
        return steps
    }

    private fun parseList(xml: ByteArray, dir: String): List<StorageEntry> {
        val factory = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
        val doc = try {
            factory.newDocumentBuilder().parse(ByteArrayInputStream(xml))
        } catch (e: Exception) {
            throw DavException(0, "网盘返回的目录列表读不懂")
        }
        val out = mutableListOf<StorageEntry>()
        val responses = doc.getElementsByTagNameNS("*", "response")
        for (i in 0 until responses.length) {
            val response = responses.item(i) as? Element ?: continue
            val hrefEl = first(response, "href") ?: continue
            val href = hrefEl.textContent.trim()
            if (href.isEmpty()) continue
            var decoded = try {
                URLDecoder.decode(href, "UTF-8")
            } catch (_: Exception) {
                href
            }
            if (decoded.contains('?')) decoded = decoded.substringBefore('?')
            // 有的服务端返回绝对 URL；只取 path 部分再比较
            if (decoded.contains("://")) {
                decoded = try {
                    java.net.URI(decoded).path ?: decoded
                } catch (_: Exception) {
                    decoded
                }
            }
            val trimmed = decoded.trimEnd('/')
            val name = trimmed.substringAfterLast('/')
            if (name.isEmpty()) continue
            val isDir = first(response, "collection") != null
            val size = first(response, "getcontentlength")?.textContent?.trim()?.toLongOrNull() ?: 0L
            val etag = first(response, "getetag")?.textContent?.trim() ?: ""
            // 请求目录自身也会出现在 PROPFIND 结果里；按完整路径跳过，
            // 不能按"名字等于自己的最后一段"—— 那样会把所有子目录都误杀。
            val selfPath = ("/" + rootClean + "/" + dir)
                .replace(Regex("/+"), "/")
                .trimEnd('/')
            if (trimmed.trimEnd('/') == selfPath) continue
            out.add(StorageEntry(name, trimmed, isDir, size, etag))
        }
        return out
    }

    private fun first(parent: Element, localName: String): Element? {
        val list = parent.getElementsByTagNameNS("*", localName)
        return if (list.length > 0) list.item(0) as? Element else null
    }

    private fun parentOf(path: String): String = path.substringBeforeLast('/', "")

    private fun nameOf(path: String): String = path.substringAfterLast('/')

    companion object {
        fun describe(code: Int): String = when (code) {
            0 -> "网络不通，检查一下有没有连网"
            401 -> "账号或应用密码不对（坚果云要的是「应用密码」，不是登录密码）"
            403 -> "这个账号没有权限访问该目录"
            404 -> "目录不存在"
            412 -> "文件在同步过程中被别处改过"
            429 -> "请求太频繁，稍后再试"
            503 -> "网盘限流了（坚果云免费版每 30 分钟有请求次数上限），过一会儿再同步"
            else -> if (code >= 500) "网盘那边出错了（HTTP $code），过一会儿再试" else "HTTP $code"
        }
    }
}
