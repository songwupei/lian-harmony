package com.songwupei.lian.android

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.songwupei.lian.android.sync.CheckStep
import com.songwupei.lian.android.sync.DavConfig
import com.songwupei.lian.android.data.humanSize
import com.songwupei.lian.android.sync.HistoryEntry
import com.songwupei.lian.android.sync.RemoteApp
import com.songwupei.lian.android.sync.RestoreResult
import com.songwupei.lian.android.sync.SyncConfig
import com.songwupei.lian.android.sync.SyncReport
import com.songwupei.lian.android.ui.CardBox
import com.songwupei.lian.android.ui.Hairline
import com.songwupei.lian.android.ui.LianPage
import com.songwupei.lian.android.ui.LocalLianColors
import com.songwupei.lian.android.ui.PillButton
import com.songwupei.lian.android.ui.SectionTitle
import com.songwupei.lian.android.ui.SettingRow
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
fun SyncScreen(vm: AppViewModel, onBack: () -> Unit) {
    val colors = LocalLianColors.current
    val engine = vm.host.sync
    val scope = rememberCoroutineScope()

    val initial = remember { runCatching { engine.loadConfig() } }
    var cfg by remember { mutableStateOf(initial.getOrNull()) }
    var editing by remember { mutableStateOf(initial.getOrNull() == null) }
    var error by remember { mutableStateOf(initial.exceptionOrNull()?.message) }

    var base by remember { mutableStateOf(cfg?.base ?: SyncConfig.DEFAULT_BASE) }
    var user by remember { mutableStateOf(cfg?.user ?: "") }
    var secret by remember { mutableStateOf(cfg?.secret ?: "") }
    var root by remember { mutableStateOf(cfg?.root ?: SyncConfig.DEFAULT_ROOT) }

    var busy by remember { mutableStateOf(false) }
    var report by remember { mutableStateOf<SyncReport?>(null) }
    var steps by remember { mutableStateOf<List<CheckStep>>(emptyList()) }
    var history by remember { mutableStateOf<List<HistoryEntry>>(emptyList()) }
    var remoteApps by remember { mutableStateOf<List<RemoteApp>>(emptyList()) }
    var remoteLoaded by remember { mutableStateOf(false) }
    var info by remember { mutableStateOf<String?>(null) }
    var showClear by remember { mutableStateOf(false) }
    var rollbackTarget by remember { mutableStateOf<HistoryEntry?>(null) }
    var restoreTarget by remember { mutableStateOf<RemoteApp?>(null) }

    fun runSync() {
        scope.launch {
            busy = true
            error = null
            val r = withContext(Dispatchers.IO) {
                runCatching { engine.sync() }.getOrElse {
                    SyncReport(ok = false, reason = it.message ?: "同步失败")
                }
            }
            report = r
            busy = false
            vm.refreshApps()
        }
    }

    fun loadRemoteApps() {
        scope.launch {
            busy = true
            error = null
            val result = withContext(Dispatchers.IO) {
                runCatching { engine.listRemoteApps() }
            }
            result.onSuccess {
                remoteApps = it
                remoteLoaded = true
            }.onFailure {
                error = it.message ?: "读不到网盘上的应用"
            }
            busy = false
        }
    }

    fun loadHistory() {
        scope.launch {
            busy = true
            error = null
            val result = withContext(Dispatchers.IO) {
                runCatching { engine.historyIndex() }
            }
            result.onSuccess {
                history = it
                android.util.Log.i("LianSync", "loadHistory: ${it.size} 条")
            }.onFailure {
                error = it.message ?: "读不到历史版本"
                android.util.Log.e("LianSync", "loadHistory 失败", it)
            }
            busy = false
        }
    }

    LianPage("网盘同步", subtitle = "WebDAV · 默认关闭", onBack = onBack) {
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
        ) {
            if (busy) {
                LinearProgressIndicator(
                    Modifier
                        .fillMaxWidth()
                        .padding(top = 8.dp),
                    color = colors.accent,
                    trackColor = colors.hairline,
                )
            }
            error?.let {
                Text(
                    it,
                    fontSize = 12.sp,
                    lineHeight = 18.sp,
                    color = colors.accent,
                    modifier = Modifier.padding(top = 10.dp),
                )
            }

            if (editing) {
                SectionTitle("连接")
                CardBox {
                    Column {
                        OutlinedTextField(
                            value = base,
                            onValueChange = { base = it },
                            label = { Text("服务器地址") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Spacer(Modifier.height(8.dp))
                        OutlinedTextField(
                            value = user,
                            onValueChange = { user = it },
                            label = { Text("账号 / 邮箱") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Spacer(Modifier.height(8.dp))
                        OutlinedTextField(
                            value = secret,
                            onValueChange = { secret = it },
                            label = { Text("应用密码") },
                            singleLine = true,
                            visualTransformation = PasswordVisualTransformation(),
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Spacer(Modifier.height(8.dp))
                        OutlinedTextField(
                            value = root,
                            onValueChange = { root = it },
                            label = { Text("网盘目录名") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        Spacer(Modifier.height(10.dp))
                        Text(
                            "坚果云要填「应用密码」，不是登录密码。目录名默认「奁」；" +
                                "如果这个目录里已经有别的文件又没有奁的标记，同步会中止，不会弄乱它。",
                            fontSize = 11.sp,
                            lineHeight = 17.sp,
                            color = colors.inkMuted,
                        )
                        if (!engine.secretStoreAvailable()) {
                            Spacer(Modifier.height(8.dp))
                            Text(
                                "这台设备的系统密钥库不可用，密码会以明文保存在应用私有目录。",
                                fontSize = 11.sp,
                                color = colors.accent,
                            )
                        }
                    }
                }

                Row(Modifier.padding(top = 14.dp)) {
                    PillButton(
                        "测试连接",
                        filled = false,
                        onClick = {
                            val c = DavConfig(base, user, secret, root)
                            scope.launch {
                                busy = true
                                error = null
                                steps = withContext(Dispatchers.IO) {
                                    runCatching { engine.testConnection(c) }.getOrElse {
                                        listOf(CheckStep("测试连接", false, it.message ?: "失败"))
                                    }
                                }
                                busy = false
                            }
                        },
                    )
                    Spacer(Modifier.width(10.dp))
                    PillButton("保存并同步", onClick = {
                        if (base.isBlank() || user.isBlank() || secret.isBlank()) {
                            error = "服务器、账号、应用密码都要填"
                        } else {
                            engine.saveConfig(DavConfig(base, user, secret, root))
                            cfg = engine.loadConfig()
                            editing = false
                            runSync()
                        }
                    })
                }
            } else {
                SectionTitle("当前配置")
                CardBox {
                    Column {
                        SettingRow("服务器", cfg?.base ?: "")
                        Hairline()
                        SettingRow("账号", cfg?.user ?: "")
                        Hairline()
                        SettingRow("目录", cfg?.root ?: "")
                        Hairline()
                        SettingRow(
                            "上次同步",
                            engine.lastSyncAt().ifEmpty { "还没成功同步过" },
                        )
                    }
                }
                Row(Modifier.padding(top = 14.dp)) {
                    PillButton("立即同步", onClick = { runSync() })
                    Spacer(Modifier.width(10.dp))
                    PillButton("查看历史", filled = false, onClick = { loadHistory() })
                }
                Row(Modifier.padding(top = 8.dp)) {
                    PillButton("网盘上的应用", filled = false, onClick = { loadRemoteApps() })
                }
                info?.let {
                    Text(
                        it,
                        fontSize = 12.sp,
                        lineHeight = 18.sp,
                        color = colors.gilt,
                        modifier = Modifier.padding(top = 10.dp),
                    )
                }
                Row {
                    TextButton(onClick = {
                        base = cfg?.base ?: SyncConfig.DEFAULT_BASE
                        user = cfg?.user ?: ""
                        secret = cfg?.secret ?: ""
                        root = cfg?.root ?: SyncConfig.DEFAULT_ROOT
                        editing = true
                    }) { Text("修改配置", fontSize = 13.sp, color = colors.inkMuted) }
                    TextButton(onClick = { showClear = true }) {
                        Text("清除本机配置", fontSize = 13.sp, color = colors.accent)
                    }
                }
            }

            report?.let { r ->
                SectionTitle("上次结果")
                CardBox {
                    Column {
                        Text(
                            if (r.ok) "同步完成" else "同步没有全部成功",
                            fontSize = 15.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = if (r.ok) colors.ink else colors.accent,
                        )
                        if (r.reason.isNotEmpty()) {
                            Text(r.reason, fontSize = 11.sp, lineHeight = 17.sp, color = colors.inkMuted)
                        }
                        Spacer(Modifier.height(6.dp))
                        Text(
                            "${r.appsTotal} 个应用 · ${r.appsChanged} 有变化 · ${r.appsSkipped} 跳过\n" +
                                "${r.rowsApplied} 行写回 · ${r.assetsUp} 个附件上传 · " +
                                "${r.assetsDown} 个下载 · ${r.conflicts} 处冲突",
                            fontSize = 11.sp,
                            lineHeight = 18.sp,
                            color = colors.inkMuted,
                        )
                    }
                }
            }

            if (steps.isNotEmpty()) {
                SectionTitle("连接测试")
                CardBox {
                    Column {
                        steps.forEach { s ->
                            Row(Modifier.padding(vertical = 3.dp)) {
                                Text(
                                    if (s.ok) "✓" else "✗",
                                    fontSize = 13.sp,
                                    color = if (s.ok) colors.gilt else colors.accent,
                                    modifier = Modifier.width(20.dp),
                                )
                                Column {
                                    Text(s.label, fontSize = 13.sp, color = colors.ink)
                                    Text(s.detail, fontSize = 11.sp, color = colors.inkMuted)
                                }
                            }
                        }
                    }
                }
            }

            if (remoteLoaded) {
                SectionTitle("网盘上的应用")
                if (remoteApps.isEmpty()) {
                    CardBox {
                        Text(
                            "网盘上还没有应用。先点「立即同步」把本机应用传上去。",
                            fontSize = 12.sp,
                            lineHeight = 18.sp,
                            color = colors.inkMuted,
                        )
                    }
                } else {
                    CardBox {
                        Column {
                            remoteApps.forEach { app ->
                                Row(
                                    Modifier.padding(vertical = 6.dp),
                                    verticalAlignment = androidx.compose.ui.Alignment.CenterVertically,
                                ) {
                                    Column(Modifier.weight(1f)) {
                                        Text(app.name, fontSize = 13.sp, color = colors.ink)
                                        Text(
                                            app.appId + (if (app.version.isEmpty()) "" else " · v${app.version}") +
                                                if (app.dataBytes > 0) " · 数据 ${humanSize(app.dataBytes)}" else "",
                                            fontSize = 10.sp,
                                            color = colors.inkMuted,
                                        )
                                    }
                                    if (app.installed) {
                                        Text("已安装", fontSize = 11.sp, color = colors.inkFaint)
                                    } else {
                                        TextButton(onClick = { restoreTarget = app }) {
                                            Text("恢复", fontSize = 12.sp, color = colors.accent)
                                        }
                                    }
                                }
                                Hairline()
                            }
                        }
                    }
                }
            }

            if (history.isNotEmpty()) {
                SectionTitle("历史版本")
                CardBox {
                    Column {
                        history.take(30).forEach { h ->
                            Row(Modifier.padding(vertical = 6.dp)) {
                                Column(Modifier.weight(1f)) {
                                    Text(
                                        h.appId + if (h.isCode) " · 代码" else " · 数据",
                                        fontSize = 12.sp,
                                        color = colors.ink,
                                    )
                                    Text(
                                        h.name,
                                        fontSize = 10.sp,
                                        color = colors.inkMuted,
                                    )
                                }
                                TextButton(onClick = { rollbackTarget = h }) {
                                    Text("还原", fontSize = 12.sp, color = colors.accent)
                                }
                            }
                            Hairline()
                        }
                    }
                }
            }

            Text(
                "同步内容会明文存在你自己的网盘里。奁没有自己的服务器：" +
                    "地址、账号、密码都只在这台设备上。",
                fontSize = 11.sp,
                lineHeight = 17.sp,
                color = colors.inkMuted,
                modifier = Modifier.padding(top = 16.dp, bottom = 28.dp),
            )
        }
    }

    if (showClear) {
        AlertDialog(
            onDismissRequest = { showClear = false },
            title = { Text("清除本机同步配置？") },
            text = { Text("只删这台设备上的网盘地址、账号和账本。网盘上的数据不会被删。") },
            confirmButton = {
                TextButton(onClick = {
                    engine.clearConfig()
                    cfg = null
                    editing = true
                    report = null
                    history = emptyList()
                    showClear = false
                }) { Text("清除", color = colors.accent) }
            },
            dismissButton = {
                TextButton(onClick = { showClear = false }) { Text("取消") }
            },
        )
    }

    restoreTarget?.let { app ->
        AlertDialog(
            onDismissRequest = { restoreTarget = null },
            title = { Text("从网盘恢复「${app.name}」？") },
            text = {
                Text(
                    "会下载应用本体和它的数据。恢复后它重新出现在首页；" +
                        "如果本机之前移除过它，数据会接着用。"
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    scope.launch {
                        busy = true
                        error = null
                        val r = withContext(Dispatchers.IO) {
                            runCatching { engine.restoreApp(app.appId) }.getOrElse {
                                RestoreResult(false, it.message ?: "恢复失败", null)
                            }
                        }
                        if (r.ok) {
                            info = r.message
                            r.report?.let { report = it }
                            remoteApps = remoteApps.map {
                                if (it.appId == app.appId) it.copy(installed = true) else it
                            }
                            vm.refreshApps()
                        } else {
                            error = r.message
                        }
                        busy = false
                        restoreTarget = null
                    }
                }) { Text("恢复", color = colors.accent) }
            },
            dismissButton = {
                TextButton(onClick = { restoreTarget = null }) { Text("取消") }
            },
        )
    }

    rollbackTarget?.let { h ->
        AlertDialog(
            onDismissRequest = { rollbackTarget = null },
            title = { Text(if (h.isCode) "还原代码版本？" else "还原数据版本？") },
            text = {
                Text(
                    "把「${h.appId}」还原到 ${h.name}。还原是一次新的编辑，" +
                        "下一次同步会把这个内容推到网盘；撤销不了。"
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    scope.launch {
                        busy = true
                        error = null
                        val msg = withContext(Dispatchers.IO) {
                            runCatching {
                                if (h.isCode) engine.rollbackCode(h.appId, h.name)
                                else engine.rollbackData(h.appId, h.name)
                            }.exceptionOrNull()?.message
                        }
                        if (msg != null) error = msg
                        busy = false
                        rollbackTarget = null
                        vm.refreshApps()
                    }
                }) { Text("还原", color = colors.accent) }
            },
            dismissButton = {
                TextButton(onClick = { rollbackTarget = null }) { Text("取消") }
            },
        )
    }
}
