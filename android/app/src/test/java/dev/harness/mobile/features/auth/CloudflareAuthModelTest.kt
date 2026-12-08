package dev.harness.mobile.features.auth

import dev.harness.mobile.core.crypto.DeviceKeySigner
import dev.harness.mobile.core.model.CloudflareStatusResponse
import dev.harness.mobile.core.model.MobileCloudflareOptionsBody
import dev.harness.mobile.core.model.MobileCloudflareVerifyBody
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CloudflareAuthModelTest {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    @Test
    fun `cloudflare mobile bodies serialize and canonical pair payload matches server format`() {
        val status = json.decodeFromString<CloudflareStatusResponse>(
            """{"enabled":true,"name":"Cloudflare Access","teamDomain":"acme.cloudflareaccess.com"}"""
        )
        assertTrue(status.enabled)
        assertEquals("acme.cloudflareaccess.com", status.teamDomain)

        val optsJson = json.encodeToString(MobileCloudflareOptionsBody(assertion = "jwt.header.sig", deviceName = "Pixel"))
        assertTrue(optsJson.contains("jwt.header.sig"))

        val canonical = DeviceKeySigner.buildPairPayload("https://harness.example", "ch-1", "n-1")
        assertEquals("harness-mobile-pair-v1|https://harness.example|ch-1|n-1", canonical)

        val verifyJson = json.encodeToString(
            MobileCloudflareVerifyBody(
                challengeId = "ch-1",
                deviceName = "Pixel",
                publicKeySpki = "spki",
                signature = "sig"
            )
        )
        assertTrue(verifyJson.contains("\"platform\":\"android\""))
    }
}
