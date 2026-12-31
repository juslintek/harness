import CryptoKit
import Foundation
import Darwin

public enum DesktopAuthorization {
    private static let callbackPath = "/desktop/callback"
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    public static func validateIssuer(_ origin: String) throws -> URL {
        guard let url = URL(string: origin), let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.path(percentEncoded: true).isEmpty || url.path(percentEncoded: true) == "/", url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && url.host == "localhost") else {
            throw APIError.transport("Enter an HTTPS origin or HTTP on localhost without a path, credentials, query, or fragment.")
        }
        return url
    }

    static func randomValue() -> String {
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max) }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func isRandomValue(_ value: String) -> Bool {
        value.count == 43 && value.last.map { "AEIMQUYcgkosw048".contains($0) } == true && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func parseCallback(_ request: String, host: String, state: String) -> (accepted: Bool, code: String?) {
        guard request.utf8.count <= 8192 else { return (false, nil) }
        let lines = request.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ", omittingEmptySubsequences: false) ?? []
        guard first.count == 3, first[0] == "GET", first[2] == "HTTP/1.1",
              first[1].hasPrefix(callbackPath + "?") else { return (false, nil) }
        var seenHost = false
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return (false, nil) }
            let name = line[..<colon]
            let rawValue = line[line.index(after: colon)...]
            guard !name.isEmpty, name.allSatisfy(isHeaderName),
                  rawValue.allSatisfy({ $0 == "\t" || ($0 >= " " && $0 != "\u{7f}") }) else { return (false, nil) }
            let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if name.lowercased() == "host" {
                guard !seenHost, value == host else { return (false, nil) }
                seenHost = true
            }
            if ["content-length", "transfer-encoding"].contains(name.lowercased()) { return (false, nil) }
        }
        let pieces = first[1].dropFirst(callbackPath.count + 1).split(separator: "&", omittingEmptySubsequences: false)
        guard seenHost, pieces.count == 2, pieces.allSatisfy({ !$0.contains("%") && !$0.contains("+") }) else { return (false, nil) }
        let a = String(pieces[0]), b = String(pieces[1])
        let decision: String
        if a == "state=" + state { decision = b }
        else if b == "state=" + state { decision = a }
        else { return (false, nil) }
        if decision == "error=access_denied" { return (true, nil) }
        let code = decision.hasPrefix("code=") ? String(decision.dropFirst(5)) : ""
        return isRandomValue(code) ? (true, code) : (false, nil)
    }

    private static func isHeaderName(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "!#$%&'*+-.^`_|~".contains(character))
    }

    static func run(origin: String, purpose: String, sessionCookie: String?, openBrowser: @escaping @Sendable (URL) throws -> Void, validateSession: () throws -> Void, installLoginCookie: @escaping (String?) throws -> Void) async throws -> Bool {
        try Task.checkCancellation()
        let issuer = try validateIssuer(origin)
        let listener = try LoopbackListener()
        let authority = "127.0.0.1:\(listener.port)"
        let callback = "http://\(authority)\(callbackPath)"
        let state = randomValue()
        let verifier = randomValue()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let transportConfiguration = URLSessionConfiguration.ephemeral
        transportConfiguration.httpCookieStorage = nil
        transportConfiguration.httpShouldSetCookies = false
        let transport = URLSession(configuration: transportConfiguration, delegate: NoRedirect(), delegateQueue: nil)
        defer { transport.invalidateAndCancel(); listener.close() }

        struct CreateBody: Encodable { let purpose: String; let codeChallengeMethod: String; let codeChallenge: String; let state: String; let callbackUri: String }
        struct Created: Decodable { let requestId: String; let authorizationUrl: String; let expiresAt: Int64 }
        var create = URLRequest(url: issuer.appendingPathComponent("api/auth/desktop/requests"))
        create.httpMethod = "POST"
        create.timeoutInterval = 15
        create.setValue("application/json", forHTTPHeaderField: "Content-Type")
        create.setValue(origin, forHTTPHeaderField: "Origin")
        create.httpBody = try JSONEncoder().encode(CreateBody(purpose: purpose, codeChallengeMethod: "S256", codeChallenge: challenge, state: state, callbackUri: callback))
        if let sessionCookie { create.setValue("harness_session=\(sessionCookie)", forHTTPHeaderField: "Cookie") }
        let (createdData, createdResponse) = try await transport.data(for: create)
        try Task.checkCancellation()
        guard let createdHTTP = createdResponse as? HTTPURLResponse, createdHTTP.statusCode == 201 else { throw APIError.server(status: (createdResponse as? HTTPURLResponse)?.statusCode ?? 0, code: "desktop authorization request failed") }
        let created = try JSONDecoder().decode(Created.self, from: createdData)
        let expected = origin + "/#/desktop/authorize/\(created.requestId)"
        guard isRandomValue(created.requestId), created.authorizationUrl == expected,
              let authorizationURL = URL(string: expected), authorizationURL.scheme == issuer.scheme, authorizationURL.host == issuer.host, authorizationURL.port == issuer.port else {
            throw APIError.decoding("backend returned an invalid browser authorization URL")
        }
        try Task.checkCancellation()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard created.expiresAt > now else { throw APIError.transport("browser authorization expired") }
        let (remainingMilliseconds, overflow) = created.expiresAt.subtractingReportingOverflow(now)
        guard !overflow, remainingMilliseconds > 0 else { throw APIError.transport("browser authorization expired") }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(min(remainingMilliseconds, 300_000)))
        try openBrowser(authorizationURL)
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw APIError.transport("browser authorization expired") }
        let callbackResult = try await listener.receive(host: authority, state: state, deadline: deadline)
        guard callbackResult.accepted else { return false }
        guard let code = callbackResult.code else { return false }
        try Task.checkCancellation()
        try validateSession()
        struct RedeemBody: Encodable { let code: String; let codeVerifier: String; let state: String; let callbackUri: String }
        var redeem = URLRequest(url: issuer.appendingPathComponent("api/auth/desktop/redeem"))
        redeem.httpMethod = "POST"
        let redeemTime = ContinuousClock.now.duration(to: deadline)
        let redeemSeconds = Double(redeemTime.components.seconds) + Double(redeemTime.components.attoseconds) / 1_000_000_000_000_000_000
        guard redeemSeconds > 0 else { throw APIError.transport("browser authorization expired") }
        redeem.timeoutInterval = redeemSeconds
        redeem.setValue("application/json", forHTTPHeaderField: "Content-Type")
        redeem.setValue(origin, forHTTPHeaderField: "Origin")
        redeem.httpBody = try JSONEncoder().encode(RedeemBody(code: code, codeVerifier: verifier, state: state, callbackUri: callback))
        if let sessionCookie { redeem.setValue("harness_session=\(sessionCookie)", forHTTPHeaderField: "Cookie") }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw APIError.transport("browser authorization expired") }
        let (data, response) = try await data(for: redeem, session: transport, deadline: deadline)
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw APIError.transport("browser authorization expired") }
        try validateSession()
        struct Redeemed: Decodable { let ok: Bool }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], Set(object.keys) == ["ok"],
              let redeemed = try? JSONDecoder().decode(Redeemed.self, from: data), redeemed.ok else {
            throw APIError.server(status: (response as? HTTPURLResponse)?.statusCode ?? 0, code: "desktop authorization redemption failed")
        }
        if purpose == "login" {
            try Task.checkCancellation()
            guard let raw = http.value(forHTTPHeaderField: "Set-Cookie"),
                  let value = loginCookieValue(raw, secure: issuer.scheme == "https") else {
                throw APIError.decoding("backend returned an invalid native session cookie")
            }
            try installLoginCookie(value)
        }
        try Task.checkCancellation()
        return true
    }

    private static func loginCookieValue(_ header: String, secure: Bool) -> String? {
        let attributes = header.split(separator: ";", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let pair = attributes.first, pair.hasPrefix("harness_session="),
              attributes.dropFirst().allSatisfy({ !$0.isEmpty }),
              !attributes.dropFirst().contains(where: { $0.lowercased().hasPrefix("domain=") }),
              attributes.dropFirst().contains(where: { $0.lowercased() == "path=/" }),
              attributes.dropFirst().contains(where: { $0.lowercased() == "httponly" }),
              attributes.dropFirst().contains(where: { $0.lowercased() == "secure" }) == secure else { return nil }
        let value = String(pair.dropFirst("harness_session=".count))
        return isRandomValue(value) ? value : nil
    }

    private static func data(for request: URLRequest, session: URLSession, deadline: ContinuousClock.Instant) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await session.data(for: request) }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw APIError.transport("browser authorization expired")
            }
            defer { group.cancelAll() }
            guard let response = try await group.next() else { throw APIError.transport("browser authorization expired") }
            return response
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

final class LoopbackListener: @unchecked Sendable {
    private var descriptor: Int32
    let port: UInt16

    init() throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw APIError.transport("could not create callback listener") }
        let listenerFlags = fcntl(socketFD, F_GETFL, 0)
        guard listenerFlags >= 0, fcntl(socketFD, F_SETFL, listenerFlags | O_NONBLOCK) == 0 else {
            Darwin.close(socketFD)
            throw APIError.transport("could not configure callback listener")
        }
        var yes: Int32 = 1
        _ = setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(socketFD, 8) == 0 else { Darwin.close(socketFD); throw APIError.transport("could not bind callback listener") }
        var actual = sockaddr_in(); var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) } }
        guard got == 0 else { Darwin.close(socketFD); throw APIError.transport("could not inspect callback listener") }
        port = UInt16(bigEndian: actual.sin_port)
        descriptor = socketFD
        guard port >= 1024 else { Darwin.close(socketFD); throw APIError.transport("callback listener received an invalid port") }
    }

    func close() { if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 } }

    func receive(host: String, state: String, deadline: ContinuousClock.Instant) async throws -> (accepted: Bool, code: String?) {
        defer { close() }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let status = poll(&ready, 1, 50)
            guard status >= 0 else {
                if errno == EINTR { continue }
                throw APIError.transport("callback listener stopped")
            }
            guard status > 0 else { continue }
            guard ready.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0,
                  ready.revents & Int16(POLLIN) != 0 else {
                throw APIError.transport("callback listener stopped")
            }
            let client = Darwin.accept(descriptor, nil, nil)
            guard client >= 0 else {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                throw APIError.transport("callback listener stopped")
            }
            defer { Darwin.close(client) }
            var noSignal: Int32 = 1
            guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw APIError.transport("could not protect callback connection")
            }
            let flags = fcntl(client, F_GETFL, 0)
            guard flags >= 0, fcntl(client, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw APIError.transport("could not configure callback connection")
            }
            let requestDeadline = min(deadline, ContinuousClock.now.advanced(by: .seconds(2)))
            guard let raw = try await Self.readRequest(client, deadline: requestDeadline) else {
                Self.reply(client, accepted: false)
                continue
            }
            let parsed = DesktopAuthorization.parseCallback(raw, host: host, state: state)
            Self.reply(client, accepted: parsed.accepted)
            if parsed.accepted { return parsed }
        }
        throw APIError.transport("browser authorization expired")
    }

    private static func readRequest(_ fd: Int32, deadline: ContinuousClock.Instant) async throws -> String? {
        var bytes = [UInt8](repeating: 0, count: 8192)
        var count = 0
        while count < bytes.count && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let status = poll(&ready, 1, 50)
            guard status >= 0 else {
                if errno == EINTR { continue }
                return nil
            }
            guard status > 0 else { continue }
            guard ready.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { return nil }
            guard ready.revents & Int16(POLLIN) != 0 else { continue }
            let remaining = bytes.count - count
            let received = bytes.withUnsafeMutableBytes { buffer in
                recv(fd, buffer.baseAddress!.advanced(by: count), remaining, 0)
            }
            guard received > 0 else {
                if received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { continue }
                return nil
            }
            count += received
            if count >= 4 {
                for index in 0...(count - 4) where bytes[index...index + 3].elementsEqual([13, 10, 13, 10]) {
                    guard index + 4 == count else { return nil }
                    return String(decoding: bytes[..<index], as: UTF8.self)
                }
            }
        }
        return nil
    }

    private static func reply(_ fd: Int32, accepted: Bool) {
        let message = accepted ? "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\n\r\nReturn to Harness to continue." : "HTTP/1.1 400 Bad Request\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        _ = message.withCString { Darwin.send(fd, $0, strlen($0), 0) }
    }
}
