package com.songwupei.lian.android

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebView
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.viewmodel.compose.viewModel
import com.songwupei.lian.android.ui.LianTheme
import com.songwupei.lian.android.web.DocumentSaver

/**
 * 奁的 Android 入口。
 *
 * 除了 Compose 界面，这里还兜住三件系统级的事：
 *  1. 从文件管理器「用奁打开」/「分享给奁」进来的 Uri
 *  2. `file.save` 弹的系统「另存为」
 *  3. 网页 `<input type=file>` 弹的系统选择器
 */
class MainActivity : ComponentActivity() {

    private lateinit var saver: DocumentSaver
    private var pendingUri by mutableStateOf<Uri?>(null)
    private var fileChooserCallback: ValueCallback<Array<Uri>>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        saver = DocumentSaver(this)
        WebView.setWebContentsDebuggingEnabled(BuildConfig.DEBUG)
        enableEdgeToEdge()
        pendingUri = extractUri(intent)

        setContent {
            val vm: AppViewModel = viewModel()
            val mode by vm.themeMode.collectAsState()

            LaunchedEffect(pendingUri) {
                pendingUri?.let { uri ->
                    pendingUri = null
                    vm.importUris(listOf(uri))
                }
            }

            LianTheme(mode = mode) {
                LianApp(
                    vm = vm,
                    saver = saver,
                    onFileChooser = ::openFileChooser,
                    onExit = { finish() },
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        pendingUri = extractUri(intent)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == DocumentSaver.REQ_SAVE) {
            saver.handleResult(requestCode, resultCode, data)
            return
        }
        if (requestCode == REQ_FILE) {
            val callback = fileChooserCallback
            fileChooserCallback = null
            callback?.onReceiveValue(
                WebChromeClient.FileChooserParams.parseResult(resultCode, data)
            )
        }
    }

    private fun openFileChooser(callback: ValueCallback<Array<Uri>>) {
        fileChooserCallback = callback
        val intent = Intent(Intent.ACTION_GET_CONTENT).apply {
            type = "*/*"
            addCategory(Intent.CATEGORY_OPENABLE)
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        startActivityForResult(
            Intent.createChooser(intent, "选择要放进奁的文件"),
            REQ_FILE,
        )
    }

    @Suppress("DEPRECATION")
    private fun extractUri(intent: Intent?): Uri? {
        if (intent == null) return null
        return when (intent.action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> intent.getParcelableExtra(Intent.EXTRA_STREAM)
            else -> null
        }
    }

    companion object {
        private const val REQ_FILE = 0x5102
    }
}
