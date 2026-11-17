package com.songwupei.lian.android.sync

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * 网盘密码的加密存取（Android Keystore，AES-256-GCM）。
 *
 * 要防的是能读到应用沙箱的人：设备被 root、备份被拖走。密钥由系统保管，
 * 不在应用目录里 —— 拷走 prefs 也解不开。
 *
 * 极少数设备上 Keystore 不可用：不阻断功能，退回明文，但 `available=false`，
 * 界面必须说出来。
 */
object SecretStore {
    private const val PREFIX = "enc:v1:"
    private const val ALIAS = "lian_dav_secret_v1"
    private const val IV_LEN = 12
    private const val TAG_BITS = 128

    @Volatile
    var available: Boolean = true
        private set

    @Synchronized
    private fun key(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getEntry(ALIAS, null) as? KeyStore.SecretKeyEntry)?.let { return it.secretKey }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return gen.generateKey()
    }

    fun encrypt(plain: String): String {
        if (plain.isEmpty()) return ""
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key())
            val iv = cipher.iv
            val body = cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
            available = true
            PREFIX + Base64.encodeToString(iv + body, Base64.NO_WRAP)
        } catch (_: Exception) {
            available = false
            plain
        }
    }

    fun decrypt(stored: String): String {
        if (!stored.startsWith(PREFIX)) return stored
        return try {
            val raw = Base64.decode(stored.removePrefix(PREFIX), Base64.NO_WRAP)
            require(raw.size > IV_LEN) { "密文太短" }
            val iv = raw.copyOfRange(0, IV_LEN)
            val body = raw.copyOfRange(IV_LEN, raw.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(TAG_BITS, iv))
            String(cipher.doFinal(body), Charsets.UTF_8)
        } catch (e: Exception) {
            available = false
            throw IllegalStateException("网盘密码解密失败（系统密钥可能被清了），请重新填一次", e)
        }
    }
}

data class DavConfig(
    val base: String,
    val user: String,
    val secret: String,
    val root: String,
)

/**
 * 同步配置。与鸿蒙 `SyncConfig` 同一个键名语义，但存在 Android 的
 * SharedPreferences（`lian-sync`）里。
 */
class SyncConfig(private val context: Context) {

    private val prefs = context.applicationContext
        .getSharedPreferences("lian-sync", Context.MODE_PRIVATE)

    fun load(): DavConfig? {
        val base = prefs.getString(K_BASE, "") ?: ""
        val user = prefs.getString(K_USER, "") ?: ""
        val root = prefs.getString(K_ROOT, "") ?: ""
        val stored = prefs.getString(K_SECRET, "") ?: ""
        if (base.isEmpty() && user.isEmpty() && stored.isEmpty()) return null
        // 解密失败必须抛，不能返回空密码 —— 那会让用户看到"密码不对"
        val secret = if (stored.isEmpty()) "" else SecretStore.decrypt(stored)
        return DavConfig(
            base = base.ifEmpty { DEFAULT_BASE },
            user = user,
            secret = secret,
            root = root.ifEmpty { DEFAULT_ROOT },
        )
    }

    fun save(cfg: DavConfig) {
        prefs.edit()
            .putString(K_BASE, cfg.base.trim())
            .putString(K_USER, cfg.user.trim())
            .putString(K_ROOT, cfg.root.trim().ifEmpty { DEFAULT_ROOT })
            .putString(K_SECRET, SecretStore.encrypt(cfg.secret))
            .apply()
    }

    fun isConfigured(): Boolean {
        val cfg = try {
            load()
        } catch (_: Exception) {
            return false
        } ?: return false
        return cfg.base.isNotEmpty() && cfg.user.isNotEmpty() && cfg.secret.isNotEmpty()
    }

    fun lastSyncAt(): String = prefs.getString(K_LAST_AT, "") ?: ""

    fun setLastSyncAt(iso: String) {
        prefs.edit().putString(K_LAST_AT, iso).apply()
    }

    /** 清掉本机同步配置与账本；云端数据不动。 */
    fun clear() {
        prefs.edit().clear().apply()
    }

    companion object {
        const val DEFAULT_BASE = "https://dav.jianguoyun.com/dav"
        const val DEFAULT_ROOT = "奁"

        private const val K_BASE = "dav.base"
        private const val K_USER = "dav.user"
        private const val K_SECRET = "dav.secret"
        private const val K_ROOT = "dav.root"
        private const val K_LAST_AT = "sync.lastAt"
    }
}
