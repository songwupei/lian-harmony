package com.songwupei.lian.android

import android.app.Application
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.songwupei.lian.android.data.AppManifest
import com.songwupei.lian.android.data.ImportOutcome
import com.songwupei.lian.android.ui.ThemeMode
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

data class Notice(val text: String, val ok: Boolean = true)

class AppViewModel(application: Application) : AndroidViewModel(application) {

    val host = LianHost.get(application)

    private val _apps = MutableStateFlow(host.registry.scan())
    val apps: StateFlow<List<AppManifest>> = _apps.asStateFlow()

    private val _notice = MutableStateFlow<Notice?>(null)
    val notice: StateFlow<Notice?> = _notice.asStateFlow()

    private val _themeMode = MutableStateFlow(ThemeMode.from(host.settings.themeMode))
    val themeMode: StateFlow<ThemeMode> = _themeMode.asStateFlow()

    private val _autoHideBar = MutableStateFlow(host.settings.autoHideBar)
    val autoHideBar: StateFlow<Boolean> = _autoHideBar.asStateFlow()

    private val _privacyAgreed = MutableStateFlow(host.settings.privacyAgreed)
    val privacyAgreed: StateFlow<Boolean> = _privacyAgreed.asStateFlow()

    private val _privacyNeedsUpdate = MutableStateFlow(host.settings.needsPrivacyUpdate())
    val privacyNeedsUpdate: StateFlow<Boolean> = _privacyNeedsUpdate.asStateFlow()

    private val _busy = MutableStateFlow(false)
    val busy: StateFlow<Boolean> = _busy.asStateFlow()

    fun refreshApps() {
        _apps.value = host.registry.scan()
    }

    fun setTheme(mode: ThemeMode) {
        host.settings.themeMode = mode.name
        _themeMode.value = mode
    }

    fun setAutoHideBar(value: Boolean) {
        host.settings.autoHideBar = value
        _autoHideBar.value = value
    }

    fun agreePrivacy() {
        host.settings.agreePrivacy()
        _privacyAgreed.value = true
        _privacyNeedsUpdate.value = false
    }

    fun dismissNotice() {
        _notice.value = null
    }

    fun notify(text: String, ok: Boolean = true) {
        _notice.value = Notice(text, ok)
    }

    fun importUris(uris: List<Uri>) {
        if (uris.isEmpty()) return
        viewModelScope.launch {
            _busy.value = true
            val results = withContext(Dispatchers.IO) {
                uris.map { host.importer.importUri(it) }
            }
            finishImport(results)
        }
    }

    fun maybeAutoSync() {
        viewModelScope.launch {
            withContext(Dispatchers.IO) { host.sync.maybeAutoSync() }
            refreshApps()
        }
    }

    fun importPending() {
        viewModelScope.launch {
            val results = withContext(Dispatchers.IO) { host.importer.importPending() }
            if (results.isNotEmpty()) finishImport(results)
        }
    }

    fun importFile(file: File, displayName: String) {
        viewModelScope.launch {
            _busy.value = true
            val result = withContext(Dispatchers.IO) { host.importer.importFile(file, displayName) }
            finishImport(listOf(result))
        }
    }

    private suspend fun finishImport(results: List<ImportOutcome>) {
        withContext(Dispatchers.Main) {
            _busy.value = false
            refreshApps()
            if (results.isEmpty()) {
                _notice.value = Notice("没有选中文件", false)
            } else if (results.size == 1) {
                _notice.value = Notice(results[0].message, results[0].ok)
            } else {
                val ok = results.count { it.ok }
                _notice.value = Notice(
                    "导入完成：$ok/${results.size} 个成功" +
                        results.firstOrNull { !it.ok }?.let { "；${it.message}" }.orEmpty(),
                    ok > 0,
                )
            }
            results.filter { it.ok }.forEach { r ->
                // 导入成功后把焦点留在首页，不需要额外动作
            }
        }
    }

    /** Bento 文档：下载/随包运行时，只换运行时块、不动文档内容。 */
    fun updateBentoRuntime(app: AppManifest) {
        viewModelScope.launch {
            _busy.value = true
            val result = withContext(Dispatchers.IO) {
                host.bentoUpdater.update(app.appId)
            }
            _busy.value = false
            _notice.value = Notice("「${app.name}」${result.message}", result.ok)
            refreshApps()
        }
    }

    /** 检查并安装胶囊应用的更新（STD-002）。逻辑在 CapsuleUpdater 里。 */
    fun updateCapsule(app: AppManifest) {
        viewModelScope.launch {
            _busy.value = true
            val result = withContext(Dispatchers.IO) {
                host.capsuleUpdater.update(app.appId)
            }
            _busy.value = false
            _notice.value = Notice("「${app.name}」${result.message}", result.ok)
            refreshApps()
        }
    }

    fun removeApp(appId: String) {
        val removed = host.registry.remove(appId)
        refreshApps()
        _notice.value = if (removed) {
            Notice("已移除应用（数据保留，重新导入还能接着用）")
        } else {
            Notice("应用不存在", false)
        }
    }

    fun deleteAppData(appId: String) {
        viewModelScope.launch {
            withContext(Dispatchers.IO) {
                host.docs.deleteAppData(appId)
                host.assets.deleteAllBytes(appId)
                host.permissions.deleteForApp(appId)
                host.syncState.clearForApp(appId)
            }
            _notice.value = Notice("已清除这个应用的数据")
        }
    }

    fun setPermission(appId: String, permission: String, granted: Boolean) {
        host.permissions.decide(appId, permission, granted)
    }

    fun isNetworkGranted(appId: String): Boolean = host.permissions.isGranted(appId, "network")
}
