package dev.harness.mobile.core.crypto

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

private const val GCM_IV_BYTES = 12

interface TokenStore {
    suspend fun saveToken(key: String, token: String)
    suspend fun getToken(key: String): String?
    suspend fun removeToken(key: String)
    suspend fun clear()
}

val Context.tokenDataStore: DataStore<Preferences> by preferencesDataStore(name = "harness_tokens")

class EncryptedTokenStore(
    private val dataStore: DataStore<Preferences>,
    private val keyAlias: String = "harness_token_store_aes"
) : TokenStore {

    constructor(context: Context, keyAlias: String = "harness_token_store_aes") : this(
        context.tokenDataStore,
        keyAlias
    )

    private val secretKey: SecretKey by lazy { getOrCreateSecretKey() }

    private fun getOrCreateSecretKey(): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (keyStore.containsAlias(keyAlias)) {
            return keyStore.getKey(keyAlias, null) as SecretKey
        }

        val spec = KeyGenParameterSpec.Builder(
            keyAlias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(spec)
            generateKey()
        }
    }

    private fun encrypt(plainText: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secretKey)
        val iv = cipher.iv
        check(iv != null && iv.size == GCM_IV_BYTES) { "AES-GCM provider returned an unsupported IV" }
        val cipherText = cipher.doFinal(plainText.toByteArray(StandardCharsets.UTF_8))
        val combined = ByteArray(iv.size + cipherText.size)
        System.arraycopy(iv, 0, combined, 0, iv.size)
        System.arraycopy(cipherText, 0, combined, iv.size, cipherText.size)
        return Base64.getUrlEncoder().withoutPadding().encodeToString(combined)
    }

    private fun decrypt(encryptedBase64: String): String? {
        return try {
            val combined = Base64.getUrlDecoder().decode(encryptedBase64)
            if (combined.size < GCM_IV_BYTES + 16) return null
            val iv = ByteArray(GCM_IV_BYTES)
            val cipherText = ByteArray(combined.size - GCM_IV_BYTES)
            System.arraycopy(combined, 0, iv, 0, GCM_IV_BYTES)
            System.arraycopy(combined, GCM_IV_BYTES, cipherText, 0, cipherText.size)

            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, secretKey, GCMParameterSpec(128, iv))
            val plainBytes = cipher.doFinal(cipherText)
            String(plainBytes, StandardCharsets.UTF_8)
        } catch (_: Exception) {
            null
        }
    }

    override suspend fun saveToken(key: String, token: String) {
        val encrypted = encrypt(token)
        val prefKey = stringPreferencesKey(key)
        dataStore.edit { prefs ->
            prefs[prefKey] = encrypted
        }
    }

    override suspend fun getToken(key: String): String? {
        val prefKey = stringPreferencesKey(key)
        val encrypted = dataStore.data.map { prefs -> prefs[prefKey] }.first() ?: return null
        return decrypt(encrypted)
    }

    override suspend fun removeToken(key: String) {
        val prefKey = stringPreferencesKey(key)
        dataStore.edit { prefs ->
            prefs.remove(prefKey)
        }
    }

    override suspend fun clear() {
        dataStore.edit { prefs ->
            prefs.clear()
        }
    }
}

class InMemoryTokenStore : TokenStore {
    private val map = mutableMapOf<String, String>()

    override suspend fun saveToken(key: String, token: String) {
        map[key] = token
    }

    override suspend fun getToken(key: String): String? = map[key]

    override suspend fun removeToken(key: String) {
        map.remove(key)
    }

    override suspend fun clear() {
        map.clear()
    }
}
