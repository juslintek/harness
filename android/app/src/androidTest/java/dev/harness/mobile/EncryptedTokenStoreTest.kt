package dev.harness.mobile

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import dev.harness.mobile.core.crypto.EncryptedTokenStore
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.security.KeyStore
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class EncryptedTokenStoreTest {
    @Test
    fun savesAndReadsTokenWithAndroidKeyStore() = runBlocking {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val alias = "harness_token_test_${UUID.randomUUID()}"
        val store = EncryptedTokenStore(context, alias)
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        try {
            store.saveToken(alias, "fixture-token")
            assertTrue(keyStore.containsAlias(alias))
            assertEquals("fixture-token", EncryptedTokenStore(context, alias).getToken(alias))
        } finally {
            store.removeToken(alias)
            keyStore.deleteEntry(alias)
        }
    }
}
