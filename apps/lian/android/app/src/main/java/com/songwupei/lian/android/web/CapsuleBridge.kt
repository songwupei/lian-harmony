package com.songwupei.lian.android.web

import android.util.Base64
import android.util.Log
import android.webkit.JavascriptInterface
import android.webkit.WebView
import com.songwupei.lian.android.data.AppFormat
import com.songwupei.lian.android.data.AppRegistry
import com.songwupei.lian.android.data.AssetStore
import com.songwupei.lian.android.data.DocStore
import com.songwupei.lian.android.data.LianJson
import com.songwupei.lian.android.data.PermissionStore
import com.songwupei.lian.android.data.jsonQuote
import com.songwupei.lian.android.data.optBool
import com.songwupei.lian.android.data.optObject
import com.songwupei.lian.android.data.optString
import com.songwupei.lian.android.data.parseObject
import com.songwupei.lian.android.data.reqString
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.concurrent.Executors

/**
 * 注入到 H5 的 `window.capsuleBridge`。
 *
 * 协议照搬鸿蒙：**同步方法 + 回调**。JS 调 `bridge.collectionFind(payload, id)`，
 * 方法立刻返回；结果算完后由宿主执行
 * `window.__capsuleDeliver(id, json)` 送回。单线程 executor 保证同一应用的
 * 调用按顺序落地，也避免 SQLite 并发写。
 */
class CapsuleBridge(
    private val appId: String,
    private val appName: String,
    private val webView: WebView,
    private val docs: DocStore,
    private val assets: AssetStore,
    private val permissions: PermissionStore,
    private val registry: AppRegistry,
    private val saver: DocumentSaver,
    private val bentoUpdater: BentoUpdater,
) {
    private val executor = Executors.newSingleThreadExecutor()
    @Volatile
    private var destroyed = false

    private fun dispatch(callbackId: String, task: () -> String) {
        executor.execute {
            if (destroyed) return@execute
            val out = try {
                task()
            } catch (e: Exception) {
                fail("bridge_error", e.message ?: e.toString())
            }
            deliver(callbackId, out)
        }
    }

    private fun deliver(callbackId: String, json: String) {
        webView.post {
            if (destroyed) return@post
            try {
                webView.evaluateJavascript(
                    "window.__capsuleDeliver(${jsonQuote(callbackId)},${jsonQuote(json)})",
                    null,
                )
            } catch (e: Exception) {
                Log.w(TAG, "回传结果失败", e)
            }
        }
    }

    private fun ok(dataJson: String): String = "{\"ok\":true,\"data\":$dataJson}"

    private fun fail(code: String, message: String): String =
        "{\"ok\":false,\"error\":${jsonQuote(code)},\"message\":${jsonQuote(message)}}"

    /* ---------------- collection ---------------- */

    @JavascriptInterface
    fun collectionInsert(payload: String, callbackId: String) = dispatch(callbackId) {
        val id = docs.insert(appId, parseObject(payload))
        ok(jsonQuote(id))
    }

    @JavascriptInterface
    fun collectionFind(payload: String, callbackId: String) = dispatch(callbackId) {
        ok(docs.find(appId, parseObject(payload)))
    }

    @JavascriptInterface
    fun collectionFindOne(payload: String, callbackId: String) = dispatch(callbackId) {
        ok(docs.findOne(appId, parseObject(payload)))
    }

    @JavascriptInterface
    fun collectionUpdate(payload: String, callbackId: String) = dispatch(callbackId) {
        ok(docs.update(appId, parseObject(payload)).toString())
    }

    @JavascriptInterface
    fun collectionDelete(payload: String, callbackId: String) = dispatch(callbackId) {
        ok(docs.remove(appId, parseObject(payload)).toString())
    }

    @JavascriptInterface
    fun collectionCount(payload: String, callbackId: String) = dispatch(callbackId) {
        ok(docs.count(appId, parseObject(payload)).toString())
    }

    /* ---------------- assets ---------------- */

    @JavascriptInterface
    fun assetAdd(payload: String, callbackId: String) = dispatch(callbackId) {
        ok(assets.add(appId, parseObject(payload)).toString())
    }

    @JavascriptInterface
    fun assetList(payload: String, callbackId: String) = dispatch(callbackId) {
        val p = parseObject(payload)
        ok(assets.list(appId, optString(p, "belongsTo")))
    }

    @JavascriptInterface
    fun assetGetMeta(payload: String, callbackId: String) = dispatch(callbackId) {
        val id = reqString(parseObject(payload), "id")
        ok(assets.meta(appId, id))
    }

    @JavascriptInterface
    fun assetReadBytes(payload: String, callbackId: String) = dispatch(callbackId) {
        val id = reqString(parseObject(payload), "id")
        val b64 = assets.readBase64(appId, id)
        if (b64 == null) ok("null") else ok("{\"dataBase64\":${jsonQuote(b64)}}")
    }

    @JavascriptInterface
    fun assetDelete(payload: String, callbackId: String) = dispatch(callbackId) {
        val id = reqString(parseObject(payload), "id")
        assets.remove(appId, id)
        ok("true")
    }

    @JavascriptInterface
    fun assetDeleteAll(payload: String, callbackId: String) = dispatch(callbackId) {
        val belongsTo = reqString(parseObject(payload), "belongsTo")
        ok(assets.deleteAll(appId, belongsTo).toString())
    }

    /* ---------------- meta ---------------- */

    @JavascriptInterface
    fun metaGetAll(payload: String, callbackId: String) = dispatch(callbackId) {
        ok(docs.metaGetAll(appId).toString())
    }

    @JavascriptInterface
    fun metaSet(payload: String, callbackId: String) = dispatch(callbackId) {
        val p = parseObject(payload)
        docs.metaSet(appId, reqString(p, "key"), p["value"])
        ok("true")
    }

    @JavascriptInterface
    fun metaRemove(payload: String, callbackId: String) = dispatch(callbackId) {
        docs.metaRemove(appId, reqString(parseObject(payload), "key"))
        ok("true")
    }

    @JavascriptInterface
    fun metaInjectUi(payload: String, callbackId: String) = dispatch(callbackId) {
        val p = parseObject(payload)
        val html = reqString(p, "html")
        if (html.isEmpty()) throw IllegalArgumentException("界面内容是空的")
        registry.writeAppFile(appId, "index.html", html)
        val ids = (p["permissions"] as? JsonArray)?.mapNotNull {
            (it as? JsonPrimitive)?.takeIf { prim -> prim.isString }?.content
        } ?: emptyList()
        val added = permissions.declare(appId, ids, "")
        val unavailable = ids.filter { !PermissionStore.isAvailable(it) }
        ok(
            JsonObject(
                linkedMapOf(
                    "newPermissions" to JsonArray(added.map { JsonPrimitive(it) }),
                    "unavailable" to JsonArray(unavailable.map { JsonPrimitive(it) }),
                )
            ).toString()
        )
    }

    /* ---------------- localStorage 镜像 ---------------- */

    @JavascriptInterface
    fun lsSet(payload: String, callbackId: String) = dispatch(callbackId) {
        val p = parseObject(payload)
        docs.lsSet(appId, reqString(p, "key"), optString(p, "value") ?: "")
        ok("true")
    }

    @JavascriptInterface
    fun lsRemove(payload: String, callbackId: String) = dispatch(callbackId) {
        docs.lsRemove(appId, reqString(parseObject(payload), "key"))
        ok("true")
    }

    @JavascriptInterface
    fun lsClear(payload: String, callbackId: String) = dispatch(callbackId) {
        docs.lsClear(appId)
        ok("true")
    }

    /* ---------------- 文件导出 ---------------- */

    @JavascriptInterface
    fun fileSave(payload: String, callbackId: String) = dispatch(callbackId) {
        val p = parseObject(payload)
        val rawName = optString(p, "name")?.ifEmpty { null } ?: "export.bin"
        val mime = optString(p, "mime") ?: "application/octet-stream"
        val data = reqString(p, "data")
        if (data.isEmpty()) throw IllegalArgumentException("fileSave 没有内容可存")
        val approx = data.length.toLong() * 3 / 4
        if (approx > 64L * 1024 * 1024) throw IllegalArgumentException("文件太大，单次导出上限 64MB")
        val bytes = Base64.decode(data, Base64.NO_WRAP)
        val result = saver.save(betterName(rawName), mime, bytes)
        ok(
            "{" +
                "\"saved\":${result.saved}," +
                "\"name\":${jsonQuote(result.name)}," +
                "\"uri\":${jsonQuote(result.uri)}," +
                "\"size\":${result.size}" +
                "}"
        )
    }

    /* ---------------- 信息与诊断 ---------------- */

    @JavascriptInterface
    fun infoSync(): String {
        val format = registry.readManifest(appId)?.format ?: AppFormat.BUILTIN
        val runtimeSize = if (format == AppFormat.BENTO) {
            bentoUpdater.runtimeSize(appId)
        } else {
            0
        }
        return ok(
            "{" +
                "\"appId\":${jsonQuote(appId)}," +
                "\"apiVersion\":1," +
                "\"platform\":\"android\"," +
                "\"format\":${jsonQuote(format.raw)}," +
                "\"bentoRuntimeSize\":$runtimeSize" +
                "}"
        )
    }

    /**
     * Bento 文档内更新：垫片把新运行时块交进来，原地写回当前文档。
     * 只对 BENTO 应用生效；普通保存仍走 fileSave / DocumentSaver。
     */
    @JavascriptInterface
    fun bentoApplyRuntime(payload: String, callbackId: String) = dispatch(callbackId) {
        val manifest = registry.readManifest(appId)
            ?: throw IllegalArgumentException("应用不存在")
        if (manifest.format != AppFormat.BENTO) {
            throw IllegalArgumentException("这个应用不是 Bento 文档")
        }
        val p = parseObject(payload)
        val rt = optString(p, "rt") ?: ""
        val css = optString(p, "css") ?: ""
        if (rt.isEmpty()) throw IllegalArgumentException("bentoApplyRuntime 没有运行时块")
        if (rt.length > 2 * 1024 * 1024 || css.length > 2 * 1024 * 1024) {
            throw IllegalArgumentException("运行时块过大")
        }
        val result = bentoUpdater.applyRuntime(appId, rt, css)
        if (!result.ok) throw IllegalStateException(result.message)
        ok(
            "{" +
                "\"ok\":true," +
                "\"changed\":${result.changed}," +
                "\"message\":${jsonQuote(result.message)}" +
                "}"
        )
    }

    @JavascriptInterface
    fun pageError(payload: String, callbackId: String) {
        Log.w("LianPage", "页面异常: $payload")
        dispatch(callbackId) { ok("null") }
    }

    @JavascriptInterface
    fun diagnostics(payload: String, callbackId: String) = dispatch(callbackId) {
        val checks = listOf(
            "查询引擎: Kotlin 内存求值（不依赖 SQLite JSON1）",
            "doc_records: ${docs.collections(appId).size} 个集合",
            "权限: ${permissions.granted(appId).joinToString(",").ifEmpty { "（无）" }}",
        )
        ok(
            "{" +
                "\"appId\":${jsonQuote(appId)}," +
                "\"checks\":[${checks.joinToString(",") { jsonQuote(it) }}]" +
                "}"
        )
    }

    /* ---------------- 未实现（与鸿蒙 1.1.0 保持同一组） ---------------- */

    @JavascriptInterface
    fun syncIsConfigured(payload: String, callbackId: String) =
        notImplemented(callbackId, "sync.isConfigured")

    @JavascriptInterface
    fun syncExport(payload: String, callbackId: String) =
        notImplemented(callbackId, "sync.export")

    @JavascriptInterface
    fun syncList(payload: String, callbackId: String) =
        notImplemented(callbackId, "sync.listRemote")

    @JavascriptInterface
    fun syncImport(payload: String, callbackId: String) =
        notImplemented(callbackId, "sync.import")

    @JavascriptInterface
    fun peerSend(payload: String, callbackId: String) =
        notImplemented(callbackId, "peer.send")

    private fun notImplemented(callbackId: String, what: String) {
        deliver(
            callbackId,
            "{\"ok\":false,\"error\":\"not_implemented\",\"message\":${jsonQuote("$what 尚未实现")}}",
        )
    }

    /**
     * H5 给的占位文件名换成应用名，语义同鸿蒙 `betterName`。
     * 只在主文件名恰好是占位词时替换，后缀整段保留。
     */
    private fun betterName(name: String): String {
        if (appName.isEmpty()) return name
        val dot = name.indexOf('.')
        val base = if (dot >= 0) name.substring(0, dot) else name
        val placeholders = setOf("untitled", "unnamed", "document", "无标题", "未命名", "新建文档")
        if (base.trim().lowercase() !in placeholders) return name
        return appName + if (dot >= 0) name.substring(dot) else ""
    }

    fun destroy() {
        destroyed = true
        executor.shutdownNow()
    }

    companion object {
        private const val TAG = "CapsuleBridge"

        /** 注入的全局名。 */
        const val NAME = "capsuleBridge"
    }
}
