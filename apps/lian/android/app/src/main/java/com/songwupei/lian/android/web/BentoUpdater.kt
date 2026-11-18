package com.songwupei.lian.android.web

import android.content.Context
import com.songwupei.lian.android.data.AppRegistry
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.concurrent.TimeUnit

/**
 * Bento 文档内嵌运行时的更新。
 *
 * 和鸿蒙 `services/BentoUpdater.ets` 同一套逻辑：
 *   - 下载最新 `Bento_Slides.bento.html`，失败时用 APK 里的随包快照；
 *   - 只替换 `#bento-rt` / `#bento-rt-css`，`#bento-doc` 原样保留；
 *   - 文档内更新（垫片）把新运行时块直接交进来，不联网。
 *
 * 写回先写 `.tmp` 再原子 rename；目标文件是用户文档，不能出现半截。
 */
class BentoUpdater(
    private val context: Context,
    private val registry: AppRegistry,
) {
    data class Result(val ok: Boolean, val changed: Boolean, val message: String)

    private val client = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .build()

    /** 文档内嵌运行时的大小（`data-len`，没读出来返回 0）。 */
    fun runtimeSize(appId: String): Int {
        val file = appFile(appId) ?: return 0
        return try {
            attrLen(extractBlock(file.readText(), "bento-rt"))
        } catch (_: Exception) {
            0
        }
    }

    /** 从线上（失败则随包）更新运行时。阻塞调用，调用方放 IO 线程。 */
    fun update(appId: String): Result {
        val file = appFile(appId) ?: return fail("找不到文档文件")
        val html = try {
            file.readText()
        } catch (e: Exception) {
            return fail("读文档失败：${e.message ?: "未知错误"}")
        }
        val myDoc = extractBlock(html, "bento-doc")
        val myRt = extractBlock(html, "bento-rt")
        val myCss = extractBlock(html, "bento-rt-css")
        if (myDoc.isEmpty() || myRt.isEmpty()) {
            return fail("这个文件不像 bento 文档，没有做任何改动")
        }

        var usedFallback = false
        val latest = try {
            download()
        } catch (e: Exception) {
            try {
                usedFallback = true
                context.assets.open("bento/Bento_Slides.bento.html")
                    .bufferedReader(Charsets.UTF_8).use { it.readText() }
            } catch (fallbackError: Exception) {
                return fail("下载失败：${e.message ?: "网络错误"}；随包运行时也读不到")
            }
        }

        val newRt = extractBlock(latest, "bento-rt")
        val newCss = extractBlock(latest, "bento-rt-css")
        if (newRt.isEmpty()) return fail("下载到的不是一份 bento 应用，已放弃（没动你的文件）")
        return applyBlocks(file, html, myDoc, myRt, myCss, newRt, newCss, usedFallback)
    }

    /**
     * 文档内更新：垫片已经拿到了新运行时块。
     * 不联网；只校验、替换、写回。
     */
    fun applyRuntime(appId: String, newRt: String, newCss: String): Result {
        val file = appFile(appId) ?: return fail("找不到文档文件")
        val html = try {
            file.readText()
        } catch (e: Exception) {
            return fail("读文档失败：${e.message ?: "未知错误"}")
        }
        val myDoc = extractBlock(html, "bento-doc")
        val myRt = extractBlock(html, "bento-rt")
        val myCss = extractBlock(html, "bento-rt-css")
        if (myDoc.isEmpty() || myRt.isEmpty()) {
            return fail("这个文件不像 bento 文档，没有做任何改动")
        }
        return applyBlocks(file, html, myDoc, myRt, myCss, newRt, newCss, false)
    }

    private fun applyBlocks(
        file: File,
        html: String,
        myDoc: String,
        myRt: String,
        myCss: String,
        newRt: String,
        newCss: String,
        usedFallback: Boolean,
    ): Result {
        if (newRt.isEmpty() || !newRt.contains("id=\"bento-rt\"")) {
            return fail("新运行时块缺失，已放弃")
        }
        if (!isSafeBlock(newRt)) return fail("新运行时格式不对，已放弃")
        if (newCss.isNotEmpty() && !isSafeBlock(newCss)) {
            return fail("新运行时 CSS 格式不对，已放弃")
        }

        val before = attrLen(myRt)
        val after = attrLen(newRt)
        if (before > 0 && before == after && myCss.isNotEmpty() && newCss.isNotEmpty() &&
            attrLen(myCss) == attrLen(newCss)
        ) {
            return Result(
                true,
                false,
                if (usedFallback) "随包运行时已经是最新的" else "运行时已经是最新的",
            )
        }

        var out = html
        val jobs = mutableListOf<Pair<String, String>>()
        if (myCss.isNotEmpty() && newCss.isNotEmpty()) jobs.add(myCss to newCss)
        jobs.add(myRt to newRt)
        for ((oldBlock, newBlock) in jobs) {
            val at = out.indexOf(oldBlock)
            if (at < 0) return fail("替换失败，已放弃（没动你的文件）")
            out = out.substring(0, at) + newBlock + out.substring(at + oldBlock.length)
        }

        // 不要数原始字符串：文档脚本里也可能有 id="bento-rt"。取第一个真实块比对。
        if (extractBlock(out, "bento-doc") != myDoc) {
            return fail("校验没过：文档数据丢了，已放弃")
        }
        if (extractBlock(out, "bento-rt") != newRt) {
            return fail("校验没过：新运行时没写进去，已放弃")
        }
        if (myCss.isNotEmpty() && newCss.isNotEmpty() &&
            extractBlock(out, "bento-rt-css") != newCss
        ) {
            return fail("校验没过：新运行时 CSS 没写进去，已放弃")
        }

        try {
            writeAtomic(file, out)
        } catch (e: Exception) {
            return fail("写回失败：${e.message ?: "未知错误"}")
        }

        val sourceHint = if (usedFallback) "，用的是随包运行时" else ""
        return Result(true, true, "运行时已更新（$before → $after）$sourceHint，文档内容没动")
    }

    private fun download(): String {
        var last: Exception? = null
        val delays = longArrayOf(0, 800, 2500)
        for ((index, delay) in delays.withIndex()) {
            if (delay > 0) Thread.sleep(delay)
            try {
                val request = Request.Builder().url(RELEASE_URL).build()
                client.newCall(request).execute().use { response ->
                    if (!response.isSuccessful) {
                        throw IOException("HTTP ${response.code}")
                    }
                    return response.body?.string() ?: throw IOException("空响应")
                }
            } catch (e: Exception) {
                last = e
                if (index == delays.lastIndex) break
            }
        }
        throw last ?: IOException("下载失败")
    }

    private fun appFile(appId: String): File? {
        val dir = try {
            registry.appDirOf(appId)
        } catch (_: Exception) {
            return null
        }
        val file = File(dir, "index.html")
        return if (file.exists()) file else null
    }

    private fun writeAtomic(file: File, text: String) {
        val tmp = File(file.parentFile, file.name + ".tmp")
        tmp.writeText(text)
        try {
            Files.move(
                tmp.toPath(),
                file.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
                StandardCopyOption.ATOMIC_MOVE,
            )
        } catch (_: Exception) {
            file.writeText(text)
            tmp.delete()
        }
    }

    private fun fail(message: String): Result = Result(false, false, message)

    companion object {
        private const val RELEASE_URL =
            "https://bento.page/releases/slides/Bento_Slides.bento.html"

        fun extractBlock(html: String, id: String): String {
            val open = Regex(
                "<script\\b[^>]*\\bid=\"$id\"[^>]*>",
                RegexOption.IGNORE_CASE,
            ).find(html) ?: return ""
            val start = open.range.first
            val close = html.indexOf("</script>", start)
            if (close < 0) return ""
            return html.substring(start, close + "</script>".length)
        }

        fun attrLen(block: String): Int =
            Regex("data-len=\"(\\d+)\"").find(block)?.groupValues?.getOrNull(1)?.toIntOrNull() ?: 0

        private fun isSafeBlock(block: String): Boolean {
            val bodyStart = block.indexOf('>')
            val bodyEnd = block.lastIndexOf("</script>")
            if (bodyStart < 0 || bodyEnd < 0) return false
            return !block.substring(bodyStart + 1, bodyEnd).contains("</script")
        }
    }
}
