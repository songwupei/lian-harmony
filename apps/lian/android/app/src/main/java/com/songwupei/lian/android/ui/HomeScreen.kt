package com.songwupei.lian.android.ui

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.songwupei.lian.android.AppViewModel
import com.songwupei.lian.android.data.AppFormat
import com.songwupei.lian.android.data.AppManifest

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun HomeScreen(
    vm: AppViewModel,
    onOpen: (AppManifest) -> Unit,
    onSettings: () -> Unit,
    onSync: () -> Unit,
    onPermissions: (AppManifest) -> Unit,
) {
    val colors = LocalLianColors.current
    val apps by vm.apps.collectAsState()
    val notice by vm.notice.collectAsState()
    val busy by vm.busy.collectAsState()
    val snackbar = remember { SnackbarHostState() }
    var menuApp by remember { mutableStateOf<AppManifest?>(null) }
    var confirmRemove by remember { mutableStateOf<AppManifest?>(null) }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    val launcher = rememberLauncherForActivityResult(
        ActivityResultContracts.OpenMultipleDocuments()
    ) { uris ->
        if (uris.isNotEmpty()) vm.importUris(uris)
    }

    LaunchedEffect(Unit) {
        vm.importPending()
        vm.maybeAutoSync()
    }

    LaunchedEffect(notice) {
        notice?.let {
            snackbar.showSnackbar(it.text)
            vm.dismissNotice()
        }
    }

    Scaffold(
        containerColor = colors.ground,
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        snackbarHost = { SnackbarHost(snackbar) },
    ) { padding ->
        Column(
            Modifier
                .fillMaxSize()
                .padding(padding)
                .statusBarsPadding()
                .navigationBarsPadding()
        ) {
            Header(vm, onSettings, onSync)
            Row(
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 20.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                PillButton("＋ 导入应用", onClick = { launcher.launch(arrayOf("*/*")) })
                Spacer(Modifier.weight(1f))
                Text(
                    "${apps.size} 个应用",
                    fontSize = 12.sp,
                    color = colors.inkMuted,
                )
            }
            if (busy) {
                LinearProgressIndicator(
                    Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 20.dp, vertical = 4.dp),
                    color = colors.accent,
                    trackColor = colors.hairline,
                )
            }
            if (apps.isEmpty()) {
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    EmptyState(onImport = { launcher.launch(arrayOf("*/*")) })
                }
            } else {
                BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
                    val wide = maxWidth >= 600.dp && maxHeight >= 600.dp
                    if (wide) {
                        LazyVerticalGrid(
                            columns = GridCells.Adaptive(320.dp),
                            modifier = Modifier.fillMaxSize(),
                            contentPadding = PaddingValues(horizontal = 20.dp, vertical = 8.dp),
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            items(apps, key = { it.appId }) { app ->
                                AppCard(
                                    app = app,
                                    onClick = { onOpen(app) },
                                    onLongClick = { menuApp = app },
                                )
                            }
                        }
                    } else {
                        LazyColumn(
                            modifier = Modifier.fillMaxSize(),
                            contentPadding = PaddingValues(horizontal = 20.dp, vertical = 8.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            items(apps, key = { it.appId }) { app ->
                                AppCard(
                                    app = app,
                                    onClick = { onOpen(app) },
                                    onLongClick = { menuApp = app },
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    menuApp?.let { app ->
        ModalBottomSheet(
            onDismissRequest = { menuApp = null },
            sheetState = sheetState,
            containerColor = colors.surface,
            contentColor = colors.ink,
        ) {
            Column(
                Modifier
                    .navigationBarsPadding()
                    .padding(horizontal = 20.dp, vertical = 4.dp)
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    FormatBadge(app.format)
                    Spacer(Modifier.width(8.dp))
                    Text(app.name, fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                }
                Spacer(Modifier.height(4.dp))
                Text(
                    app.description.ifEmpty { "导入的应用" },
                    fontSize = 12.sp,
                    color = colors.inkMuted,
                )
                Spacer(Modifier.height(10.dp))
                Hairline()
                ActionRow("打开应用") {
                    menuApp = null
                    onOpen(app)
                }
                ActionRow("权限与数据") {
                    menuApp = null
                    onPermissions(app)
                }
                if (app.format == AppFormat.BENTO) {
                    ActionRow("更新运行时") {
                        menuApp = null
                        vm.updateBentoRuntime(app)
                    }
                }
                /*
                 * 胶囊的「检查更新」。只在应用自己声明过 updateUrl 时出现 ——
                 * 没有更新源的应用，这个按钮点了必然失败，就不该给用户看。
                 */
                if (app.format == AppFormat.CAPSULE && app.updateUrl.isNotEmpty()) {
                    ActionRow("检查更新") {
                        menuApp = null
                        vm.updateCapsule(app)
                    }
                }
                ActionRow("移除应用（数据保留）", danger = true) {
                    menuApp = null
                    confirmRemove = app
                }
                Spacer(Modifier.height(8.dp))
            }
        }
    }

    confirmRemove?.let { app ->
        AlertDialog(
            onDismissRequest = { confirmRemove = null },
            title = { Text("移除「${app.name}」？") },
            text = {
                Text("只删应用本体，数据会保留。重新导入同一个应用后可以接着用。")
            },
            confirmButton = {
                TextButton(onClick = {
                    vm.removeApp(app.appId)
                    confirmRemove = null
                }) { Text("移除", color = colors.accent) }
            },
            dismissButton = {
                TextButton(onClick = { confirmRemove = null }) { Text("取消") }
            },
        )
    }
}

@Composable
private fun Header(vm: AppViewModel, onSettings: () -> Unit, onSync: () -> Unit) {
    val colors = LocalLianColors.current
    Row(
        Modifier
            .fillMaxWidth()
            .padding(start = 20.dp, end = 12.dp, top = 14.dp, bottom = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        LianSeal(38)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(
                "单文件 HTML 应用容器",
                fontSize = 12.sp,
                color = colors.inkMuted,
                letterSpacing = 0.2.sp,
            )
            Text(
                "装进去的东西才重要",
                fontSize = 10.sp,
                color = colors.inkFaint,
            )
        }
        Text(
            "网盘",
            fontSize = 13.sp,
            color = colors.inkMuted,
            modifier = Modifier
                .clip(RoundedCornerShape(26.dp))
                .clickable(onClick = onSync)
                .padding(horizontal = 10.dp, vertical = 8.dp),
        )
        Text(
            "设置",
            fontSize = 13.sp,
            color = colors.inkMuted,
            modifier = Modifier
                .clip(RoundedCornerShape(26.dp))
                .clickable(onClick = onSettings)
                .padding(horizontal = 10.dp, vertical = 8.dp),
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun AppCard(app: AppManifest, onClick: () -> Unit, onLongClick: () -> Unit) {
    val colors = LocalLianColors.current
    val shape = RoundedCornerShape(8.dp)
    Box(
        Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.surface)
            .border(1.dp, colors.hairline, shape)
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
            .padding(16.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    FormatBadge(app.format)
                    Spacer(Modifier.width(8.dp))
                    Text(
                        app.name,
                        fontSize = 17.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                val note = if (app.description.isNotEmpty()) app.description else AppFormat.note(app.format)
                if (note.isNotEmpty()) {
                    Spacer(Modifier.height(3.dp))
                    Text(
                        note,
                        fontSize = 12.sp,
                        color = colors.inkMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (app.importedAt.isNotEmpty()) {
                    Spacer(Modifier.height(5.dp))
                    Text(
                        "导入于 " + app.importedAt.take(10),
                        fontSize = 10.sp,
                        color = colors.inkFaint,
                    )
                }
            }
            Spacer(Modifier.width(12.dp))
            Text(
                "打开",
                fontSize = 13.sp,
                fontWeight = FontWeight.Bold,
                color = colors.accent,
            )
        }
    }
}

@Composable
private fun EmptyState(onImport: () -> Unit) {
    val colors = LocalLianColors.current
    Box(
        Modifier
            .fillMaxSize()
            .padding(20.dp),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(8.dp))
                .border(1.dp, colors.hairline, RoundedCornerShape(8.dp))
                .padding(horizontal = 22.dp, vertical = 34.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Text(
                "盒子里还是空的",
                fontSize = 19.sp,
                fontWeight = FontWeight.SemiBold,
                color = colors.ink,
            )
            Spacer(Modifier.height(8.dp))
            Text(
                "导入一个 .html、.bento.html 或 .capsule 文件，\n它就会成为这里的一个应用。",
                fontSize = 13.sp,
                color = colors.inkMuted,
                textAlign = TextAlign.Center,
                lineHeight = 20.sp,
            )
            Spacer(Modifier.height(18.dp))
            PillButton("导入第一个应用", onImport)
        }
    }
}
