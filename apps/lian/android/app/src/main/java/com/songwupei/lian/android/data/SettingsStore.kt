package com.songwupei.lian.android.data

import android.content.Context

/**
 * 宿主自己的设置：主题、隐私同意状态、隐私政策版本。
 *
 * 和应用数据分开存 —— 这些是"这台设备上的人"的选择，不是某个应用的数据。
 */
class SettingsStore(context: Context) {

    private val prefs = context.applicationContext
        .getSharedPreferences("lian-settings", Context.MODE_PRIVATE)

    var themeMode: String
        get() = prefs.getString(KEY_THEME, "SYSTEM") ?: "SYSTEM"
        set(value) = prefs.edit().putString(KEY_THEME, value).apply()

    var privacyAgreed: Boolean
        get() = prefs.getBoolean(KEY_PRIVACY_AGREED, false)
        set(value) = prefs.edit().putBoolean(KEY_PRIVACY_AGREED, value).apply()

    var privacyVersion: String
        get() = prefs.getString(KEY_PRIVACY_VERSION, "") ?: ""
        set(value) = prefs.edit().putString(KEY_PRIVACY_VERSION, value).apply()

    fun agreePrivacy() {
        prefs.edit()
            .putBoolean(KEY_PRIVACY_AGREED, true)
            .putString(KEY_PRIVACY_VERSION, PRIVACY_VERSION)
            .apply()
    }

    /** 同意过旧版政策、需要再告知一次。 */
    fun needsPrivacyUpdate(): Boolean = privacyAgreed && privacyVersion != PRIVACY_VERSION

    companion object {
        private const val KEY_THEME = "colorMode"
        private const val KEY_PRIVACY_AGREED = "privacy.agreed"
        private const val KEY_PRIVACY_VERSION = "privacy.version"

        /** 与鸿蒙 1.1.0 的政策版本对齐：切换到可选网盘同步是一次实质变化。 */
        const val PRIVACY_VERSION = "2026-11-10-online"
        const val PRIVACY_UPDATED_AT = "2026-11-10"
    }
}
