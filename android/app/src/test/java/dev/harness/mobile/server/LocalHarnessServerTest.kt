package dev.harness.mobile.server

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class LocalHarnessServerTest {
    private lateinit var server: LocalHarnessServer
    private lateinit var baseUrl: String
    private val client = OkHttpClient()
    private val jsonType = "application/json".toMediaType()

    @Before
    fun setUp() {
        server = LocalHarnessServer(bindAddress = "127.0.0.1", requestedPort = 0)
        val port = server.start()
        baseUrl = "http://127.0.0.1:$port"
    }

    @After
    fun tearDown() {
        server.stop()
    }

    @Test
    fun health_onboarding_pair_and_board_crud_work() {
        val healthRes = client.newCall(Request.Builder().url("$baseUrl/api/health").build()).execute()
        assertEquals(200, healthRes.code)
        assertTrue(healthRes.body!!.string().contains("\"ok\":true"))

        val onbBefore = client.newCall(Request.Builder().url("$baseUrl/api/onboarding/status").build()).execute()
        assertEquals(200, onbBefore.code)
        val beforeObj = Json.parseToJsonElement(onbBefore.body!!.string()).jsonObject
        assertFalse(beforeObj["hasUsers"]!!.jsonPrimitive.content.toBoolean())

        val pairCode = server.createPairCodeForAdmin("owner@android.local")
        val optRes = client.newCall(
            Request.Builder()
                .url("$baseUrl/api/auth/mobile/pair/options")
                .post("""{"code":"$pairCode","deviceName":"Pixel"}""".toRequestBody(jsonType))
                .build()
        ).execute()
        assertEquals(200, optRes.code)
        val challengeId = Json.parseToJsonElement(optRes.body!!.string()).jsonObject["challengeId"]!!.jsonPrimitive.content

        val verRes = client.newCall(
            Request.Builder()
                .url("$baseUrl/api/auth/mobile/pair/verify")
                .post("""{"challengeId":"$challengeId","code":"$pairCode","deviceName":"Pixel","platform":"android","publicKeySpki":"k","signature":"s"}""".toRequestBody(jsonType))
                .build()
        ).execute()
        assertEquals(200, verRes.code)
        val token = Json.parseToJsonElement(verRes.body!!.string()).jsonObject["token"]!!.jsonPrimitive.content
        assertTrue(token.startsWith("hmob_"))

        val createTask = client.newCall(
            Request.Builder()
                .url("$baseUrl/api/projects/proj_default/tasks")
                .header("Authorization", "Bearer $token")
                .post("""{"title":"Android hosted task","description":"Works on LAN"}""".toRequestBody(jsonType))
                .build()
        ).execute()
        assertEquals(201, createTask.code)

        val listTasks = client.newCall(
            Request.Builder()
                .url("$baseUrl/api/projects/proj_default/tasks")
                .header("Authorization", "Bearer $token")
                .build()
        ).execute()
        assertEquals(200, listTasks.code)
        val arr = Json.parseToJsonElement(listTasks.body!!.string()).jsonArray
        assertEquals(1, arr.size)
        assertEquals("Android hosted task", arr[0].jsonObject["title"]!!.jsonPrimitive.content)
    }
}
