package dev.flstudy

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * 基于 AndroidKeyStore (AES-256-GCM) 的应用级安全凭据存储桥接，
 * 对齐 Windows 凭据管理器与 macOS Keychain 的操作系统级密钥保护能力。
 */
internal class CredentialKeystoreBridge(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val lock = Any()

    fun readAll(): Map<String, String> = synchronized(lock) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return emptyMap()
        val key = getOrCreateKey() ?: return emptyMap()
        val out = LinkedHashMap<String, String>()
        for ((target, raw) in prefs.all) {
            val encoded = raw as? String ?: continue
            val plain = decrypt(key, encoded)
            if (plain != null && plain.isNotEmpty()) {
                out[target] = plain
            }
        }
        out
    }

    fun write(target: String, secret: String) = synchronized(lock) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val key = getOrCreateKey() ?: return
        val encrypted = encrypt(key, secret) ?: return
        prefs.edit().putString(target, encrypted).apply()
    }

    fun delete(target: String) = synchronized(lock) {
        prefs.edit().remove(target).apply()
    }

    private fun getOrCreateKey(): SecretKey? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null
        return runCatching {
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val existing = ks.getKey(KEY_ALIAS, null) as? SecretKey
            if (existing != null) return existing
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
            val spec = KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build()
            gen.init(spec)
            gen.generateKey()
        }.getOrNull()
    }

    private fun encrypt(key: SecretKey, plain: String): String? = runCatching {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        val iv = cipher.iv
        val cipherBytes = cipher.doFinal(plain.toByteArray(StandardCharsets.UTF_8))
        val packed = ByteArray(1 + iv.size + cipherBytes.size)
        packed[0] = iv.size.toByte()
        System.arraycopy(iv, 0, packed, 1, iv.size)
        System.arraycopy(cipherBytes, 0, packed, 1 + iv.size, cipherBytes.size)
        Base64.encodeToString(packed, Base64.NO_WRAP)
    }.getOrNull()

    private fun decrypt(key: SecretKey, encoded: String): String? = runCatching {
        val packed = Base64.decode(encoded, Base64.NO_WRAP)
        if (packed.size < 2) return null
        val ivLen = packed[0].toInt() and 0xFF
        if (ivLen <= 0 || packed.size <= 1 + ivLen) return null
        val iv = packed.copyOfRange(1, 1 + ivLen)
        val cipherBytes = packed.copyOfRange(1 + ivLen, packed.size)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        String(cipher.doFinal(cipherBytes), StandardCharsets.UTF_8)
    }.getOrNull()

    private companion object {
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val KEY_ALIAS = "flstudy_credentials_aes_v1"
        const val PREFS_NAME = "flstudy_keystore_credentials"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val GCM_TAG_BITS = 128
    }
}
