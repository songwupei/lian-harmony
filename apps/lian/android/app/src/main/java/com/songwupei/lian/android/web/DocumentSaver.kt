package com.songwupei.lian.android.web

import android.app.Activity
import android.content.Intent
import android.net.Uri
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

data class SaveResult(
    val saved: Boolean,
    val name: String,
    val uri: String,
    val size: Long,
)

/**
 * H5 的 `file.save` / `showSaveFilePicker` 落到系统「另存为」。
 *
 * 桥接方法跑在后台线程，这里阻塞等用户在文件选择器里选完（最长 5 分钟），
 * 选完再把结果送回页面。和鸿蒙 `FileExporter` 的 `saved:false` 语义一致：
 * 用户取消不是错误。
 */
class DocumentSaver(private val activity: Activity) {

    private var pending: CompletableFuture<SaveResult>? = null
    private var pendingBytes: ByteArray? = null
    private var pendingFallback: SaveResult? = null

    @Synchronized
    fun save(name: String, mime: String, bytes: ByteArray): SaveResult {
        if (pending != null) {
            throw IllegalStateException("已经有一个保存框在等用户操作")
        }
        val future = CompletableFuture<SaveResult>()
        pending = future
        pendingBytes = bytes
        pendingFallback = SaveResult(false, name, "", bytes.size.toLong())
        activity.runOnUiThread {
            try {
                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = mime.ifEmpty { "application/octet-stream" }
                    putExtra(Intent.EXTRA_TITLE, name)
                }
                activity.startActivityForResult(intent, REQ_SAVE)
            } catch (e: Exception) {
                finish(SaveResult(false, name, "", bytes.size.toLong()))
            }
        }
        return try {
            future.get(5, TimeUnit.MINUTES)
        } catch (e: Exception) {
            reset()
            throw IllegalStateException("保存超时或被取消：${e.message}")
        }
    }

    fun handleResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQ_SAVE) return
        val fallback = pendingFallback ?: return
        val uri: Uri? = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            finish(fallback)
            return
        }
        val bytes = pendingBytes ?: ByteArray(0)
        Thread {
            try {
                activity.contentResolver.openOutputStream(uri)?.use { out ->
                    out.write(bytes)
                    out.flush()
                } ?: throw IllegalStateException("拿不到写入通道")
                finish(
                    SaveResult(
                        true,
                        fallback.name,
                        uri.toString(),
                        bytes.size.toLong(),
                    )
                )
            } catch (e: Exception) {
                finish(fallback.copy(saved = false))
            }
        }.start()
    }

    private fun finish(result: SaveResult) {
        val f = pending
        reset()
        f?.complete(result)
    }

    private fun reset() {
        pending = null
        pendingBytes = null
        pendingFallback = null
    }

    companion object {
        const val REQ_SAVE = 0x5101
    }
}
