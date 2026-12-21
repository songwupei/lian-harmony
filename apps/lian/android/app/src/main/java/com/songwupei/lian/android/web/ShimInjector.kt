package com.songwupei.lian.android.web

import com.songwupei.lian.android.data.LianWeb
import com.songwupei.lian.android.data.jsonQuote

/**
 * 把桥接垫片注入应用入口 HTML。
 *
 * 注入必须发生在**响应体里**，不能用 `evaluateJavascript` 事后注入：应用的
 * 业务脚本是内联的，页面一解析就会执行，晚一步拿到的就是 undefined。
 *
 * 与鸿蒙 `web/ShimInjector.ets` 同一套顺序：
 *   viewport（缺了才补）→ localStorage 种子 → 资源基址 → 垫片
 */
object ShimInjector {

    private const val SHIM_TAG = "<script src=\"/v1/capsule-shim.js\"></script>"
    private const val VIEWPORT_TAG =
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
    private const val API_VERSION = 1
    private const val API_VERSION_META = "capsule-api-version"
    private const val THEME_COLOR_META = "capsule-theme-color"

    fun inject(html: String, lsJson: String): String {
        val viewport = if (hasViewport(html)) "" else "$VIEWPORT_TAG\n"
        val declared = readApiVersion(html)
        if (declared > API_VERSION) {
            val tip = "<script>document.addEventListener('DOMContentLoaded',function(){" +
                "document.body.innerHTML='<div style=\"padding:2rem;font:14px/1.6 system-ui\">" +
                "这个应用需要奁 v$declared，当前版本只支持 v$API_VERSION，请先更新奁。" +
                "</div>';});</script>"
            return insertAfterHead(html, viewport + tip)
        }
        val seed = "<script>window.__capsuleLSSeed=${escapeForInlineScript(lsJson)};</script>"
        val base = "<script>window.__capsuleAssetBase=${jsonQuote(LianWeb.ASSET_BASE)};</script>"
        var out = insertAfterHead(html, "$viewport$seed\n$base\n$SHIM_TAG")
        val color = readThemeColor(out)
        if (color.isNotEmpty()) {
            out = insertBeforeHeadEnd(out, "<style>:root{--primary-seed:$color;}</style>")
        }
        return out
    }

    private fun escapeForInlineScript(json: String): String =
        json.replace(Regex("</script", RegexOption.IGNORE_CASE), "<\\/script")

    private fun insertAfterHead(html: String, tag: String): String {
        val lower = html.lowercase()
        val headAt = lower.indexOf("<head")
        if (headAt >= 0) {
            val gt = html.indexOf('>', headAt)
            if (gt >= 0) return html.substring(0, gt + 1) + "\n" + tag + html.substring(gt + 1)
        }
        return tag + "\n" + html
    }

    private fun insertBeforeHeadEnd(html: String, tag: String): String {
        val at = findHeadEnd(html)
        if (at < 0) return "$html\n$tag"
        return html.substring(0, at) + tag + "\n" + html.substring(at)
    }

    private fun hasViewport(html: String): Boolean {
        val live = html.replace(Regex("<!--[\\s\\S]*?-->"), "")
        return Regex(
            "<meta[^>]*\\bname\\s*=\\s*[\"']?viewport[\"']?[^>]*>",
            RegexOption.IGNORE_CASE,
        ).containsMatchIn(live)
    }

    private fun readApiVersion(html: String): Int {
        val probe = "name=\"$API_VERSION_META\""
        val at = html.indexOf(probe)
        if (at < 0) return API_VERSION
        val close = html.indexOf('>', at)
        val seg = if (close < 0) html.substring(at) else html.substring(at, close)
        val m = Regex("content\\s*=\\s*[\"']?(\\d+)").find(seg) ?: return API_VERSION
        return m.groupValues[1].toIntOrNull() ?: API_VERSION
    }

    /** 只把 ASCII 大写转小写，保持字符串长度与下标不变。 */
    private fun asciiLower(s: String): String {
        val out = StringBuilder(s.length)
        for (i in 0 until s.length) {
            val c = s[i]
            out.append(if (c in 'A'..'Z') c + 32 else c)
        }
        return out.toString()
    }

    private fun isTagNameChar(c: Char): Boolean =
        c in 'a'..'z' || c in '0'..'9' || c == '-' || c == ':' || c == '_'

    private fun readTagNameEnd(lower: String, from: Int): Int {
        var i = from
        while (i < lower.length && isTagNameChar(lower[i])) i++
        return i
    }

    /** 找开始标签的 `>`，跳过引号里的属性值（属性值里可以合法出现 `>`）。 */
    private fun findTagEnd(html: String, from: Int): Int {
        var quote = '\u0000'
        for (i in from until html.length) {
            val c = html[i]
            if (quote != '\u0000') {
                if (c == quote) quote = '\u0000'
            } else if (c == '"' || c == '\'') {
                quote = c
            } else if (c == '>') {
                return i
            }
        }
        return -1
    }

    /** 内容是 raw text / RCDATA 的元素：里面的 `<` 不是标签，不能当结构解析。 */
    private fun isRawTextTag(name: String): Boolean =
        name == "script" || name == "style" || name == "title" ||
            name == "textarea" || name == "xmp" || name == "iframe" ||
            name == "noembed" || name == "noframes"

    private fun isHtmlSpace(c: Char): Boolean =
        c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\u000C'

    private fun findRawTextEnd(lower: String, name: String, from: Int): Int {
        val needle = "</$name"
        var pos = from
        while (pos < lower.length) {
            val at = lower.indexOf(needle, pos)
            if (at < 0) return -1
            val after = at + needle.length
            if (after >= lower.length) return at
            val c = lower[after]
            if (c == '>' || c == '/' || isHtmlSpace(c)) return at
            pos = after
        }
        return -1
    }

    /**
     * 找文档里真正的闭合 head 标签位置。
     *
     * 不能直接 lastIndexOf("</head>")：应用脚本字符串里完全可能写着这个字面量
     * （例如应用自己拼导出 HTML 的模板），那样注入的 <style> 会落进 <script>，
     * 把整段脚本撕成语法错误，页面只剩空壳。这里按 HTML 词法跳过注释和 raw
     * text 元素，只认文档结构里的第一个闭合 head 标签。
     */
    private fun findHeadEnd(html: String): Int {
        val lower = asciiLower(html)
        var i = 0
        while (i < lower.length) {
            val lt = lower.indexOf('<', i)
            if (lt < 0) return -1
            if (lower.startsWith("<!--", lt)) {
                val endComment = lower.indexOf("-->", lt + 4)
                if (endComment < 0) return -1
                i = endComment + 3
                continue
            }
            if (lt + 1 >= lower.length) return -1
            val next = lower[lt + 1]
            if (next == '!' || next == '?') {
                val gt = lower.indexOf('>', lt + 2)
                if (gt < 0) return -1
                i = gt + 1
                continue
            }
            if (next == '/') {
                val nameEnd = readTagNameEnd(lower, lt + 2)
                val name = lower.substring(lt + 2, nameEnd)
                if (name == "head") return lt
                val gt = findTagEnd(html, nameEnd)
                if (gt < 0) return -1
                i = gt + 1
                continue
            }
            if (next !in 'a'..'z') {
                i = lt + 1
                continue
            }
            val nameEnd = readTagNameEnd(lower, lt + 1)
            val name = lower.substring(lt + 1, nameEnd)
            val gt = findTagEnd(html, nameEnd)
            if (gt < 0) return -1
            if (isRawTextTag(name)) {
                val closeAt = findRawTextEnd(lower, name, gt + 1)
                if (closeAt < 0) return -1
                i = closeAt
                continue
            }
            i = gt + 1
        }
        return -1
    }

    private fun readThemeColor(html: String): String {
        val tag = Regex(
            "<meta[^>]*\\bname\\s*=\\s*[\"']?$THEME_COLOR_META[\"']?[^>]*>",
            RegexOption.IGNORE_CASE,
        ).find(html) ?: return ""
        return Regex("content\\s*=\\s*[\"']?\\s*(#[0-9a-fA-F]{3,8})")
            .find(tag.value)?.groupValues?.getOrNull(1) ?: ""
    }
}
