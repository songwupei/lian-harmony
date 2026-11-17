package com.songwupei.lian.android.data

/**
 * 容器的虚拟源。
 *
 * Android WebView 不能像 ArkWeb 那样注册 `lian://` 自定义 scheme，
 * 所以改用 `https://lian.local` + `shouldInterceptRequest`。路径布局与鸿蒙
 * 一一对应，应用里的相对路径、`/v1/design-system.css`、资产 URL 都不用改。
 */
object LianWeb {
    const val HOST = "lian.local"
    const val ORIGIN = "https://$HOST"
    const val ASSET_BASE = "$ORIGIN/asset/"

    fun appUrl(appId: String, entry: String): String = "$ORIGIN/app/$appId/$entry"

    fun assetUrl(assetId: String): String = ASSET_BASE + assetId
}
