package com.songwupei.lian.android.ui

import android.app.Activity
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat

/**
 * 漆奁 —— 与鸿蒙侧 `components/Tokens.ets` 同一套色。
 * 深色是漆器本身，浅色是「素漆」：宣纸米底、白瓷面板，朱漆仍是朱漆。
 */
data class LianColors(
    val ground: Color,
    val surface: Color,
    val surfacePressed: Color,
    val hairline: Color,
    val ink: Color,
    val inkMuted: Color,
    val inkFaint: Color,
    val accent: Color,
    val accentPressed: Color,
    val accentWash: Color,
    val gilt: Color,
    val giltWash: Color,
    val badgeNeutral: Color,
) {
    val isDark: Boolean get() = ground.luminance() < 0.3f
}

private fun Color.luminance(): Float = 0.299f * red + 0.587f * green + 0.114f * blue

val LightLacquer = LianColors(
    ground = Color(0xFFF7F2EA),
    surface = Color(0xFFFFFFFF),
    surfacePressed = Color(0xFFF1EAE0),
    hairline = Color(0xFFE6DCCC),
    ink = Color(0xFF2B1F18),
    inkMuted = Color(0xFF7A6A5C),
    inkFaint = Color(0xFFA99C8E),
    accent = Color(0xFFB8442E),
    accentPressed = Color(0xFFCE5238),
    accentWash = Color(0xFFF7E6E1),
    gilt = Color(0xFF8A6A2F),
    giltWash = Color(0xFFF4EBD8),
    badgeNeutral = Color(0xFFF0EAE0),
)

val DarkLacquer = LianColors(
    ground = Color(0xFF17110E),
    surface = Color(0xFF241A14),
    surfacePressed = Color(0xFF2E2119),
    hairline = Color(0xFF382A20),
    ink = Color(0xFFEDE3D4),
    inkMuted = Color(0xFF8C7A6A),
    inkFaint = Color(0xFF5E5148),
    accent = Color(0xFFB8442E),
    accentPressed = Color(0xFFCE5238),
    accentWash = Color(0xFF3A1D16),
    gilt = Color(0xFFC9A15E),
    giltWash = Color(0xFF332818),
    badgeNeutral = Color(0xFF2B2620),
)

val LocalLianColors = staticCompositionLocalOf { LightLacquer }

/** 主题模式：跟随系统 / 浅色 / 深色。存 SharedPreferences。 */
enum class ThemeMode(val label: String) {
    SYSTEM("跟随系统"), LIGHT("浅色"), DARK("深色");

    companion object {
        fun from(raw: String?): ThemeMode = entries.firstOrNull { it.name == raw } ?: SYSTEM
    }
}

@Composable
fun LianTheme(mode: ThemeMode = ThemeMode.SYSTEM, content: @Composable () -> Unit) {
    val dark = when (mode) {
        ThemeMode.SYSTEM -> isSystemInDarkTheme()
        ThemeMode.LIGHT -> false
        ThemeMode.DARK -> true
    }
    val colors = if (dark) DarkLacquer else LightLacquer
    val scheme = if (dark) {
        darkColorScheme(
            primary = colors.accent,
            onPrimary = Color.White,
            background = colors.ground,
            onBackground = colors.ink,
            surface = colors.surface,
            onSurface = colors.ink,
            surfaceVariant = colors.surfacePressed,
            onSurfaceVariant = colors.inkMuted,
            outline = colors.hairline,
            error = Color(0xFFCF6679),
        )
    } else {
        lightColorScheme(
            primary = colors.accent,
            onPrimary = Color.White,
            background = colors.ground,
            onBackground = colors.ink,
            surface = colors.surface,
            onSurface = colors.ink,
            surfaceVariant = colors.surfacePressed,
            onSurfaceVariant = colors.inkMuted,
            outline = colors.hairline,
            error = Color(0xFFB3261E),
        )
    }

    val view = LocalView.current
    if (!view.isInEditMode) {
        SideEffect {
            val window = (view.context as Activity).window
            WindowCompat.getInsetsController(window, view).apply {
                isAppearanceLightStatusBars = !dark
                isAppearanceLightNavigationBars = !dark
            }
        }
    }

    CompositionLocalProvider(LocalLianColors provides colors) {
        MaterialTheme(colorScheme = scheme, content = content)
    }
}

object LianType {
    const val FONT = "sans-serif"
    const val SERIF = "serif"
}
