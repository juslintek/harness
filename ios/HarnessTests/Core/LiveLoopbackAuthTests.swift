import XCTest
import CryptoKit
import Security
@testable import Harness

private final class LoopbackAuthMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var stepUpDone = false
    nonisolated(unsafe) static var registeredSpki: String?

    static func reset() {
        lock.lock()
        stepUpDone = false
        registeredSpki = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        defer { Self.lock.unlock() }

        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let path = url.path
        let method = request.httpMethod ?? "GET"

        if path == "/api/auth/mobile/cloudflare/options" {
            guard let body = httpBody(),
                  let options = try? JSONDecoder().decode(MobileCloudflareOptionsRequest.self, from: body),
                  options.assertion == "test-assertion" else {
                respondWith(statusCode: 401, json: "{}")
                return
            }
            respondWith(statusCode: 200, json: #"{"challengeId":"cf","nonce":"nonce","rpOrigin":"https://cloud.test"}"#)
        } else if path == "/api/auth/mobile/cloudflare/verify" {
            guard let body = httpBody(),
                  let verify = try? JSONDecoder().decode(MobileCloudflareVerifyRequest.self, from: body),
                  DeviceKeySigner.verify(publicKeySpkiBase64Url: verify.publicKeySpki, signatureBase64Url: verify.signature, canonicalAscii: "harness-mobile-pair-v1|https://cloud.test|cf|nonce") else {
                respondWith(statusCode: 400, json: "{}")
                return
            }
            respondWith(statusCode: 200, json: #"{"token":"hmob_cloud","deviceId":"cloud","user":{"id":"usr_alice_001","email":"alice@example.com","name":"Alice Cooper","instanceAdmin":true,"createdAt":1700000000000}}"#)
        } else if path.contains("/api/auth/mobile/pair/options") {
            respondWith(statusCode: 200, json: "{\"challengeId\":\"ch_pair_1\",\"nonce\":\"nonce_pair_1\",\"rpOrigin\":\"http://localhost:4100\"}")
        } else if path.contains("/api/auth/mobile/pair/verify") {
            if let bodyData = httpBody(),
               let verifyReq = try? JSONDecoder().decode(MobilePairVerifyRequest.self, from: bodyData) {
                Self.registeredSpki = verifyReq.publicKeySpki
                let canonical = "harness-mobile-pair-v1|http://localhost:4100|ch_pair_1|nonce_pair_1"
                let valid = DeviceKeySigner.verify(publicKeySpkiBase64Url: verifyReq.publicKeySpki, signatureBase64Url: verifyReq.signature, canonicalAscii: canonical)
                if valid {
                    respondWith(statusCode: 200, json: "{\"token\":\"hmob_test_token_123\",\"deviceId\":\"dev_pair_001\",\"user\":{\"id\":\"usr_alice_001\",\"email\":\"alice@example.com\",\"name\":\"Alice Cooper\",\"instanceAdmin\":true,\"createdAt\":1700000000000}}")
                    return
                }
            }
            respondWith(statusCode: 400, json: "{\"error\":\"invalid_signature\"}")
        } else if path.contains("/api/auth/mobile/enroll/") && path.contains("/options") {
            respondWith(statusCode: 200, json: "{\"challengeId\":\"ch_enroll_1\",\"nonce\":\"nonce_enroll_1\",\"userId\":\"usr_alice_001\",\"rpOrigin\":\"http://localhost:4100\"}")
        } else if path.contains("/api/auth/mobile/enroll/") && path.contains("/verify") {
            if let bodyData = httpBody(),
               let enrollReq = try? JSONDecoder().decode(MobileEnrollVerifyRequest.self, from: bodyData) {
                Self.registeredSpki = enrollReq.publicKeySpki
                let canonical = "harness-mobile-enroll-v1|http://localhost:4100|ch_enroll_1|nonce_enroll_1"
                let valid = DeviceKeySigner.verify(publicKeySpkiBase64Url: enrollReq.publicKeySpki, signatureBase64Url: enrollReq.signature, canonicalAscii: canonical)
                if valid {
                    respondWith(statusCode: 200, json: "{\"token\":\"hmob_enroll_token_123\",\"deviceId\":\"dev_enroll_001\",\"user\":{\"id\":\"usr_alice_001\",\"email\":\"alice@example.com\",\"name\":\"Alice Cooper\",\"instanceAdmin\":true,\"createdAt\":1700000000000},\"recoveryCodes\":[\"rec_1\",\"rec_2\"]}")
                    return
                }
            }
            respondWith(statusCode: 400, json: "{\"error\":\"invalid_signature\"}")
        } else if path.contains("/api/auth/me") {
            guard url.host != "expired.test", let auth = request.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("Bearer hmob_") else {
                respondWith(statusCode: 401, json: "{}")
                return
            }
            if auth == "Bearer hmob_offline" {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            respondWith(statusCode: 200, json: "{\"user\":{\"id\":\"usr_alice_001\",\"email\":\"alice@example.com\",\"name\":\"Alice Cooper\",\"instanceAdmin\":true,\"createdAt\":1700000000000},\"session\":{\"id\":\"ses_alice_001\",\"method\":\"mobile\",\"stepUpAt\":1700000000000,\"stepUpFresh\":true},\"orgs\":[{\"id\":\"org_alice_001\",\"slug\":\"alice\",\"name\":\"Alice\",\"personal\":true,\"createdAt\":1700000000000,\"role\":\"admin\"}],\"devices\":[{\"id\":\"dev_pair_001\",\"name\":\"Alice iPhone\",\"platform\":\"ios\",\"createdAt\":1700000000000,\"lastUsedAt\":1700000000000,\"current\":true}]}")
        } else if path.contains("/api/auth/mobile/step-up/options") {
            respondWith(statusCode: 200, json: "{\"challengeId\":\"ch_stepup_1\",\"nonce\":\"nonce_stepup_1\",\"expiresAt\":1700001000}")
        } else if path.contains("/api/auth/mobile/step-up/verify") {
            if let bodyData = httpBody(),
               let stepUpReq = try? JSONDecoder().decode(MobileStepUpVerifyRequest.self, from: bodyData),
               let spki = Self.registeredSpki {
                let canonical = "harness-mobile-stepup-v1|http://localhost:4100|ses_alice_001|ch_stepup_1|nonce_stepup_1"
                let valid = DeviceKeySigner.verify(publicKeySpkiBase64Url: spki, signatureBase64Url: stepUpReq.signature, canonicalAscii: canonical)
                if valid {
                    Self.stepUpDone = true
                    respondWith(statusCode: 200, json: "{\"ok\":true,\"stepUpAt\":1700000000}")
                    return
                }
            }
            respondWith(statusCode: 400, json: "{\"error\":\"invalid_signature\"}")
        } else if path == "/api/halt" && method == "GET" {
            respondWith(statusCode: 200, json: url.host == "halted.test" ? #"{"halted":true}"# : #"{"halted":false}"#)
        } else if path.contains("/api/halt") && method == "POST" {
            respondWith(statusCode: Self.stepUpDone ? 200 : 403, json: Self.stepUpDone ? "{\"halted\":true}" : "{\"error\":\"step_up_required\"}")
        } else {
            respondWith(statusCode: 404, json: "{}")
        }
    }

    private func httpBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 { data.append(buffer, count: read) } else { break }
        }
        return data
    }

    private func respondWith(statusCode: Int, json: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: json.data(using: .utf8)!)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class LiveLoopbackAuthTests: XCTestCase {
    override func setUp() {
        super.setUp()
        LoopbackAuthMockURLProtocol.reset()
    }

    func testKeychainReadOnlyTreatsMissingItemAsAbsent() throws {
        XCTAssertNil(try KeychainTokenStore.readData(status: errSecItemNotFound, value: nil))
        XCTAssertThrowsError(try KeychainTokenStore.readData(status: errSecInteractionNotAllowed, value: nil)) {
            XCTAssertEqual(($0 as NSError).code, Int(errSecInteractionNotAllowed))
        }
        XCTAssertThrowsError(try KeychainTokenStore.readData(status: errSecSuccess, value: nil)) {
            XCTAssertEqual(($0 as NSError).code, Int(errSecDecode))
        }
    }

    func testDeviceKeyPersistsAndUnreadableKeyIsNeverReplaced() throws {
        let keychain = KeychainTokenStore(service: UUID().uuidString)
        defer { keychain.clearAll() }
        let first = try DeviceKeySigner.makeDefault(keychain: keychain, forceSoftware: true)
        let second = try DeviceKeySigner.makeDefault(keychain: keychain, forceSoftware: true)
        XCTAssertEqual(first.publicKeySpkiBase64Url, second.publicKeySpkiBase64Url)
        let invalid = Data([1, 2, 3])
        try keychain.saveKeyData(invalid, tag: "invalid")
        XCTAssertThrowsError(try DeviceKeySigner.makeDefault(keychain: keychain, tag: "invalid", forceSoftware: true))
        XCTAssertEqual(try keychain.getKeyData(tag: "invalid"), invalid)
    }

    @MainActor
    func testPairEnrollCloudflareAndRestoreSelectedSession() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoopbackAuthMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let suiteName = UUID().uuidString
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let registry = InstanceRegistry(userDefaults: suite)
        let keychain = KeychainTokenStore(service: suiteName)
        defer {
            keychain.clearAll()
            suite.removePersistentDomain(forName: suiteName)
        }
        let signer = DeviceKeySigner(softwareKey: P256.Signing.PrivateKey())
        let store = AppSessionStore(registry: registry, keychain: keychain, signer: signer, session: session)
        store.showPairing()
        do {
            try await store.pair(origin: "https://expired.test", code: "expired")
            XCTFail("An expired session must not finish pairing")
        } catch HarnessAPIError.unauthorized {
            XCTAssertTrue(store.isPairingSheetPresented)
            XCTAssertTrue(store.instances.isEmpty)
        }
        let rejectedCodes = try await store.enroll(origin: "https://expired.test", code: "aaaa-bbbb-cccc-dddd", email: "alice@example.com", name: "Alice")
        XCTAssertEqual(rejectedCodes.recoveryCodes, ["rec_1", "rec_2"])
        XCTAssertTrue(rejectedCodes.sessionError?.contains("could not save the session") == true)
        XCTAssertTrue(store.isPairingSheetPresented)
        XCTAssertTrue(store.instances.isEmpty)
        try await store.pair(origin: "http://localhost:4100", code: "opaque_pair_code")
        XCTAssertEqual(store.activeInstance?.sessionId, "ses_alice_001")
        XCTAssertEqual(store.activeInstance?.selectedOrgSlug, "alice")
        let codes = try await store.enroll(origin: "https://new.test", code: "aaaa-bbbb-cccc-dddd", email: "alice@example.com", name: "Alice")
        XCTAssertEqual(codes.recoveryCodes, ["rec_1", "rec_2"])
        XCTAssertNil(codes.sessionError)
        let enrolled = try XCTUnwrap(store.activeInstanceId)
        try await store.signInWithCloudflare(origin: "https://cloud.test", assertion: "test-assertion")
        XCTAssertEqual(store.currentAPIClient()?.tokenProvider(), "hmob_cloud")
        store.switchInstance(to: enrolled)
        let restored = AppSessionStore(registry: registry, keychain: keychain, signer: signer, session: session)
        XCTAssertEqual(restored.activeInstanceId, enrolled)
        XCTAssertEqual(restored.currentAPIClient()?.tokenProvider(), "hmob_enroll_token_123")
        try keychain.saveToken("hmob_offline", for: enrolled)
        await restored.refreshActiveSession()
        XCTAssertEqual(restored.activeInstanceId, enrolled)
        XCTAssertEqual(keychain.getToken(for: enrolled), "hmob_offline")
        try keychain.saveToken("expired", for: enrolled)
        await restored.refreshActiveSession()
        XCTAssertNil(keychain.getToken(for: enrolled))
        XCTAssertFalse(restored.instances.contains { $0.id == enrolled })
        XCTAssertEqual(restored.instances.count, 2)
    }

    @MainActor
    func testRejectedPairingRestoresSelectedInstanceAndItsHaltState() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoopbackAuthMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let suiteName = UUID().uuidString
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let registry = InstanceRegistry(userDefaults: suite)
        let keychain = KeychainTokenStore(service: suiteName)
        defer {
            keychain.clearAll()
            suite.removePersistentDomain(forName: suiteName)
        }
        let signer = DeviceKeySigner(softwareKey: P256.Signing.PrivateKey())
        let store = AppSessionStore(registry: registry, keychain: keychain, signer: signer, session: session)
        try await store.pair(origin: "https://running.test", code: "first")
        let running = try XCTUnwrap(store.activeInstanceId)
        XCTAssertFalse(store.isHalted)
        try await store.pair(origin: "https://halted.test", code: "second")
        let halted = try XCTUnwrap(store.activeInstanceId)
        XCTAssertTrue(store.isHalted)
        store.switchInstance(to: running)
        XCTAssertFalse(store.isHalted)
        store.switchInstance(to: halted)
        XCTAssertTrue(store.isHalted)
        do {
            try await store.pair(origin: "https://expired.test", code: "expired")
            XCTFail("An expired session must not finish pairing")
        } catch HarnessAPIError.unauthorized {
            XCTAssertEqual(store.activeInstanceId, halted)
            XCTAssertEqual(registry.activeInstanceId, halted)
            XCTAssertTrue(store.isHalted)
            XCTAssertEqual(registry.loadInstances().map(\.id), [running, halted])
        }
        let restored = AppSessionStore(registry: registry, keychain: keychain, signer: signer, session: session)
        await restored.refreshActiveSession()
        XCTAssertTrue(restored.isHalted)
    }

    @MainActor
    func testRetryReplacesOnlyOlderSessionAndUpdatesExistingClients() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoopbackAuthMockURLProtocol.self]
        let session = URLSession(configuration: config)
        let suiteName = UUID().uuidString
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let registry = InstanceRegistry(userDefaults: suite)
        let keychain = KeychainTokenStore(service: suiteName)
        defer {
            keychain.clearAll()
            suite.removePersistentDomain(forName: suiteName)
        }
        let signer = DeviceKeySigner(softwareKey: P256.Signing.PrivateKey())
        let store = AppSessionStore(registry: registry, keychain: keychain, signer: signer, session: session)
        try await store.pair(origin: "http://localhost:4100", code: "first")
        let older = try XCTUnwrap(store.activeInstance)
        let oldClient = store.apiClient(for: older)
        let pending = InstanceRecord(id: "retry", origin: "http://LOCALHOST:4100/", deviceId: "new", user: older.user, orgs: [], selectedOrgSlug: "")
        registry.addOrUpdateInstance(pending)
        registry.activeInstanceId = pending.id
        try keychain.saveToken("hmob_offline", for: pending.id)
        let restored = AppSessionStore(registry: registry, keychain: keychain, signer: signer, session: session)
        let client = try XCTUnwrap(restored.currentAPIClient())
        await restored.refreshActiveSession()
        XCTAssertEqual(registry.loadInstances().count, 2)
        XCTAssertNotNil(keychain.getToken(for: older.id))
        XCTAssertNil(client.sessionIdProvider())
        restored.switchInstance(to: older.id)
        await restored.refreshActiveSession()
        XCTAssertEqual(registry.loadInstances().count, 2)
        XCTAssertNotNil(keychain.getToken(for: pending.id))
        restored.switchInstance(to: pending.id)
        try keychain.saveToken("hmob_online", for: pending.id)
        await restored.refreshActiveSession()
        XCTAssertEqual(registry.loadInstances().map(\.id), [pending.id])
        XCTAssertNil(keychain.getToken(for: older.id))
        XCTAssertNil(oldClient.sessionIdProvider())
        XCTAssertEqual(client.sessionIdProvider(), "ses_alice_001")
    }

    func testPairingAndHaltStepUpFlow() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoopbackAuthMockURLProtocol.self]
        let session = URLSession(configuration: config)

        let testUserDefaults = UserDefaults(suiteName: "LiveLoopbackAuthTests")!
        testUserDefaults.removePersistentDomain(forName: "LiveLoopbackAuthTests")
        let registry = InstanceRegistry(userDefaults: testUserDefaults)
        let keychain = KeychainTokenStore(service: "dev.harness.mobile.test.\(UUID().uuidString)")
        keychain.clearAll()

        let signer = DeviceKeySigner(softwareKey: P256.Signing.PrivateKey())
        let store = AppSessionStore(registry: registry, keychain: keychain, signer: signer)

        let origin = "http://localhost:4100"
        let client = HarnessAPIClient(origin: origin, tokenProvider: { keychain.getToken(for: store.activeInstanceId ?? "") }, sessionIdProvider: { "" }, signer: signer, session: session)

        let optRes = try await client.postPairOptions(MobilePairOptionsRequest(code: "pair_123456", deviceName: "iPhone 17 Pro"))
        let canonical = "harness-mobile-pair-v1|\(optRes.rpOrigin)|\(optRes.challengeId)|\(optRes.nonce)"
        let signature = try await signer.sign(canonicalAscii: canonical)

        let verifyReq = MobilePairVerifyRequest(challengeId: optRes.challengeId, code: "pair_123456", deviceName: "iPhone 17 Pro", publicKeySpki: signer.publicKeySpkiBase64Url, signature: signature)
        let verifyRes = try await client.postPairVerify(verifyReq)

        XCTAssertEqual(verifyRes.user.name, "Alice Cooper")
        XCTAssertEqual(verifyRes.token, "hmob_test_token_123")

        let instanceId = UUID().uuidString
        try keychain.saveToken(verifyRes.token, for: instanceId)

        let authedClient = HarnessAPIClient(origin: origin, tokenProvider: { verifyRes.token }, sessionIdProvider: { "" }, signer: signer, session: session)
        let me = try await authedClient.getMe()

        let record = InstanceRecord(id: instanceId, origin: origin, deviceId: verifyRes.deviceId, user: me.user, orgs: me.orgs, selectedOrgSlug: me.orgs.first?.slug ?? "alice")
        registry.addOrUpdateInstance(record)
        store.instances = registry.loadInstances()
        store.activeInstanceId = record.id

        XCTAssertEqual(store.instances.count, 1)
        XCTAssertEqual(store.activeInstance?.user.name, "Alice Cooper")
        XCTAssertTrue(store.isInstanceAdmin)

        let haltRes = try await authedClient.postHalt(HaltRequest(halted: true))
        XCTAssertTrue(haltRes.halted)
        XCTAssertTrue(LoopbackAuthMockURLProtocol.stepUpDone)
    }

    func testEnrollAndMeFlow() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoopbackAuthMockURLProtocol.self]
        let session = URLSession(configuration: config)

        let signer = DeviceKeySigner(softwareKey: P256.Signing.PrivateKey())
        let client = HarnessAPIClient(origin: "http://localhost:4100", tokenProvider: { nil }, sessionIdProvider: { "" }, signer: signer, session: session)

        let optReq = MobileEnrollOptionsRequest(email: "alice@example.com", name: "Alice Cooper", deviceName: "iPhone 17 Pro")
        let optRes = try await client.postEnrollOptions(code: "enroll_code_1", optReq)

        let canonical = "harness-mobile-enroll-v1|\(optRes.rpOrigin)|\(optRes.challengeId)|\(optRes.nonce)"
        let signature = try await signer.sign(canonicalAscii: canonical)

        let verifyReq = MobileEnrollVerifyRequest(challengeId: optRes.challengeId, userId: optRes.userId, deviceName: "iPhone 17 Pro", publicKeySpki: signer.publicKeySpkiBase64Url, signature: signature)
        let verifyRes = try await client.postEnrollVerify(code: "enroll_code_1", verifyReq)

        XCTAssertEqual(verifyRes.token, "hmob_enroll_token_123")
        XCTAssertEqual(verifyRes.recoveryCodes.count, 2)

        let authedClient = HarnessAPIClient(origin: "http://localhost:4100", tokenProvider: { verifyRes.token }, sessionIdProvider: { "" }, signer: signer, session: session)
        let me = try await authedClient.getMe()
        XCTAssertEqual(me.user.email, "alice@example.com")
    }
}
