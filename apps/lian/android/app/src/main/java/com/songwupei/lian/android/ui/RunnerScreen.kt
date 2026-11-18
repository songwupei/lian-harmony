package com.songwupei.lian.android.ui

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.webkit.ValueCallback
import android.webkit.WebSettings
import android.webkit.WebView
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.songwupei.lian.android.AppViewModel
import com.songwupei.lian.android.data.LianWeb
import com.songwupei.lian.android.web.CapsuleBridge
import com.songwupei.lian.android.web.DocumentSaver
import com.songwupei.lian.android.web.LianChromeClient
import com.songwupei.lian.android.web.LianWebViewClient

@Composable
fun RunnerScreen(
    vm: AppViewModel,
    appId: String,
    saver: DocumentSaver,
    onBack: () -> Unit,
    onPermissions: () -> Unit,
    onFileChooser: (ValueCallback<Array<Uri>>) -> Unit,
) {
    val app = remember(appId) { vm.host.registry.readManifest(appId) }
    if (app == null) {
        LianPage("打不开", onBack = onBack) {
            Column(Modifier.padding(24.dp)) {
                Text("这个应用已经不在了", color = LocalLianColors.current.accent)
            }
        }
        return
    }

    val colors = LocalLianColors.current
    val context = LocalContext.current
    val activity = context as? Activity
    val bg = colors.ground.toArgb()
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    var loadError by remember { mutableStateOf<String?>(null) }
    var menuOpen by remember { mutableStateOf(false) }
    var reloadToken by remember { mutableStateOf(0) }
    val webViewRef = remember { mutableStateOf<WebView?>(null) }
    val bridgeRef = remember { mutableStateOf<CapsuleBridge?>(null) }
    val networkGranted = remember(appId) { vm.isNetworkGranted(appId) }

    BackHandler {
        val web = webViewRef.value
        if (web != null && web.canGoBack()) web.goBack() else onBack()
    }

    DisposableEffect(appId) {
        onDispose {
            val web = webViewRef.value
            bridgeRef.value?.destroy()
            bridgeRef.value = null
            if (web != null) {
                try {
                    web.removeJavascriptInterface(CapsuleBridge.NAME)
                } catch (_: Exception) {
                }
                try {
                    (web.parent as? ViewGroup)?.removeView(web)
                } catch (_: Exception) {
                }
                web.stopLoading()
                web.destroy()
            }
            webViewRef.value = null
        }
    }

    val autoHideBar by vm.autoHideBar.collectAsState()
    var barVisible by remember { mutableStateOf(true) }
    var revealTick by remember { mutableStateOf(0) }

    LaunchedEffect(autoHideBar, revealTick, reloadToken) {
        if (!autoHideBar) {
            barVisible = true
            return@LaunchedEffect
        }
        barVisible = true
        kotlinx.coroutines.delay(if (revealTick == 0) 2600L else 4200L)
        barVisible = false
    }

    Box(
        Modifier
            .fillMaxSize()
            .background(colors.ground)
            .statusBarsPadding()
    ) {
        Column(Modifier.fillMaxSize()) {
            AnimatedVisibility(
                visible = barVisible,
                enter = fadeIn() + expandVertically(expandFrom = Alignment.Top),
                exit = fadeOut() + shrinkVertically(shrinkTowards = Alignment.Top),
            ) {
                LianTopBar(
                    title = app.name,
                    subtitle = "运行中 · ${app.format.label}",
                    onBack = onBack,
                    actions = {
                        Box {
                            Text(
                                "⋯",
                                fontSize = 24.sp,
                                fontWeight = FontWeight.Bold,
                                color = colors.inkMuted,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(26.dp))
                                    .clickable { menuOpen = true }
                                    .padding(horizontal = 14.dp, vertical = 2.dp),
                            )
                            DropdownMenu(
                                expanded = menuOpen,
                                onDismissRequest = { menuOpen = false },
                            ) {
                                DropdownMenuItem(text = { Text("重新加载") }, onClick = {
                                    menuOpen = false
                                    loadError = null
                                    reloadToken++
                                    webViewRef.value?.reload()
                                })
                                DropdownMenuItem(text = { Text("权限与数据") }, onClick = {
                                    menuOpen = false
                                    onPermissions()
                                })
                            }
                        }
                    },
                )
            }

            Column(
                Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .navigationBarsPadding()
            ) {
                if (!networkGranted) {
                    Row(
                        Modifier
                            .fillMaxWidth()
                            .background(colors.accentWash)
                            .padding(horizontal = 16.dp, vertical = 7.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text("此应用未开启联网权限", fontSize = 11.sp, color = colors.accent)
                        Spacer(Modifier.weight(1f))
                        Text(
                            "管理",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold,
                            color = colors.accent,
                            modifier = Modifier
                                .clip(RoundedCornerShape(26.dp))
                                .clickable(onClick = onPermissions)
                                .padding(horizontal = 8.dp, vertical = 2.dp),
                        )
                    }
                }

                val error = loadError
                if (error != null) {
                    Column(
                        Modifier
                            .weight(1f)
                            .fillMaxWidth()
                            .padding(24.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        Spacer(Modifier.height(40.dp))
                        Text(
                            "页面没打开",
                            fontSize = 18.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = colors.ink,
                        )
                        Spacer(Modifier.height(8.dp))
                        Text(error, fontSize = 13.sp, color = colors.inkMuted, lineHeight = 20.sp)
                        Spacer(Modifier.height(18.dp))
                        PillButton("重新加载", onClick = {
                            loadError = null
                            reloadToken++
                            webViewRef.value?.reload()
                        })
                    }
                } else {
                    AndroidView(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxWidth(),
                        factory = { ctx ->
                            WebView(ctx).apply {
                                layoutParams = ViewGroup.LayoutParams(
                                    ViewGroup.LayoutParams.MATCH_PARENT,
                                    ViewGroup.LayoutParams.MATCH_PARENT,
                                )
                                setBackgroundColor(bg)
                                settings.apply {
                                    javaScriptEnabled = true
                                    domStorageEnabled = true
                                    allowFileAccess = false
                                    allowContentAccess = false
                                    loadsImagesAutomatically = true
                                    mediaPlaybackRequiresUserGesture = false
                                    mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
                                    cacheMode = WebSettings.LOAD_NO_CACHE
                                    useWideViewPort = true
                                    loadWithOverviewMode = true
                                    builtInZoomControls = false
                                    displayZoomControls = false
                                    userAgentString = userAgentString + " LianAndroid/1.1.3"
                                }
                                webViewClient = LianWebViewClient(
                                    context = ctx,
                                    appId = appId,
                                    entry = app.entry,
                                    registry = vm.host.registry,
                                    assets = vm.host.assets,
                                    docs = vm.host.docs,
                                    permissions = vm.host.permissions,
                                    onError = { msg ->
                                        mainHandler.post { loadError = msg }
                                    },
                                )
                                activity?.let { act ->
                                    webChromeClient = LianChromeClient(act) { callback ->
                                        onFileChooser(callback)
                                    }
                                }
                                val bridge = CapsuleBridge(
                                    appId = appId,
                                    appName = app.name,
                                    webView = this,
                                    docs = vm.host.docs,
                                    assets = vm.host.assets,
                                    permissions = vm.host.permissions,
                                    registry = vm.host.registry,
                                    saver = saver,
                                    bentoUpdater = vm.host.bentoUpdater,
                                )
                                addJavascriptInterface(bridge, CapsuleBridge.NAME)
                                bridgeRef.value = bridge
                                webViewRef.value = this
                                loadUrl(LianWeb.appUrl(appId, app.entry))
                            }
                        },
                        update = { /* 重载由 reloadToken 触发 */ },
                    )
                }
            }
        }

        if (!barVisible) {
            Box(
                Modifier
                    .fillMaxWidth()
                    .height(18.dp)
                    .align(Alignment.TopCenter)
                    .clickable {
                        barVisible = true
                        revealTick++
                    },
                contentAlignment = Alignment.Center,
            ) {
                Text("⌄", fontSize = 10.sp, color = colors.inkFaint)
            }
        }
    }
}
