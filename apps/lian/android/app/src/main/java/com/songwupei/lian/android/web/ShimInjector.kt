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
        val at = html.lowercase().lastIndexOf("</head>")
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

    private fun readThemeColor(html: String): String {
        val tag = Regex(
            "<meta[^>]*\\bname\\s*=\\s*[\"']?$THEME_COLOR_META[\"']?[^>]*>",
            RegexOption.IGNORE_CASE,
        ).find(html) ?: return ""
        return Regex("content\\s*=\\s*[\"']?\\s*(#[0-9a-fA-F]{3,8})")
            .find(tag.value)?.groupValues?.getOrNull(1) ?: ""
    }
}
