package com.songwupei.lian.android

import android.webkit.ValueCallback
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.songwupei.lian.android.ui.HomeScreen
import com.songwupei.lian.android.ui.LianPage
import com.songwupei.lian.android.ui.LianSeal
import com.songwupei.lian.android.ui.PermissionsScreen
import com.songwupei.lian.android.ui.RunnerScreen
import com.songwupei.lian.android.ui.SettingsScreen
import com.songwupei.lian.android.ui.LocalLianColors
import com.songwupei.lian.android.ui.PillButton
import com.songwupei.lian.android.ui.PrivacyScreen

private sealed interface Screen {
    data object Home : Screen
    data class Runner(val appId: String) : Screen
    data object Settings : Screen
    data class Permissions(val appId: String, val fromRunner: Boolean) : Screen
    data object Privacy : Screen
    data class Sync(val fromSettings: Boolean = false) : Screen
}

@Composable
fun LianApp(
    vm: AppViewModel,
    saver: com.songwupei.lian.android.web.DocumentSaver,
    onFileChooser: (ValueCallback<Array<android.net.Uri>>) -> Unit,
    onExit: () -> Unit,
) {
    val agreed by vm.privacyAgreed.collectAsState()
    val needsUpdate by vm.privacyNeedsUpdate.collectAsState()

    if (!agreed) {
        PrivacyGate(onAgree = vm::agreePrivacy, onExit = onExit)
        return
    }
    if (needsUpdate) {
        PrivacyUpdateGate(onAgree = vm::agreePrivacy)
        return
    }

    var screen by remember { mutableStateOf<Screen>(Screen.Home) }

    // 系统返回：在容器内部退栈，别直接把 Activity 结束掉——
    // 那会露出任务栈里上一个 App，看起来像"奁把我带到了别的应用"。
    BackHandler(enabled = screen != Screen.Home) {
        screen = when (val s = screen) {
            is Screen.Permissions -> if (s.fromRunner && vm.host.registry.isInstalled(s.appId)) {
                Screen.Runner(s.appId)
            } else {
                Screen.Home
            }
            is Screen.Sync -> if (s.fromSettings) Screen.Settings else Screen.Home
            Screen.Privacy -> Screen.Settings
            else -> Screen.Home
        }
    }

    when (val current = screen) {
        Screen.Home -> HomeScreen(
            vm = vm,
            onOpen = { app -> screen = Screen.Runner(app.appId) },
            onSettings = { screen = Screen.Settings },
            onSync = { screen = Screen.Sync(fromSettings = false) },
            onPermissions = { app -> screen = Screen.Permissions(app.appId, fromRunner = false) },
        )

        is Screen.Runner -> RunnerScreen(
            vm = vm,
            appId = current.appId,
            saver = saver,
            onBack = { screen = Screen.Home },
            onPermissions = { screen = Screen.Permissions(current.appId, fromRunner = true) },
            onFileChooser = onFileChooser,
        )

        Screen.Settings -> SettingsScreen(
            vm = vm,
            onBack = { screen = Screen.Home },
            onSync = { screen = Screen.Sync(fromSettings = true) },
            onPrivacy = { screen = Screen.Privacy },
        )

        is Screen.Permissions -> PermissionsScreen(
            vm = vm,
            app = vm.host.registry.readManifest(current.appId) ?: run {
                screen = Screen.Home
                return
            },
            onBack = {
                screen = if (current.fromRunner && vm.host.registry.isInstalled(current.appId)) {
                    Screen.Runner(current.appId)
                } else {
                    Screen.Home
                }
            },
        )

        Screen.Privacy -> PrivacyScreen(onBack = { screen = Screen.Settings })
        is Screen.Sync -> SyncScreen(
            vm = vm,
            onBack = { screen = if (current.fromSettings) Screen.Settings else Screen.Home },
        )
    }
}

@Composable
private fun PrivacyGate(onAgree: () -> Unit, onExit: () -> Unit) {
    val colors = LocalLianColors.current
    var showPolicy by remember { mutableStateOf(false) }
    if (showPolicy) {
        PrivacyScreen(onBack = { showPolicy = false })
        return
    }
    Column(
        Modifier
            .fillMaxSize()
            .background(colors.ground)
            .statusBarsPadding()
            .navigationBarsPadding()
            .padding(horizontal = 24.dp),
    ) {
        Spacer(Modifier.height(46.dp))
        LianSeal(40)
        Spacer(Modifier.height(10.dp))
        Text(
            "欢迎使用奁",
            fontFamily = FontFamily.Serif,
            fontSize = 26.sp,
            fontWeight = FontWeight.Bold,
            color = colors.ink,
        )
        Spacer(Modifier.height(6.dp))
        Text(
            "一个装单文件 HTML 应用的盒子。",
            fontSize = 13.sp,
            color = colors.inkMuted,
        )
        Spacer(Modifier.height(24.dp))
        Column(
            Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState()),
        ) {
            Text(
                "在开始之前，请读一下我们的隐私政策：",
                fontSize = 14.sp,
                color = colors.ink,
            )
            Spacer(Modifier.height(10.dp))
            Text(
                "· 奁不收集你的任何信息：没有账号、没有统计、没有崩溃上报。\n" +
                    "· 你导入的应用和数据默认只存在这台设备上。\n" +
                    "· 联网只有两种可能：你自己配置 WebDAV 网盘同步，或在应用权限页里" +
                    "明确给某个应用打开联网。\n" +
                    "· 每个应用默认断网；关掉后页面在浏览器层面发不出请求。\n" +
                    "· 奁不申请存储权限，导入导出走系统文件选择器。",
                fontSize = 13.sp,
                lineHeight = 22.sp,
                color = colors.inkMuted,
            )
            Spacer(Modifier.height(14.dp))
            TextButton(onClick = { showPolicy = true }) {
                Text("查看完整隐私政策", color = colors.accent, fontSize = 14.sp)
            }
        }
        Spacer(Modifier.height(12.dp))
        PillButton("同意并继续", onClick = onAgree, modifier = Modifier.fillMaxWidth())
        TextButton(
            onClick = onExit,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("不同意，退出", color = colors.inkMuted, fontSize = 13.sp)
        }
        Spacer(Modifier.height(14.dp))
    }
}

@Composable
private fun PrivacyUpdateGate(onAgree: () -> Unit) {
    val colors = LocalLianColors.current
    Column(
        Modifier
            .fillMaxSize()
            .background(colors.ground)
            .statusBarsPadding()
            .navigationBarsPadding()
            .padding(24.dp),
    ) {
        Spacer(Modifier.height(40.dp))
        Text(
            "隐私政策有更新",
            fontSize = 24.sp,
            fontWeight = FontWeight.Bold,
            color = colors.ink,
        )
        Spacer(Modifier.height(10.dp))
        Text(
            "1.1.0 增加了可选的 WebDAV 网盘同步。同步默认关闭；不配置就不会发出任何" +
                "网络请求。应用联网权限也改为默认关闭、逐项授权。",
            fontSize = 13.sp,
            lineHeight = 21.sp,
            color = colors.inkMuted,
        )
        Spacer(Modifier.weight(1f))
        PillButton("同意并继续", onClick = onAgree, modifier = Modifier.fillMaxWidth())
        Spacer(Modifier.height(8.dp))
    }
}
