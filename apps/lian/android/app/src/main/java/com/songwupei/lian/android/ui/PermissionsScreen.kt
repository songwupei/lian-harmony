package com.songwupei.lian.android.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.songwupei.lian.android.AppViewModel
import com.songwupei.lian.android.data.AppManifest
import com.songwupei.lian.android.data.PermissionStore

@Composable
fun PermissionsScreen(
    vm: AppViewModel,
    app: AppManifest,
    onBack: () -> Unit,
) {
    val colors = LocalLianColors.current
    var version by remember { mutableIntStateOf(0) }
    var confirmDeleteData by remember { mutableStateOf(false) }
    var confirmRemove by remember { mutableStateOf(false) }

    val permissions = remember(version) { vm.host.permissions.list(app.appId) }
    val docCount = remember(version) { vm.host.docs.totalRows(app.appId) }
    val collectionCount = remember(version) { vm.host.docs.collections(app.appId).size }
    val assetCount = remember(version) { vm.host.assets.count(app.appId) }

    LianPage("权限与数据", subtitle = "${app.name} · ${app.format.label}", onBack = onBack) {
        Column(
            Modifier
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
        ) {
            SectionTitle("联网")
            CardBox {
                Column {
                    permissions.forEach { row ->
                        val available = PermissionStore.isAvailable(row.permission)
                        SettingRow(
                            label = row.reason,
                            detail = when {
                                !available -> "容器提供不了这项能力"
                                row.permission == "network" -> "默认关闭；关掉时页面在浏览器层面发不出请求"
                                else -> null
                            },
                            trailing = {
                                Switch(
                                    checked = row.granted && available,
                                    enabled = available,
                                    colors = SwitchDefaults.colors(
                                        checkedThumbColor = androidx.compose.ui.graphics.Color.White,
                                        checkedTrackColor = colors.accent,
                                        uncheckedThumbColor = colors.inkMuted,
                                        uncheckedTrackColor = colors.badgeNeutral,
                                        uncheckedBorderColor = colors.hairline,
                                    ),
                                    onCheckedChange = { checked ->
                                        vm.setPermission(app.appId, row.permission, checked)
                                        version++
                                    },
                                )
                            },
                        )
                    }
                }
            }

            SectionTitle("数据")
            CardBox {
                Column {
                    SettingRow(
                        label = "这个应用的数据",
                        detail = "$docCount 条文档 · $collectionCount 个集合 · $assetCount 个附件",
                    )
                    Hairline()
                    SettingRow(
                        label = "数据位置",
                        detail = "应用私有目录；别的应用读不到",
                    )
                }
            }

            SectionTitle("管理")
            CardBox {
                Column {
                    TextButton(onClick = { confirmDeleteData = true }) {
                        Text("清除这个应用的数据", color = colors.accent, fontSize = 14.sp)
                    }
                    TextButton(onClick = { confirmRemove = true }) {
                        Text("移除应用（保留数据）", color = colors.accent, fontSize = 14.sp)
                    }
                }
            }

            Text(
                "移除只会删掉应用本体。数据留着，重新导入同一个应用后可以接着用；" +
                    "要连数据一起清，用上面的「清除数据」。",
                fontSize = 11.sp,
                lineHeight = 17.sp,
                color = colors.inkMuted,
                modifier = Modifier.padding(top = 12.dp, bottom = 28.dp),
            )
        }
    }

    if (confirmDeleteData) {
        AlertDialog(
            onDismissRequest = { confirmDeleteData = false },
            title = { Text("清除「${app.name}」的数据？") },
            text = { Text("文档、设置、附件会一起删掉，无法恢复。应用本体保留。") },
            confirmButton = {
                TextButton(onClick = {
                    vm.deleteAppData(app.appId)
                    confirmDeleteData = false
                    version++
                }) { Text("清除", color = colors.accent) }
            },
            dismissButton = {
                TextButton(onClick = { confirmDeleteData = false }) { Text("取消") }
            },
        )
    }

    if (confirmRemove) {
        AlertDialog(
            onDismissRequest = { confirmRemove = false },
            title = { Text("移除「${app.name}」？") },
            text = { Text("只删应用本体，数据会保留。") },
            confirmButton = {
                TextButton(onClick = {
                    vm.removeApp(app.appId)
                    confirmRemove = false
                    onBack()
                }) { Text("移除", color = colors.accent) }
            },
            dismissButton = {
                TextButton(onClick = { confirmRemove = false }) { Text("取消") }
            },
        )
    }
}
