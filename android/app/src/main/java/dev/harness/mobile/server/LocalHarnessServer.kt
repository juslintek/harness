package dev.harness.mobile.server

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

interface LocalHubStore {
    fun hasUsers(): Boolean
    fun instanceId(): String
    fun createOrGetAdmin(email: String, name: String): HubUser
    fun saveToken(token: String, userId: String)
    fun userForToken(token: String): HubUser?
    fun createPairCode(userId: String): String
    fun consumePairCode(code: String): String?
    fun listTasks(projectId: String): List<HubTask>
    fun createTask(projectId: String, title: String, description: String): HubTask
    fun moveTask(taskId: String, toStatus: String): HubTask?
    fun listMessages(channelId: String): List<HubMessage>
    fun postMessage(channelId: String, authorId: String, body: String): HubMessage
    fun listNotes(): List<HubNote>
    fun createNote(title: String, body: String): HubNote
}

@Serializable
data class HubUser(
    val id: String,
    val email: String,
    val name: String,
    val instanceAdmin: Boolean = true,
    val createdAt: Long = System.currentTimeMillis()
)

@Serializable
data class HubTask(
    val id: String,
    val orgId: String,
    val projectId: String,
    val number: Int,
    val title: String,
    val description: String,
    val status: String,
    val createdAt: Long,
    val updatedAt: Long
)

@Serializable
data class HubMessage(
    val id: String,
    val channelId: String,
    val authorId: String,
    val body: String,
    val createdAt: Long
)

@Serializable
data class HubNote(
    val id: String,
    val title: String,
    val body: String,
    val updatedAt: Long
)

class InMemoryHubStore(
    private val instId: String = UUID.randomUUID().toString()
) : LocalHubStore {
    private val users = ConcurrentHashMap<String, HubUser>()
    private val tokens = ConcurrentHashMap<String, String>()
    private val pairCodes = ConcurrentHashMap<String, Pair<String, Long>>()
    private val tasks = mutableListOf<HubTask>()
    private val messages = mutableListOf<HubMessage>()
    private val notes = mutableListOf<HubNote>()
    private var nextTaskNumber = 1

    override fun hasUsers(): Boolean = users.isNotEmpty()
    override fun instanceId(): String = instId

    @Synchronized
    override fun createOrGetAdmin(email: String, name: String): HubUser {
        val cleanEmail = email.ifBlank { "admin@local.harness" }
        users.values.find { it.email.equals(cleanEmail, ignoreCase = true) }?.let { return it }
        val user = HubUser(
            id = "u_${UUID.randomUUID()}",
            email = cleanEmail,
            name = name.ifBlank { "Android Host Admin" }
        )
        users[user.id] = user
        return user
    }

    override fun saveToken(token: String, userId: String) {
        tokens[token] = userId
    }

    override fun userForToken(token: String): HubUser? = tokens[token]?.let { users[it] }

    override fun createPairCode(userId: String): String {
        val raw = ByteArray(16)
        SecureRandom().nextBytes(raw)
        val code = Base64.getUrlEncoder().withoutPadding().encodeToString(raw)
        pairCodes[code] = userId to (System.currentTimeMillis() + 5 * 60_000L)
        return code
    }

    override fun consumePairCode(code: String): String? {
        val entry = pairCodes.remove(code) ?: return null
        return if (entry.second > System.currentTimeMillis()) entry.first else null
    }

    @Synchronized
    override fun listTasks(projectId: String): List<HubTask> =
        tasks.filter { it.projectId == projectId }

    @Synchronized
    override fun createTask(projectId: String, title: String, description: String): HubTask {
        val now = System.currentTimeMillis()
        val task = HubTask(
            id = "t_${UUID.randomUUID()}",
            orgId = "org_default",
            projectId = projectId,
            number = nextTaskNumber++,
            title = title,
            description = description,
            status = "todo",
            createdAt = now,
            updatedAt = now
        )
        tasks.add(task)
        return task
    }

    @Synchronized
    override fun moveTask(taskId: String, toStatus: String): HubTask? {
        val idx = tasks.indexOfFirst { it.id == taskId }
        if (idx < 0) return null
        val updated = tasks[idx].copy(status = toStatus, updatedAt = System.currentTimeMillis())
        tasks[idx] = updated
        return updated
    }

    @Synchronized
    override fun listMessages(channelId: String): List<HubMessage> =
        messages.filter { it.channelId == channelId }

    @Synchronized
    override fun postMessage(channelId: String, authorId: String, body: String): HubMessage {
        val msg = HubMessage(
            id = "m_${UUID.randomUUID()}",
            channelId = channelId,
            authorId = authorId,
            body = body,
            createdAt = System.currentTimeMillis()
        )
        messages.add(msg)
        return msg
    }

    @Synchronized
    override fun listNotes(): List<HubNote> = notes.toList()

    @Synchronized
    override fun createNote(title: String, body: String): HubNote {
        val note = HubNote(
            id = "n_${UUID.randomUUID()}",
            title = title,
            body = body,
            updatedAt = System.currentTimeMillis()
        )
        notes.add(note)
        return note
    }
}

class LocalHarnessServer(
    private val store: LocalHubStore = InMemoryHubStore(),
    private val bindAddress: String = "0.0.0.0",
    private val requestedPort: Int = 4100,
    private val originOverride: String? = null
) {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val running = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var pool: ExecutorService? = null
    private val challenges = ConcurrentHashMap<String, Pair<String, String>>()
    val bootstrapEnrollCode: String = "android-enroll-${UUID.randomUUID().toString().take(8)}"

    val port: Int
        get() = serverSocket?.localPort ?: requestedPort

    val origin: String
        get() = originOverride ?: "http://127.0.0.1:$port"

    fun start(): Int {
        if (!running.compareAndSet(false, true)) return port
        val socket = ServerSocket(requestedPort, 50, InetAddress.getByName(bindAddress))
        serverSocket = socket
        val executor = Executors.newCachedThreadPool()
        pool = executor
        executor.submit {
            while (running.get() && !socket.isClosed) {
                try {
                    val client = socket.accept()
                    executor.submit { handleClient(client) }
                } catch (_: Exception) {
                    if (!running.get()) break
                }
            }
        }
        return socket.localPort
    }

    fun stop() {
        running.set(false)
        try { serverSocket?.close() } catch (_: Exception) {}
        serverSocket = null
        pool?.shutdownNow()
        pool = null
    }

    fun createPairCodeForAdmin(email: String = "admin@android.harness"): String {
        val user = store.createOrGetAdmin(email, "Android Host Admin")
        return store.createPairCode(user.id)
    }

    private fun handleClient(socket: Socket) {
        socket.use { sock ->
            sock.soTimeout = 5000
            val input = BufferedInputStream(sock.getInputStream())
            val req = readHttpRequest(input) ?: return
            val response = try {
                route(req)
            } catch (e: Exception) {
                jsonResp(500, """{"error":"${e.message?.replace("\"", "'") ?: "internal_error"}"}""")
            }
            val out = sock.getOutputStream()
            out.write(response)
            out.flush()
        }
    }

    private data class HttpReq(
        val method: String,
        val path: String,
        val headers: Map<String, String>,
        val body: String
    )

    private fun readHttpRequest(input: BufferedInputStream): HttpReq? {
        val line = readLine(input) ?: return null
        val parts = line.split(" ")
        if (parts.size < 2) return null
        val method = parts[0].uppercase()
        val path = parts[1].substringBefore("?")
        val headers = mutableMapOf<String, String>()
        while (true) {
            val h = readLine(input) ?: break
            if (h.isEmpty()) break
            val idx = h.indexOf(':')
            if (idx > 0) {
                headers[h.substring(0, idx).trim().lowercase()] = h.substring(idx + 1).trim()
            }
        }
        val contentLength = headers["content-length"]?.toIntOrNull()?.coerceIn(0, 1_048_576) ?: 0
        val bodyBytes = ByteArray(contentLength)
        var read = 0
        while (read < contentLength) {
            val n = input.read(bodyBytes, read, contentLength - read)
            if (n < 0) break
            read += n
        }
        return HttpReq(method, path, headers, String(bodyBytes, 0, read, StandardCharsets.UTF_8))
    }

    private fun readLine(input: BufferedInputStream): String? {
        val buf = ByteArrayOutputStream()
        while (true) {
            val b = input.read()
            if (b == -1) return if (buf.size() == 0) null else buf.toString(StandardCharsets.UTF_8)
            if (b == '\n'.code) break
            if (b != '\r'.code) buf.write(b)
        }
        return buf.toString(StandardCharsets.UTF_8)
    }

    private fun bearerUser(req: HttpReq): HubUser? {
        val auth = req.headers["authorization"] ?: return null
        if (!auth.startsWith("Bearer ")) return null
        return store.userForToken(auth.removePrefix("Bearer ").trim())
    }

    private fun parseJsonObj(body: String): JsonObject =
        if (body.isBlank()) buildJsonObject {} else json.parseToJsonElement(body).jsonObject

    private fun mintToken(): String {
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        return "hmob_" + Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }

    private fun route(req: HttpReq): ByteArray {
        val path = req.path
        if (req.method == "GET" && path == "/api/health") {
            return jsonResp(200, """{"ok":true,"instanceId":"${store.instanceId()}","version":"1.0.0-android"}""")
        }
        if (req.method == "GET" && path == "/api/onboarding/status") {
            val hasUsers = store.hasUsers()
            val payload = buildJsonObject {
                put("initialized", hasUsers)
                put("hasUsers", hasUsers)
                put("instanceId", store.instanceId())
                put("version", "1.0.0-android")
                put("platform", "android")
                put("origin", origin)
                put("tunnel", buildJsonObject { put("running", JsonPrimitive(null as String?)); put("origin", JsonPrimitive(null as String?)) })
                put("cloudflareAccessEnabled", false)
                put("oidcProviderCount", 0)
            }
            return jsonResp(200, json.encodeToString(payload))
        }
        if (req.method == "POST" && path.startsWith("/api/auth/mobile/enroll/")) {
            return handleEnroll(req, path)
        }
        if (req.method == "POST" && path == "/api/auth/mobile/pair/options") {
            val obj = parseJsonObj(req.body)
            val code = obj["code"]?.jsonPrimitive?.content ?: ""
            val userId = store.consumePairCode(code) ?: return jsonResp(400, """{"error":"invalid_code"}""")
            val challengeId = "ch_${UUID.randomUUID()}"
            val nonce = UUID.randomUUID().toString()
            challenges[challengeId] = "pair" to userId
            return jsonResp(200, """{"challengeId":"$challengeId","nonce":"$nonce","rpOrigin":"$origin"}""")
        }
        if (req.method == "POST" && path == "/api/auth/mobile/pair/verify") {
            val obj = parseJsonObj(req.body)
            val challengeId = obj["challengeId"]?.jsonPrimitive?.content ?: ""
            val ch = challenges.remove(challengeId) ?: return jsonResp(400, """{"error":"invalid_challenge"}""")
            val token = mintToken()
            store.saveToken(token, ch.second)
            val user = store.createOrGetAdmin("admin@android.harness", "Android Host Admin")
            val body = buildJsonObject {
                put("token", token)
                put("deviceId", "dev_${UUID.randomUUID()}")
                put("user", json.parseToJsonElement(json.encodeToString(user)))
            }
            return jsonResp(200, json.encodeToString(body))
        }

        val actor = bearerUser(req) ?: return jsonResp(401, """{"error":"unauthorized"}""")
        return routeAuthed(req, path, actor)
    }

    private fun handleEnroll(req: HttpReq, path: String): ByteArray {
        val rest = path.removePrefix("/api/auth/mobile/enroll/")
        val parts = rest.split("/")
        if (parts.size != 2 || parts[0] != bootstrapEnrollCode) {
            return jsonResp(400, """{"error":"enrollment code is not valid"}""")
        }
        if (parts[1] == "options") {
            val obj = parseJsonObj(req.body)
            val user = store.createOrGetAdmin(
                obj["email"]?.jsonPrimitive?.content ?: "",
                obj["name"]?.jsonPrimitive?.content ?: ""
            )
            val challengeId = "ch_${UUID.randomUUID()}"
            challenges[challengeId] = "enroll" to user.id
            return jsonResp(200, """{"challengeId":"$challengeId","nonce":"${UUID.randomUUID()}","userId":"${user.id}","rpOrigin":"$origin"}""")
        }
        if (parts[1] == "verify") {
            val obj = parseJsonObj(req.body)
            val challengeId = obj["challengeId"]?.jsonPrimitive?.content ?: ""
            val ch = challenges.remove(challengeId) ?: return jsonResp(400, """{"error":"invalid_challenge"}""")
            val token = mintToken()
            store.saveToken(token, ch.second)
            val user = store.createOrGetAdmin("", "")
            val payload = buildJsonObject {
                put("token", token)
                put("deviceId", "dev_${UUID.randomUUID()}")
                put("user", json.parseToJsonElement(json.encodeToString(user)))
                put("recoveryCodes", buildJsonArray { add(JsonPrimitive("android-recovery-1")) })
            }
            return jsonResp(200, json.encodeToString(payload))
        }
        return jsonResp(404, """{"error":"not_found"}""")
    }

    private fun routeAuthed(req: HttpReq, path: String, actor: HubUser): ByteArray {
        if (req.method == "GET" && path == "/api/auth/me") {
            val body = buildJsonObject {
                put("user", json.parseToJsonElement(json.encodeToString(actor)))
                put("session", buildJsonObject {
                    put("id", "sess_android")
                    put("method", "mobile")
                    put("stepUpAt", System.currentTimeMillis())
                    put("stepUpFresh", true)
                })
                put("orgs", buildJsonArray {
                    add(buildJsonObject {
                        put("id", "org_default")
                        put("slug", "default")
                        put("name", "Android Hub")
                        put("role", "owner")
                    })
                })
            }
            return jsonResp(200, json.encodeToString(body))
        }
        if (req.method == "POST" && path == "/api/auth/mobile/pair/start") {
            val code = store.createPairCode(actor.id)
            val uri = "harness://pair?origin=${java.net.URLEncoder.encode(origin, "UTF-8")}&code=$code"
            return jsonResp(201, """{"code":"$code","expiresAt":${System.currentTimeMillis() + 300_000L},"uri":"$uri"}""")
        }
        if (req.method == "GET" && path == "/api/orgs") {
            return jsonResp(200, """[{"id":"org_default","slug":"default","name":"Android Hub","createdAt":1}]""")
        }
        if (req.method == "GET" && path == "/api/orgs/default") {
            return jsonResp(200, """{"org":{"id":"org_default","slug":"default","name":"Android Hub"},"projects":[{"id":"proj_default","orgId":"org_default","key":"AND","name":"Android Hub"}]}""")
        }
        if (req.method == "GET" && path.startsWith("/api/projects/") && path.endsWith("/tasks")) {
            val pid = path.removePrefix("/api/projects/").removeSuffix("/tasks")
            return jsonResp(200, json.encodeToString(store.listTasks(pid)))
        }
        if (req.method == "POST" && path.startsWith("/api/projects/") && path.endsWith("/tasks")) {
            val pid = path.removePrefix("/api/projects/").removeSuffix("/tasks")
            val obj = parseJsonObj(req.body)
            val task = store.createTask(
                pid,
                obj["title"]?.jsonPrimitive?.content ?: "Task",
                obj["description"]?.jsonPrimitive?.content ?: ""
            )
            return jsonResp(201, json.encodeToString(task))
        }
        if (req.method == "POST" && path.startsWith("/api/tasks/") && path.endsWith("/move")) {
            val tid = path.removePrefix("/api/tasks/").removeSuffix("/move")
            val obj = parseJsonObj(req.body)
            val moved = store.moveTask(tid, obj["to"]?.jsonPrimitive?.content ?: "todo")
                ?: return jsonResp(404, """{"error":"not_found"}""")
            return jsonResp(200, json.encodeToString(moved))
        }
        if (req.method == "GET" && path.startsWith("/api/channels/") && path.endsWith("/messages")) {
            val cid = path.removePrefix("/api/channels/").removeSuffix("/messages")
            return jsonResp(200, json.encodeToString(store.listMessages(cid)))
        }
        if (req.method == "POST" && path.startsWith("/api/channels/") && path.endsWith("/messages")) {
            val cid = path.removePrefix("/api/channels/").removeSuffix("/messages")
            val obj = parseJsonObj(req.body)
            val msg = store.postMessage(cid, actor.id, obj["body"]?.jsonPrimitive?.content ?: "")
            return jsonResp(201, json.encodeToString(msg))
        }
        if (req.method == "GET" && path == "/api/memory/notes") {
            return jsonResp(200, json.encodeToString(store.listNotes()))
        }
        if (req.method == "POST" && path == "/api/memory/notes") {
            val obj = parseJsonObj(req.body)
            val note = store.createNote(
                obj["title"]?.jsonPrimitive?.content ?: "Note",
                obj["body"]?.jsonPrimitive?.content ?: ""
            )
            return jsonResp(201, json.encodeToString(note))
        }
        return jsonResp(404, """{"error":"not_found"}""")
    }

    private fun jsonResp(status: Int, body: String): ByteArray {
        val reason = when (status) {
            200 -> "OK"
            201 -> "Created"
            400 -> "Bad Request"
            401 -> "Unauthorized"
            404 -> "Not Found"
            else -> "Internal Server Error"
        }
        val payload = body.toByteArray(StandardCharsets.UTF_8)
        val head = "HTTP/1.1 $status $reason\r\nContent-Type: application/json\r\nContent-Length: ${payload.size}\r\nConnection: close\r\n\r\n"
            .toByteArray(StandardCharsets.UTF_8)
        return head + payload
    }
}
