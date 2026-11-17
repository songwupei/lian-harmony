package com.songwupei.lian.android.web

/**
 * 应用页面的内容安全策略。
 *
 * 与鸿蒙 `web/Csp.ets` 同一个思路：单文件应用的业务脚本是内联的，
 * `script-src` 必须放开 inline/eval —— 真正有约束力的是 `connect-src`。
 * 用户没给 `network` 权限时，页面在浏览器层面发不出请求，不是"约定别联网"。
 */
object Csp {

    fun build(granted: Set<String>): String {
        val net = "network" in granted
        // 离线时也要放行 'self'：应用可能 fetch 自己的本地资产。
        // 外部域仍然被 CSP 和 shouldInterceptRequest 两道路径拦住。
        val connect = if (net) "'self' https: http: wss: ws:" else "'self'"
        val img = if (net) "'self' data: blob: https: http:" else "'self' data: blob:"
        val media = if (net) "'self' data: blob: https: http:" else "'self' data: blob:"
        return listOf(
            "default-src 'self' https://lian.local",
            "img-src $img",
            "media-src $media",
            "font-src 'self' data:",
            "style-src 'self' 'unsafe-inline'",
            "script-src 'self' 'unsafe-inline' 'unsafe-eval'",
            "connect-src $connect",
            "worker-src 'self' blob:",
            "object-src 'none'",
            "base-uri 'none'",
            "frame-ancestors 'none'",
            "form-action 'self' https://lian.local",
        ).joinToString("; ")
    }
}
