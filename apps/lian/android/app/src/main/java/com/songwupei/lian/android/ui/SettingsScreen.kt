package com.songwupei.lian.android.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.songwupei.lian.android.AppViewModel
import com.songwupei.lian.android.BuildConfig
import androidx.compose.foundation.layout.Row

@Composable
fun SettingsScreen(
    vm: AppViewModel,
    onBack: () -> Unit,
    onSync: () -> Unit,
    onPrivacy: () -> Unit,
) {
    val colors = LocalLianColors.current
    val mode by vm.themeMode.collectAsState()
    val autoHideBar by vm.autoHideBar.collectAsState()

    LianPage("设置", onBack = onBack) {
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
        ) {
            SectionTitle("外观")
            CardBox {
                Column {
                    ThemeMode.entries.forEach { option ->
                        Row(
                            Modifier
                                .fillMaxWidth()
                                .selectable(selected = mode == option, onClick = { vm.setTheme(option) })
                                .padding(vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            RadioButton(
                                selected = mode == option,
                                onClick = { vm.setTheme(option) },
                            )
                            Text(
                                option.label,
                                fontSize = 15.sp,
                                color = colors.ink,
                                modifier = Modifier.padding(start = 4.dp),
                            )
                        }
                    }
                    Hairline()
                    Row(
                        Modifier
                            .fillMaxWidth()
                            .padding(vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Column(Modifier.weight(1f)) {
                            Text("打开应用时自动隐藏顶栏", fontSize = 15.sp, color = colors.ink)
                            Text(
                                "点顶部中间的小箭头召回，4 秒后再次收起",
                                fontSize = 12.sp,
                                color = colors.inkMuted,
                            )
                        }
                        Switch(
                            checked = autoHideBar,
                            onCheckedChange = { vm.setAutoHideBar(it) },
                        )
                    }
                }
            }

            SectionTitle("同步")
            CardBox {
                SettingRow(
                    label = "网盘同步",
                    detail = "你自己的 WebDAV；默认关闭，不配置就不联网",
                    onClick = onSync,
                    trailing = { Text("›", fontSize = 22.sp, color = colors.inkMuted) },
                )
            }

            SectionTitle("隐私")
            CardBox {
                Column {
                    SettingRow(
                        label = "隐私政策",
                        detail = "奁不收集任何信息；联网只在你主动开启时发生",
                        onClick = onPrivacy,
                        trailing = { Text("›", fontSize = 22.sp, color = colors.inkMuted) },
                    )
                    Hairline()
                    SettingRow(
                        label = "应用联网权限",
                        detail = "每个应用默认断网，在应用长按菜单里逐项打开",
                    )
                }
            }

            SectionTitle("关于")
            CardBox {
                Column {
                    SettingRow(label = "奁", detail = "单文件 HTML 应用容器 · Android 版")
                    Hairline()
                    SettingRow(label = "版本", detail = "${BuildConfig.VERSION_NAME}（${BuildConfig.VERSION_CODE}）")
                    Hairline()
                    SettingRow(label = "应用 ID", detail = BuildConfig.APPLICATION_ID)
                    Hairline()
                    SettingRow(
                        label = "隐私边界",
                        detail = "没有账号、没有统计、没有崩溃上报；数据默认只在本机",
                    )
                }
            }

            Spacer(Modifier.height(18.dp))
            Text(
                "奁 · lián",
                fontSize = 12.sp,
                color = colors.inkFaint,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(bottom = 26.dp),
            )
        }
    }
}
