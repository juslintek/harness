import Foundation
import Network
import SQLite3

public struct LocalHubTask: Codable, Sendable, Equatable {
    public let id: String
    public let orgId: String
    public let projectId: String
    public let number: Int
    public let title: String
    public let description: String
    public var status: String
    public let createdAt: Int
    public var updatedAt: Int
}

public struct LocalHubMessage: Codable, Sendable, Equatable {
    public let id: String
    public let channelId: String
    public let authorId: String
    public let body: String
    public let createdAt: Int
}

public final class LocalHarnessServer: @unchecked Sendable {
    public private(set) var port: UInt16 = 0
    public let instanceId: String
    public var origin: String { "http://127.0.0.1:\(port)" }

    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "dev.harness.ios.localserver")
    private var listener: NWListener?
    private let lock = NSLock()
    private var db: OpaquePointer?

    private var tokens: [String: String] = [:]
    private var pairCodes: [String: String] = [:]
    private var challenges: [String: String] = [:]
    private var nextTaskNumber = 1

    public init(port: UInt16 = 4100, instanceId: String = UUID().uuidString) {
        self.requestedPort = port
        self.instanceId = instanceId
        openInMemoryDb()
    }

    deinit {
        stop()
        lock.lock()
        if let db { sqlite3_close(db) }
        db = nil
        lock.unlock()
    }

    private func openInMemoryDb() {
        var handle: OpaquePointer?
        if sqlite3_open(":memory:", &handle) == SQLITE_OK {
            sqlite3_exec(handle, "CREATE TABLE IF NOT EXISTS tasks (id TEXT PRIMARY KEY, org_id TEXT, project_id TEXT, number INTEGER, title TEXT, description TEXT, status TEXT, created_at INTEGER, updated_at INTEGER);", nil, nil, nil)
            sqlite3_exec(handle, "CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, channel_id TEXT, author_id TEXT, body TEXT, created_at INTEGER);", nil, nil, nil)
            db = handle
        }
    }

    private final class StartBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UInt16, Error>?

        init(_ continuation: CheckedContinuation<UInt16, Error>) {
            self.continuation = continuation
        }

        func resolve(_ result: Result<UInt16, Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: result)
        }
    }

    public func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = requestedPort == 0 ? .any : (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        let listener = try NWListener(using: params, on: nwPort)
        self.listener = listener

        return try await withCheckedThrowingContinuation { continuation in
            let box = StartBox(continuation)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let bound = listener.port?.rawValue ?? self.requestedPort
                    self.port = bound
                    box.resolve(.success(bound))
                case .failed(let err):
                    box.resolve(.failure(err))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    public func createPairCodeForAdmin() -> String {
        let code = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        lock.lock()
        pairCodes[code] = "u_ios_admin"
        lock.unlock()
        return code
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var current = buffer
            if let data { current.append(data) }
            if let headerRange = current.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = current[..<headerRange.lowerBound]
                let headerStr = String(decoding: headerData, as: UTF8.self)
                let contentLength = self.parseContentLength(headerStr)
                let bodyStart = headerRange.upperBound
                let available = current.count - bodyStart
                if available >= contentLength || isComplete {
                    let bodyEnd = min(current.count, bodyStart + contentLength)
                    let bodyData = current[bodyStart..<bodyEnd]
                    let response = self.routeRaw(headerStr: headerStr, bodyData: Data(bodyData))
                    connection.send(content: response, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receiveRequest(connection, buffer: current)
        }
    }

    private func parseContentLength(_ header: String) -> Int {
        for line in header.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        return 0
    }

    private func routeRaw(headerStr: String, bodyData: Data) -> Data {
        let lines = headerStr.split(separator: "\r\n").map(String.init)
        guard let first = lines.first else { return httpResponse(status: 400, json: ["error": "bad_request"]) }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return httpResponse(status: 400, json: ["error": "bad_request"]) }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 {
                headers[kv[0].trimmingCharacters(in: .whitespaces).lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
            }
        }
        let bodyObj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] ?? [:]

        if method == "GET" && path == "/api/health" {
            return httpResponse(status: 200, json: ["ok": true, "instanceId": instanceId, "version": "1.0.0-ios"])
        }
        if method == "GET" && path == "/api/onboarding/status" {
            return httpResponse(status: 200, json: [
                "initialized": true,
                "hasUsers": true,
                "instanceId": instanceId,
                "version": "1.0.0-ios",
                "platform": "ios",
                "origin": origin,
                "tunnel": ["running": NSNull(), "origin": NSNull()],
                "cloudflareAccessEnabled": false,
                "oidcProviderCount": 0,
            ])
        }
        if method == "POST" && path == "/api/auth/mobile/pair/options" {
            let code = bodyObj["code"] as? String ?? ""
            lock.lock()
            let userId = pairCodes.removeValue(forKey: code)
            lock.unlock()
            guard let userId else { return httpResponse(status: 400, json: ["error": "invalid_code"]) }
            let challengeId = "ch_\(UUID().uuidString)"
            lock.lock()
            challenges[challengeId] = userId
            lock.unlock()
            return httpResponse(status: 200, json: ["challengeId": challengeId, "nonce": UUID().uuidString, "rpOrigin": origin])
        }
        if method == "POST" && path == "/api/auth/mobile/pair/verify" {
            let challengeId = bodyObj["challengeId"] as? String ?? ""
            lock.lock()
            let userId = challenges.removeValue(forKey: challengeId)
            let token = "hmob_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))"
            if let userId { tokens[token] = userId }
            lock.unlock()
            guard let userId else { return httpResponse(status: 400, json: ["error": "invalid_challenge"]) }
            return httpResponse(status: 200, json: [
                "token": token,
                "deviceId": "dev_\(UUID().uuidString)",
                "user": ["id": userId, "email": "admin@ios.local", "name": "iOS Hub Admin", "instanceAdmin": true, "createdAt": 1]
            ])
        }

        let auth = headers["authorization"] ?? ""
        let bearer = auth.hasPrefix("Bearer ") ? String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""
        lock.lock()
        let actorId = tokens[bearer]
        lock.unlock()
        guard let actorId else { return httpResponse(status: 401, json: ["error": "unauthorized"]) }

        return routeAuthed(method: method, path: path, bodyObj: bodyObj, actorId: actorId)
    }

    private func routeAuthed(method: String, path: String, bodyObj: [String: Any], actorId: String) -> Data {
        if method == "GET" && path == "/api/auth/me" {
            return httpResponse(status: 200, json: [
                "user": ["id": actorId, "email": "admin@ios.local", "name": "iOS Hub Admin", "instanceAdmin": true, "createdAt": 1],
                "session": ["id": "sess_ios", "method": "mobile", "stepUpAt": Int(Date().timeIntervalSince1970 * 1000), "stepUpFresh": true],
                "orgs": [["id": "org_default", "slug": "default", "name": "iOS Hub", "role": "owner"]]
            ])
        }
        if method == "POST" && path == "/api/auth/mobile/pair/start" {
            let code = createPairCodeForAdmin()
            let encoded = origin.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? origin
            return httpResponse(status: 201, json: [
                "code": code,
                "expiresAt": Int(Date().timeIntervalSince1970 * 1000) + 300_000,
                "uri": "harness://pair?origin=\(encoded)&code=\(code)"
            ])
        }
        if method == "POST" && path.hasPrefix("/api/projects/") && path.hasSuffix("/tasks") {
            let pid = String(path.dropFirst("/api/projects/".count).dropLast("/tasks".count))
            let title = bodyObj["title"] as? String ?? "Task"
            let desc = bodyObj["description"] as? String ?? ""
            let task = insertTask(projectId: pid, title: title, description: desc)
            return httpResponse(status: 201, encodable: task)
        }
        if method == "GET" && path.hasPrefix("/api/projects/") && path.hasSuffix("/tasks") {
            let pid = String(path.dropFirst("/api/projects/".count).dropLast("/tasks".count))
            return httpResponse(status: 200, encodable: fetchTasks(projectId: pid))
        }
        if method == "POST" && path.hasPrefix("/api/channels/") && path.hasSuffix("/messages") {
            let cid = String(path.dropFirst("/api/channels/".count).dropLast("/messages".count))
            let body = bodyObj["body"] as? String ?? ""
            let msg = insertMessage(channelId: cid, authorId: actorId, body: body)
            return httpResponse(status: 201, encodable: msg)
        }
        if method == "GET" && path.hasPrefix("/api/channels/") && path.hasSuffix("/messages") {
            let cid = String(path.dropFirst("/api/channels/".count).dropLast("/messages".count))
            return httpResponse(status: 200, encodable: fetchMessages(channelId: cid))
        }
        return httpResponse(status: 404, json: ["error": "not_found"])
    }

    private func insertTask(projectId: String, title: String, description: String) -> LocalHubTask {
        lock.lock()
        defer { lock.unlock() }
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let task = LocalHubTask(
            id: "t_\(UUID().uuidString)",
            orgId: "org_default",
            projectId: projectId,
            number: nextTaskNumber,
            title: title,
            description: description,
            status: "todo",
            createdAt: now,
            updatedAt: now
        )
        nextTaskNumber += 1
        var stmt: OpaquePointer?
        if let db, sqlite3_prepare_v2(db, "INSERT INTO tasks VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, task.id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, task.orgId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 3, task.projectId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int(stmt, 4, Int32(task.number))
            sqlite3_bind_text(stmt, 5, task.title, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 6, task.description, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 7, task.status, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(stmt, 8, Int64(task.createdAt))
            sqlite3_bind_int64(stmt, 9, Int64(task.updatedAt))
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return task
    }

    private func fetchTasks(projectId: String) -> [LocalHubTask] {
        lock.lock()
        defer { lock.unlock() }
        var out: [LocalHubTask] = []
        var stmt: OpaquePointer?
        if let db, sqlite3_prepare_v2(db, "SELECT id, org_id, project_id, number, title, description, status, created_at, updated_at FROM tasks WHERE project_id = ? ORDER BY number ASC;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, projectId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(LocalHubTask(
                    id: String(cString: sqlite3_column_text(stmt, 0)),
                    orgId: String(cString: sqlite3_column_text(stmt, 1)),
                    projectId: String(cString: sqlite3_column_text(stmt, 2)),
                    number: Int(sqlite3_column_int(stmt, 3)),
                    title: String(cString: sqlite3_column_text(stmt, 4)),
                    description: String(cString: sqlite3_column_text(stmt, 5)),
                    status: String(cString: sqlite3_column_text(stmt, 6)),
                    createdAt: Int(sqlite3_column_int64(stmt, 7)),
                    updatedAt: Int(sqlite3_column_int64(stmt, 8))
                ))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    private func insertMessage(channelId: String, authorId: String, body: String) -> LocalHubMessage {
        lock.lock()
        defer { lock.unlock() }
        let msg = LocalHubMessage(
            id: "m_\(UUID().uuidString)",
            channelId: channelId,
            authorId: authorId,
            body: body,
            createdAt: Int(Date().timeIntervalSince1970 * 1000)
        )
        var stmt: OpaquePointer?
        if let db, sqlite3_prepare_v2(db, "INSERT INTO messages VALUES (?, ?, ?, ?, ?);", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, msg.id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, msg.channelId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 3, msg.authorId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 4, msg.body, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(stmt, 5, Int64(msg.createdAt))
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return msg
    }

    private func fetchMessages(channelId: String) -> [LocalHubMessage] {
        lock.lock()
        defer { lock.unlock() }
        var out: [LocalHubMessage] = []
        var stmt: OpaquePointer?
        if let db, sqlite3_prepare_v2(db, "SELECT id, channel_id, author_id, body, created_at FROM messages WHERE channel_id = ? ORDER BY created_at ASC;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, channelId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(LocalHubMessage(
                    id: String(cString: sqlite3_column_text(stmt, 0)),
                    channelId: String(cString: sqlite3_column_text(stmt, 1)),
                    authorId: String(cString: sqlite3_column_text(stmt, 2)),
                    body: String(cString: sqlite3_column_text(stmt, 3)),
                    createdAt: Int(sqlite3_column_int64(stmt, 4))
                ))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    private func httpResponse(status: Int, json: [String: Any]) -> Data {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        return frameHttp(status: status, body: data)
    }

    private func httpResponse<T: Encodable>(status: Int, encodable: T) -> Data {
        let data = (try? JSONEncoder().encode(encodable)) ?? Data("{}".utf8)
        return frameHttp(status: status, body: data)
    }

    private func frameHttp(status: Int, body: Data) -> Data {
        let reason = switch status {
        case 200: "OK"
        case 201: "Created"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        default: "Internal Server Error"
        }
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}
