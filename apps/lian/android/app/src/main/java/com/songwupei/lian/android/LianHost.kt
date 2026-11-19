package com.songwupei.lian.android

import android.content.Context
import com.songwupei.lian.android.data.AppRegistry
import com.songwupei.lian.android.data.AssetStore
import com.songwupei.lian.android.data.CapsuleUpdater
import com.songwupei.lian.android.data.DocStore
import com.songwupei.lian.android.data.Importer
import com.songwupei.lian.android.data.LianDatabase
import com.songwupei.lian.android.data.PermissionStore
import com.songwupei.lian.android.data.SettingsStore
import com.songwupei.lian.android.data.SyncStateStore
import com.songwupei.lian.android.sync.SyncEngine
import com.songwupei.lian.android.web.BentoUpdater
import java.io.File

/**
 * 进程内共享的依赖。相当于鸿蒙侧的 `LianHost`。
 */
class LianHost private constructor(context: Context) {
    val appContext: Context = context.applicationContext
    private val db = LianDatabase.get(appContext)
    val registry = AppRegistry(appContext)
    val docs = DocStore(db)
    val assets = AssetStore(db, File(appContext.filesDir, "assets"))
    val permissions = PermissionStore(db)
    val settings = SettingsStore(appContext)
    val syncState = SyncStateStore(db.writableDatabase)
    val importer = Importer(appContext, registry, docs, assets)
    val bentoUpdater = BentoUpdater(appContext, registry)
    val capsuleUpdater = CapsuleUpdater(appContext, registry, importer)
    val sync = SyncEngine(appContext, this)

    companion object {
        @Volatile
        private var instance: LianHost? = null

        fun get(context: Context): LianHost = instance ?: synchronized(this) {
            instance ?: LianHost(context).also { instance = it }
        }
    }
}
