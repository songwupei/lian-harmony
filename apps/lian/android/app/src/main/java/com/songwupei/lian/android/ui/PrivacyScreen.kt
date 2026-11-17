package com.songwupei.lian.android.ui

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

private const val PRIVACY_URL = "https://songwupei.codeberg.page/lian-harmony/privacy/"

@Composable
fun PrivacyScreen(onBack: () -> Unit) {
    val colors = LocalLianColors.current
    val context = LocalContext.current
    val text = remember {
        try {
            context.assets.open("privacy.md").bufferedReader().use { it.readText() }
        } catch (e: Exception) {
            "隐私政策读取失败：${e.message}"
        }
    }

    LianPage("隐私政策", subtitle = "生效日期 2026-11-10", onBack = onBack) {
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
        ) {
            MarkdownBody(text)
            Spacer(Modifier.height(14.dp))
            PillButton("在浏览器打开完整版", onClick = {
                try {
                    context.startActivity(
                        Intent(Intent.ACTION_VIEW, Uri.parse(PRIVACY_URL))
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    )
                } catch (_: Exception) {
                }
            }, filled = false)
            Spacer(Modifier.height(30.dp))
        }
    }
}

@Composable
fun MarkdownBody(markdown: String) {
    val colors = LocalLianColors.current
    Column(Modifier.fillMaxWidth()) {
        markdown.lines().forEach { raw ->
            val line = raw.trimEnd()
            when {
                line.isBlank() -> Spacer(Modifier.height(8.dp))
                line.startsWith("# ") -> {
                    Text(
                        line.removePrefix("# ").trim(),
                        fontSize = 24.sp,
                        fontWeight = FontWeight.Bold,
                        color = colors.ink,
                        modifier = Modifier.padding(top = 6.dp, bottom = 6.dp),
                    )
                }

                line.startsWith("## ") -> {
                    Text(
                        line.removePrefix("## ").trim(),
                        fontSize = 18.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.ink,
                        modifier = Modifier.padding(top = 14.dp, bottom = 4.dp),
                    )
                }

                line.startsWith("### ") -> {
                    Text(
                        line.removePrefix("### ").trim(),
                        fontSize = 15.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.ink,
                        modifier = Modifier.padding(top = 10.dp, bottom = 2.dp),
                    )
                }

                line == "---" -> Hairline()

                line.startsWith("- ") -> Row(Modifier.padding(vertical = 2.dp)) {
                    Text("•", fontSize = 13.sp, color = colors.accent, modifier = Modifier.width(16.dp))
                    Text(
                        inline(line.removePrefix("- ")),
                        fontSize = 13.sp,
                        lineHeight = 20.sp,
                        color = colors.inkMuted,
                    )
                }

                line.startsWith("|") -> Text(
                    inline(line),
                    fontSize = 11.sp,
                    lineHeight = 17.sp,
                    fontFamily = FontFamily.Monospace,
                    color = colors.inkMuted,
                    modifier = Modifier.padding(vertical = 1.dp),
                )

                else -> Text(
                    inline(line),
                    fontSize = 13.sp,
                    lineHeight = 21.sp,
                    color = colors.inkMuted,
                    modifier = Modifier.padding(vertical = 2.dp),
                )
            }
        }
    }
}

private fun inline(text: String): String {
    var s = text
    s = s.replace(Regex("\\*\\*(.+?)\\*\\*"), "$1")
    s = s.replace(Regex("`(.+?)`"), "$1")
    s = s.replace(Regex("\\[(.+?)]\\((.+?)\\)"), "$1（$2）")
    return s.trim()
}
