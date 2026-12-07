package dev.pushee.pushee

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
 * Keystore-backed storage for the device secret, device id and subscriber id
 * (docs/sdk-contract.md, Storage).
 *
 * Values are encrypted with AES-256-GCM under a non-exportable key in the
 * AndroidKeyStore and kept in the SharedPreferences file `pushee_secure`.
 * The Keystore key is never part of a backup, so a restored copy of the file
 * on another phone cannot be decrypted and reads as absent (the device then
 * registers as a new subscriber). Apps should still exclude
 * `sharedpref/pushee_secure.xml` from Auto Backup (see the README).
 *
 * Writes use commit() so the caller knows the value is on disk before the
 * first registration is sent.
 */
internal class PusheeSecureStore(context: Context) {
    private val prefs = context.applicationContext
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    @Synchronized
    fun write(key: String, value: String): Boolean = try {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
        val sealed = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val encoded = b64(cipher.iv) + ":" + b64(sealed)
        prefs.edit().putString(key, encoded).commit()
    } catch (e: Exception) {
        false
    }

    @Synchronized
    fun read(key: String): String? {
        val stored = prefs.getString(key, null) ?: return null
        return try {
            val parts = stored.split(":")
            require(parts.size == 2)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                secretKey(),
                GCMParameterSpec(128, unb64(parts[0])),
            )
            cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
            String(cipher.doFinal(unb64(parts[1])), Charsets.UTF_8)
        } catch (e: Exception) {
            // Restored from a backup of another phone, or the key was lost:
            // the value cannot be recovered. Forget it.
            prefs.edit().remove(key).commit()
            null
        }
    }

    @Synchronized
    fun delete(key: String) {
        prefs.edit().remove(key).commit()
    }

    private fun secretKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (keyStore.getEntry(KEY_ALIAS, null) as? KeyStore.SecretKeyEntry)?.let {
            return it.secretKey
        }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }

    private fun b64(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
    private fun unb64(text: String) = Base64.decode(text, Base64.NO_WRAP)

    companion object {
        const val PREFS = "pushee_secure"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val KEY_ALIAS = "dev.pushee.secure.v1"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
    }
}
