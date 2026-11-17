package com.songwupei.lian.android.sync

import android.content.Context
import com.songwupei.lian.android.LianHost
import com.songwupei.lian.android.data.AppFormat
import com.songwupei.lian.android.data.AssetRow
import com.songwupei.lian.android.data.DocRow
import com.songwupei.lian.android.data.contentHash
import com.songwupei.lian.android.data.metaTsKey
import com.songwupei.lian.android.data.nowIso
import com.songwupei.lian.android.data.optString
import com.songwupei.lian.android.data.parseObject
import java.io.File
import java.time.Instant
import java.util.concurrent.atomic.AtomicBoolean

data class SyncReport(
    var ok: Boolean = false,
    var reason: String = "",
    var appsTotal: Int = 0,
    var appsChanged: Int = 0,
    var appsSkipped: Int = 0,
    var rowsApplied: Int = 0,
    var conflicts: Int = 0,
    var appErrors: Int = 0,
    var assetsUp: Int = 0,
    var assetsDown: Int = 0,
    var assetsApplied: Int = 0,
    var at: String = nowIso(),
)

data class HistoryEntry(
    val appId: String,
    val name: String,
    val isCode: Boolean,
    val size: Long,
)

/** 网盘上已有的应用；`installed=false` 的可以恢复。 */
data class RemoteApp(
    val appId: String,
    val name: String,
    val version: String,
    val installed: Boolean,
    val dataBytes: Long,
)

data class RestoreResult(
    val ok: Boolean,
    val message: String,
    val report: SyncReport?,
)

private data class CodeState(val version: String, val updatedAt: String, val moved: Boolean)

/**
 * WebDAV 同步的编排。逐条移植鸿蒙 `SyncEngine.ets`：
 *
 *   读远端 → 合并 → 写远端 → 远端接受了 → 才写回本机
 *
 * 这个次序是关键：中途崩溃最坏是白做一轮，不会出现"本机以为同步好了、
 * 远端其实没有"。合并是 `(本机, 远端)` 的纯函数，不依赖游标，
 * 所以跑一半断了再跑一次一定收敛。
 *
 * Android 侧只改了两处实现细节：传输用 OkHttp、密码用 Keystore 加密；
 * 远端文件名、目录布局、快照格式、比较规则都和鸿蒙一致。
 */
private val APP_ID_RE = Regex("^[a-z0-9][a-z0-9.-]{2,63}$")

class SyncEngine(private val context: Context, private val host: LianHost) {

    private val config = SyncConfig(context)
    private val running = AtomicBoolean(false)

    companion object {
        private const val MARKER = "lian-sync.json"
        private const val DATA_DIR = "data"
        private const val APPS_DIR = "apps"
        private const val ASSETS_DIR = "assets"
        private const val HISTORY_DIR = ".history"
        private const val MARKER_FORMAT = "lian-sync"
        private const val HISTORY_KEEP = 3
        private const val MAX_ATTEMPTS = 3
        private const val AUTO_MIN_GAP_MS = 10 * 60 * 1000L
    }

    fun testConnection(cfg: DavConfig): List<CheckStep> =
        DavClient(cfg.base, cfg.user, cfg.secret, cfg.root).check()

    fun isConfigured(): Boolean = config.isConfigured()

    fun lastSyncAt(): String = config.lastSyncAt()

    fun secretStoreAvailable(): Boolean = SecretStore.available

    fun loadConfig(): DavConfig? = config.load()

    fun saveConfig(cfg: DavConfig) = config.save(cfg)

    fun clearConfig() = config.clear()

    fun maybeAutoSync() {
        if (running.get()) return
        if (!config.isConfigured()) return
        val last = config.lastSyncAt()
        if (last.isNotEmpty()) {
            val ms = try {
                Instant.parse(last).toEpochMilli()
            } catch (_: Exception) {
                0L
            }
            if (ms > 0 && System.currentTimeMillis() - ms < AUTO_MIN_GAP_MS) return
        }
        try {
            sync()
        } catch (_: Exception) {
            // 背景行为：失败不打扰用户，想手动同步时去设置页看结果
        }
    }

    fun sync(): SyncReport {
        if (!running.compareAndSet(false, true)) {
            return SyncReport(reason = "已经有一轮同步在跑，这次先不重复")
        }
        try {
            return runSync()
        } finally {
            running.set(false)
        }
    }

    private fun runSync(): SyncReport {
        val report = SyncReport()
        val cfg = try {
            config.load()
        } catch (e: Exception) {
            report.reason = "读取配置失败：${e.message}"
            return report
        }
        if (cfg == null || cfg.secret.isEmpty()) {
            report.reason = "还没有配置网盘"
            return report
        }

        val backend = DavClient(cfg.base, cfg.user, cfg.secret, cfg.root)
        try {
            ensureRoot(backend)
        } catch (e: Exception) {
            report.reason = e.message ?: "网盘根目录不可用"
            return report
        }

        val remoteEtag = try {
            etagMap(backend)
        } catch (e: Exception) {
            report.reason = e.message ?: "读网盘目录失败"
            return report
        }
        val ids = appIds(backend, remoteEtag)
        report.appsTotal = ids.size
        val failures = mutableListOf<String>()

        for (appId in ids) {
            try {
                if (syncOne(appId, backend, remoteEtag, report)) {
                    report.appsChanged++
                } else {
                    report.appsSkipped++
                }
            } catch (e: Exception) {
                failures.add("$appId: ${e.message}")
                report.appErrors++
            }
        }

        if (failures.isNotEmpty()) {
            report.reason = "${failures.size} 个应用出错：${failures.first()}"
        } else {
            report.ok = true
            report.reason = ""
            config.setLastSyncAt(report.at)
        }
        return report
    }

    /* ================= 目录与标记 ================= */

    private fun ensureRoot(backend: DavClient) {
        val marker = backend.readText(MARKER)
        if (marker != null) {
            if (!marker.contains(MARKER_FORMAT)) {
                throw IllegalStateException(
                    "目标目录里已经有一个不认识的 lian-sync.json。为免弄乱你的文件，" +
                        "同步已中止 —— 换一个目录名再试。"
                )
            }
            return
        }
        val existing = backend.list("")
        if (existing.isNotEmpty()) {
            val names = existing.joinToString("、") { it.name + if (it.isDir) "/" else "" }
            throw IllegalStateException(
                "目标目录里已经有 ${existing.size} 项（$names），而且没有奁的标记文件。" +
                    "为免弄乱你的文件，同步已中止 —— 换个目录名再试。"
            )
        }
        backend.ensureDirs(listOf("", DATA_DIR, APPS_DIR, HISTORY_DIR))
        val w = backend.writeText(
            MARKER,
            "{\"format\":\"$MARKER_FORMAT\",\"v\":$SNAPSHOT_VERSION}",
            "*",
        )
        if (!w.ok) throw IllegalStateException("建标记文件失败（HTTP ${w.code}）")
    }

    private fun etagMap(backend: DavClient): Map<String, String> {
        val map = LinkedHashMap<String, String>()
        backend.list(DATA_DIR).forEach { e ->
            if (!e.isDir && e.name.endsWith(".json")) {
                map[e.name.dropLast(5)] = e.etag
            }
        }
        return map
    }

    private fun appIds(backend: DavClient, remoteEtag: Map<String, String>): List<String> {
        val set = LinkedHashSet<String>()
        set.addAll(host.registry.allAppIds())
        set.addAll(host.docs.docAppIds())
        set.addAll(remoteEtag.keys)
        try {
            backend.list(APPS_DIR).forEach { if (it.isDir) set.add(it.name) }
        } catch (_: Exception) {
        }
        return set.toList()
    }

    /* ================= 单个应用 ================= */

    private fun syncOne(
        appId: String,
        backend: DavClient,
        remoteEtag: Map<String, String>,
        report: SyncReport,
    ): Boolean {
        val fileName = "$appId.json"
        val remotePath = "$DATA_DIR/$fileName"
        val etag = remoteEtag[appId] ?: ""
        val exists = remoteEtag.containsKey(appId)

        val localFp = fingerprintOf(appId)
        val lastFp = host.syncState.get("fp.$appId")
        val lastEtag = host.syncState.get("etag.$appId")
        if (exists && etag.isNotEmpty() && etag == lastEtag && localFp == lastFp) {
            return false
        }

        val remoteText = if (exists) backend.readText(remotePath) else null
        var remote: AppSnapshot? = null
        if (remoteText != null) {
            val parsed = parseSnapshot(remoteText)
            if (parsed.snapshot == null) {
                throw IllegalStateException("${parsed.error}（已跳过，本机数据未动）")
            }
            remote = parsed.snapshot
        }

        val code = syncCode(appId, backend, remote)
        val localSnap = snapshotOf(appId).copy(
            codeVersion = code.version,
            codeUpdatedAt = code.updatedAt,
        )

        var currentEtag = etag
        var currentRemote = remote
        var currentText = remoteText

        repeat(MAX_ATTEMPTS) { attempt ->
            val result = mergeSnapshot(localSnap, currentRemote)
            val text = canonical(result.merged)

            if (currentText != null && text == currentText) {
                val rowsBefore = report.rowsApplied
                val assetsBefore = report.assetsApplied
                syncAssets(appId, backend, result.merged, report)
                applyLocally(appId, result.merged, localSnap, report)
                report.conflicts += result.conflicts
                remember(appId, currentEtag, fingerprintOf(appId))
                return code.moved ||
                    report.rowsApplied > rowsBefore ||
                    report.assetsApplied > assetsBefore
            }

            val w = backend.writeText(remotePath, text, if (currentRemote == null) "*" else currentEtag)
            if (w.ok) {
                snapshotHistory(appId, backend, currentText)
                syncAssets(appId, backend, result.merged, report)
                applyLocally(appId, result.merged, localSnap, report)
                report.conflicts += result.conflicts
                remember(appId, etagOf(backend, fileName), fingerprintOf(appId))
                return true
            }

            if (w.conflict) {
                val reread = backend.readText(remotePath)
                    ?: throw IllegalStateException("冲突后重读拿不到文件")
                val parsed = parseSnapshot(reread)
                if (parsed.snapshot == null) {
                    throw IllegalStateException("冲突后重读：${parsed.error}")
                }
                currentRemote = parsed.snapshot
                currentText = reread
                currentEtag = etagOf(backend, fileName)
            } else {
                throw IllegalStateException("写入被拒（HTTP ${w.code}）")
            }
        }
        throw IllegalStateException("冲突重试 $MAX_ATTEMPTS 次仍未成功")
    }

    private fun remember(appId: String, etag: String, fp: String) {
        host.syncState.put("etag.$appId", etag)
        host.syncState.put("fp.$appId", fp)
    }

    private fun etagOf(backend: DavClient, fileName: String): String =
        backend.list(DATA_DIR).firstOrNull { it.name == fileName }?.etag ?: ""

    /* ================= 快照 ================= */

    private fun snapshotOf(appId: String): AppSnapshot {
        val manifest = host.registry.readManifest(appId)
        val meta = mutableListOf<MetaEntry>()
        host.docs.rawMeta(appId).forEach { (key, value) ->
            var ts = host.syncState.get(metaTsKey(appId, key))
            if (ts.isEmpty()) {
                ts = nowIso()
                host.syncState.put(metaTsKey(appId, key), ts)
            }
            meta.add(MetaEntry(key, value, ts))
        }
        return AppSnapshot(
            appId = appId,
            name = manifest?.name ?: "",
            format = manifest?.format?.raw ?: "",
            codeVersion = manifest?.version ?: "",
            codeUpdatedAt = "",
            rows = host.docs.rawRows(appId),
            meta = meta,
            assets = host.assets.rawRows(appId),
        )
    }

    private fun fingerprintOf(appId: String): String =
        "${host.docs.docFingerprint(appId)}/${host.assets.assetFingerprint(appId)}/${codeFingerprintOf(appId)}"

    private fun codeFingerprintOf(appId: String): String {
        val m = host.registry.readManifest(appId)
        if (m == null || m.importedAt.isEmpty()) return "-"
        return localCodeFp(appId)
    }

    private fun localCodeFp(appId: String): String {
        val m = host.registry.readManifest(appId) ?: return "0|"
        return if (m.contentHash.isNotEmpty()) {
            "${m.contentHash}|${m.version}"
        } else {
            val ms = maxOf(
                host.registry.appFileMtime(appId, "index.html"),
                host.registry.appFileMtime(appId, "manifest.json"),
            )
            "$ms|${m.version}"
        }
    }

    /* ================= 应用本体 ================= */

    private fun syncCode(appId: String, backend: DavClient, remote: AppSnapshot?): CodeState {
        val remoteState = CodeState(
            version = remote?.codeVersion ?: "",
            updatedAt = remote?.codeUpdatedAt ?: "",
            moved = false,
        )
        val manifest = host.registry.readManifest(appId)
        if (manifest == null || manifest.importedAt.isEmpty()) return remoteState

        val localHtml = host.registry.readAppFile(appId, "index.html") ?: return remoteState
        val localManifest = host.registry.readAppFile(appId, "manifest.json") ?: ""
        val localVersion = versionOf(localManifest)
        val localHash = hashOf(localManifest)
        val localMs = maxOf(
            host.registry.appFileMtime(appId, "index.html"),
            host.registry.appFileMtime(appId, "manifest.json"),
        )

        val remoteManifest = backend.readText(appPath(appId, "manifest.json"))
        if (remoteManifest == null) {
            return uploadCode(appId, backend, localHtml, localManifest, null, "")
        }

        val localFp = localCodeFp(appId)
        val remoteIso = remoteState.updatedAt
        if (host.syncState.get("codeFp.$appId") == localFp &&
            host.syncState.get("codeIso.$appId") == remoteIso
        ) {
            return remoteState
        }

        val remoteMs = try {
            if (remoteIso.isEmpty()) 0L else Instant.parse(remoteIso).toEpochMilli()
        } catch (_: Exception) {
            0L
        }
        val remoteValid = remoteMs > 0

        if (sameCode(localHash, hashOf(remoteManifest), localVersion, versionOf(remoteManifest))) {
            host.syncState.put("codeFp.$appId", localFp)
            host.syncState.put("codeIso.$appId", remoteIso)
            return remoteState
        }

        if (remoteValid && remoteMs > localMs) {
            val html = backend.readText(appPath(appId, "index.html"))
                ?: throw IllegalStateException("远端有 manifest.json 却没有 index.html")
            snapshotCodeHistory(appId, backend, localHtml, localManifest)
            host.registry.writeAppFile(appId, "index.html", html)
            host.registry.writeAppFile(appId, "manifest.json", remoteManifest)
            host.syncState.put("codeFp.$appId", localCodeFp(appId))
            host.syncState.put("codeIso.$appId", remoteIso)
            return CodeState(versionOf(remoteManifest), remoteIso, true)
        }

        return uploadCode(appId, backend, localHtml, localManifest, remoteManifest, remoteIso)
    }

    private fun uploadCode(
        appId: String,
        backend: DavClient,
        html: String,
        manifest: String,
        oldManifest: String?,
        oldIso: String,
    ): CodeState {
        if (oldManifest != null) {
            val oldHtml = backend.readText(appPath(appId, "index.html"))
            if (oldHtml != null) snapshotCodeHistory(appId, backend, oldHtml, oldManifest)
        }
        backend.ensureDirs(listOf(APPS_DIR, "$APPS_DIR/$appId"))
        val w1 = backend.writeText(
            appPath(appId, "manifest.json"),
            manifest,
            if (oldManifest == null) "*" else "",
        )
        if (!w1.ok) throw IllegalStateException("上传 manifest.json 失败（HTTP ${w1.code}）")
        val w2 = backend.writeText(appPath(appId, "index.html"), html, "")
        if (!w2.ok) throw IllegalStateException("上传 index.html 失败（HTTP ${w2.code}）")

        val state = CodeState(versionOf(manifest), nowIso(), true)
        host.syncState.put("codeFp.$appId", localCodeFp(appId))
        host.syncState.put("codeIso.$appId", state.updatedAt)
        return state
    }

    /* ================= 附件 ================= */

    private fun syncAssets(appId: String, backend: DavClient, merged: AppSnapshot, report: SyncReport) {
        val remote = LinkedHashMap<String, Long>()
        backend.list("$ASSETS_DIR/$appId").forEach {
            if (!it.isDir) remote[it.name] = it.size
        }

        for (a in merged.assets) {
            if (a.deleted != 0) {
                if (host.assets.hasAsset(appId, a.id)) host.assets.deleteBytes(appId, a.id)
                continue
            }
            if (!host.assets.hasAsset(appId, a.id) && remote.containsKey(a.id)) {
                pullAsset(appId, a.id, a.bytes, remote[a.id] ?: 0, backend)
                report.assetsDown++
            }
        }

        for (a in merged.assets) {
            if (a.deleted != 0 || remote.containsKey(a.id)) continue
            if (host.assets.hasAsset(appId, a.id)) {
                pushAsset(appId, a.id, backend)
                report.assetsUp++
            }
        }
    }

    private fun pullAsset(appId: String, id: String, expect: Long, remoteSize: Long, backend: DavClient) {
        val bytes = backend.readBytes("$ASSETS_DIR/$appId/$id")
            ?: throw IllegalStateException("附件拉不下来：$id")
        if (expect > 0 && bytes.size.toLong() != expect) {
            throw IllegalStateException("附件大小和记录对不上：$id 记录 $expect，收到 ${bytes.size}")
        }
        if (remoteSize > 0 && bytes.size.toLong() != remoteSize) {
            throw IllegalStateException("附件大小和远端报的对不上：$id 远端 $remoteSize，收到 ${bytes.size}")
        }
        host.assets.writeBytes(appId, id, bytes)
    }

    private fun pushAsset(appId: String, id: String, backend: DavClient) {
        val bytes = host.assets.readBytes(appId, id) ?: return
        backend.ensureDirs(listOf(ASSETS_DIR, "$ASSETS_DIR/$appId"))
        val w = backend.writeBytes("$ASSETS_DIR/$appId/$id", bytes, "")
        if (!w.ok) throw IllegalStateException("附件传不上去：$id（HTTP ${w.code}）")
    }

    /* ================= 落地本机 ================= */

    private fun applyLocally(
        appId: String,
        merged: AppSnapshot,
        localSnap: AppSnapshot,
        report: SyncReport,
    ) {
        val before = localSnap.rows.associateBy { rowKey(it) }
        val changedRows = merged.rows.filter { r ->
            val b = before[rowKey(r)]
            b == null || b.updatedAt != r.updatedAt || b.deleted != r.deleted || b.doc != r.doc
        }
        report.rowsApplied += host.docs.applyRows(appId, changedRows)

        val puts = LinkedHashMap<String, String>()
        val deletes = mutableListOf<String>()
        val localMeta = localSnap.meta.associateBy { it.key }
        merged.meta.forEach { m ->
            if (m.value.isEmpty()) {
                deletes.add(m.key)
            } else if (localMeta[m.key]?.value != m.value) {
                puts[m.key] = m.value
            }
            if (m.ts.isNotEmpty()) host.syncState.put(metaTsKey(appId, m.key), m.ts)
        }
        host.docs.applyMeta(appId, puts, deletes)

        val beforeAssets = localSnap.assets.associateBy { it.id }
        val changedAssets = merged.assets.filter { a ->
            val b = beforeAssets[a.id]
            if (b != null && b.updatedAt == a.updatedAt && b.deleted == a.deleted) return@filter false
            if (a.deleted == 0 && !host.assets.hasAsset(appId, a.id)) {
                // 字节还没到，先不写这一行；下一轮补
                return@filter false
            }
            true
        }
        report.assetsApplied += host.assets.applyAssets(appId, changedAssets)
    }

    /* ================= 历史 ================= */

    private fun stamp(): String = nowIso().replace(":", "-").replace(".", "-")

    private fun snapshotHistory(appId: String, backend: DavClient, oldText: String?) {
        if (oldText.isNullOrEmpty()) return
        try {
            backend.ensureDirs(listOf("$HISTORY_DIR/$appId"))
            backend.writeText("$HISTORY_DIR/$appId/${stamp()}.json", oldText, "")
            pruneHistory(appId, backend)
        } catch (_: Exception) {
            // 存历史失败不该让整轮同步失败
        }
    }

    private fun snapshotCodeHistory(appId: String, backend: DavClient, html: String, manifest: String) {
        try {
            val dir = "$HISTORY_DIR/$appId/${stamp()}"
            backend.ensureDirs(listOf("$HISTORY_DIR/$appId", dir))
            backend.writeText("$dir/manifest.json", manifest, "")
            backend.writeText("$dir/index.html", html, "")
            pruneHistory(appId, backend)
        } catch (_: Exception) {
        }
    }

    private fun pruneHistory(appId: String, backend: DavClient) {
        try {
            val entries = backend.list("$HISTORY_DIR/$appId").sortedByDescending { it.name }
            entries.drop(HISTORY_KEEP).forEach { backend.remove("$HISTORY_DIR/$appId/${it.name}") }
        } catch (_: Exception) {
        }
    }

    /**
     * 列出网盘上已有的应用。
     *
     * 这是「从网盘恢复」的入口：先只读 `apps/<id>/manifest.json`，不下载代码。
     * 恢复动作由用户明确点，不会在同步时自动把"用户主动移除的应用"拉回来。
     */
    fun listRemoteApps(): List<RemoteApp> {
        val cfg = config.load() ?: return emptyList()
        if (cfg.secret.isEmpty()) return emptyList()
        val backend = DavClient(cfg.base, cfg.user, cfg.secret, cfg.root)
        val marker = backend.readText(MARKER)
        if (marker == null || !marker.contains(MARKER_FORMAT)) return emptyList()
        val dataSizes = backend.list(DATA_DIR)
            .filter { !it.isDir && it.name.endsWith(".json") }
            .associate { it.name.dropLast(5) to it.size }
        val out = mutableListOf<RemoteApp>()
        backend.list(APPS_DIR).filter { it.isDir }.forEach { entry ->
            val appId = entry.name
            if (!APP_ID_RE.matches(appId)) return@forEach
            val manifestText = try {
                backend.readText(appPath(appId, "manifest.json"))
            } catch (_: Exception) {
                null
            } ?: return@forEach
            val o = try {
                parseObject(manifestText)
            } catch (_: Exception) {
                null
            }
            out.add(
                RemoteApp(
                    appId = appId,
                    name = optString(o, "name") ?: appId,
                    version = optString(o, "version") ?: "",
                    installed = host.registry.isInstalled(appId),
                    dataBytes = dataSizes[appId] ?: 0L,
                )
            )
        }
        return out.sortedBy { it.name }
    }

    /**
     * 从网盘恢复一个应用的**本体**，然后跑一轮同步把数据/附件拉下来。
     *
     * 只有用户明确点「恢复」才会走这里 —— 普通同步仍然遵守"本机没代码就不动
     * 远端代码"的规则，避免把用户主动移除的应用又拉回来。
     */
    fun restoreApp(appId: String): RestoreResult {
        if (!APP_ID_RE.matches(appId)) {
            return RestoreResult(false, "应用 ID 不合法", null)
        }
        if (host.registry.isInstalled(appId)) {
            return RestoreResult(false, "本机已经装了这个应用", null)
        }
        val cfg = config.load()
            ?: return RestoreResult(false, "还没有配置网盘", null)
        if (cfg.secret.isEmpty()) return RestoreResult(false, "还没有配置网盘", null)
        val backend = DavClient(cfg.base, cfg.user, cfg.secret, cfg.root)
        val manifest = backend.readText(appPath(appId, "manifest.json"))
            ?: return RestoreResult(false, "网盘上找不到这个应用的 manifest.json", null)
        val html = backend.readText(appPath(appId, "index.html"))
            ?: return RestoreResult(false, "网盘上找不到这个应用的 index.html", null)

        host.registry.writeAppFile(appId, "index.html", html)
        host.registry.writeAppFile(appId, "manifest.json", manifest)
        val local = host.registry.readManifest(appId)
        if (local == null) {
            host.registry.remove(appId)
            return RestoreResult(false, "网盘上的 manifest.json 读不懂，已回滚", null)
        }
        if (local.importedAt.isEmpty() || local.contentHash.isEmpty()) {
            host.registry.writeManifest(
                appId,
                local.copy(
                    importedAt = local.importedAt.ifEmpty { nowIso() },
                    contentHash = local.contentHash.ifEmpty { contentHash(html) },
                ),
            )
        }
        val report = sync()
        return RestoreResult(
            true,
            "已从网盘恢复「${local.name}」" +
                if (report.ok) "" else "（代码已恢复，但数据同步未完成：${report.reason}）",
            report,
        )
    }

    fun historyIndex(): List<HistoryEntry> {
        val cfg = config.load() ?: return emptyList()
        if (cfg.secret.isEmpty()) return emptyList()
        val backend = DavClient(cfg.base, cfg.user, cfg.secret, cfg.root)
        val out = mutableListOf<HistoryEntry>()
        backend.list(HISTORY_DIR).forEach { app ->
            if (!app.isDir) return@forEach
            backend.list("$HISTORY_DIR/${app.name}").forEach { e ->
                out.add(HistoryEntry(app.name, e.name, e.isDir, e.size))
            }
        }
        out.sortByDescending { it.name }
        android.util.Log.i("LianSync", "historyIndex: ${out.size} 条，.history 下 ${backend.list(HISTORY_DIR).size} 项")
        return out
    }

    /**
     * 把某个应用的数据还原到历史版本。
     *
     * 还原的行盖上"现在"的时间戳——回滚不是回到过去，是"我现在就要这个内容"；
     * 否则下一轮合并立刻又输给当前版本。快照里没有的行立墓碑，让结果真的
     * 回到那一刻。只动本机，远端交给下一轮同步。
     */
    fun rollbackData(appId: String, name: String): Int {
        val cfg = config.load() ?: throw IllegalStateException("还没有配置网盘")
        val backend = DavClient(cfg.base, cfg.user, cfg.secret, cfg.root)
        val text = backend.readText("$HISTORY_DIR/$appId/$name")
            ?: throw IllegalStateException("这个版本在网盘上已经取不到了")
        val parsed = parseSnapshot(text)
        val snap = parsed.snapshot ?: throw IllegalStateException("这一版读不了：${parsed.error}")
        val now = nowIso()

        val keep = LinkedHashMap<String, DocRow>()
        snap.rows.forEach { r ->
            keep[rowKey(r)] = r.copy(updatedAt = now)
        }
        host.docs.rawRows(appId).forEach { r ->
            if (!keep.containsKey(rowKey(r)) && r.deleted == 0) {
                keep[rowKey(r)] = r.copy(updatedAt = now, deleted = 1)
            }
        }
        val rows = keep.values.toList()
        host.docs.applyRows(appId, rows)

        val puts = LinkedHashMap<String, String>()
        val deletes = mutableListOf<String>()
        val inSnap = mutableSetOf<String>()
        snap.meta.forEach { m ->
            inSnap.add(m.key)
            if (m.value.isEmpty()) deletes.add(m.key) else puts[m.key] = m.value
            host.syncState.put(metaTsKey(appId, m.key), now)
        }
        host.docs.rawMeta(appId).keys.forEach { k ->
            if (k !in inSnap) {
                deletes.add(k)
                host.syncState.put(metaTsKey(appId, k), now)
            }
        }
        host.docs.applyMeta(appId, puts, deletes)

        host.syncState.put("fp.$appId", "")
        host.syncState.put("etag.$appId", "")
        return rows.size
    }

    fun rollbackCode(appId: String, name: String) {
        val cfg = config.load() ?: throw IllegalStateException("还没有配置网盘")
        val backend = DavClient(cfg.base, cfg.user, cfg.secret, cfg.root)
        val dir = "$HISTORY_DIR/$appId/${name.trimEnd('/')}"
        val manifest = backend.readText("$dir/manifest.json")
            ?: throw IllegalStateException("这一版在网盘上已经取不到了")
        val html = backend.readText("$dir/index.html")
            ?: throw IllegalStateException("这一版缺少 index.html")
        host.registry.writeAppFile(appId, "index.html", html)
        host.registry.writeAppFile(appId, "manifest.json", manifest)
        host.syncState.put("codeFp.$appId", "")
        host.syncState.put("codeIso.$appId", "")
    }

    private fun appPath(appId: String, name: String): String = "$APPS_DIR/$appId/$name"
}
