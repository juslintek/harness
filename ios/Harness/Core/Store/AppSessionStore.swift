import Foundation
import Observation

public enum AppTab: String, CaseIterable, Identifiable, Sendable {
    case approvals
    case board
    case runs
    case chat
    case workspace

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .approvals: return "Approvals"
        case .board: return "Board"
        case .runs: return "Runs"
        case .chat: return "Chat"
        case .workspace: return "Workspace"
        }
    }

    public var icon: String {
        switch self {
        case .approvals: return "checkmark.shield"
        case .board: return "square.grid.2x2"
        case .runs: return "play.circle"
        case .chat: return "bubble.left.and.bubble.right"
        case .workspace: return "folder"
        }
    }
}

@Observable
public final class AppSessionStore: @unchecked Sendable {
    public var instances: [InstanceRecord] = []
    public var activeInstanceId: String? {
        didSet {
            guard oldValue != activeInstanceId else { return }
            registry.activeInstanceId = activeInstanceId
            pendingDeepLink = nil
            pendingGuardDecision = nil
            isHaltSheetPresented = false
        }
    }
    public var selectedTab: AppTab = .approvals
    public var pendingDeepLink: URL?
    public var pendingGuardDecision: (approvalId: String, decision: String)?
    private var haltedByInstance: [String: Bool] = [:]
    public var isHalted: Bool {
        guard let activeInstanceId else { return false }
        return haltedByInstance[activeInstanceId] ?? false
    }
    public var isPairingSheetPresented: Bool = false
    public var isOnboardingSheetPresented: Bool = false
    public var isHaltSheetPresented: Bool = false
    public var errorMessage: String?

    public let registry: InstanceRegistry
    public let keychain: KeychainTokenStore
    public let signer: DeviceKeySigning?
    @ObservationIgnored private var refreshingInstanceId: String?
    private let session: URLSession

    public var activeInstance: InstanceRecord? {
        guard let activeInstanceId else { return instances.first }
        return instances.first(where: { $0.id == activeInstanceId }) ?? instances.first
    }

    public var isInstanceAdmin: Bool {
        activeInstance?.user.instanceAdmin ?? false
    }

    public var currentOrgRole: String {
        guard let active = activeInstance else { return "viewer" }
        let current = active.orgs.first(where: { $0.slug == active.selectedOrgSlug })
        return current?.role ?? "viewer"
    }

    public init(
        registry: InstanceRegistry = .shared,
        keychain: KeychainTokenStore = .shared,
        signer: DeviceKeySigning? = nil,
        session: URLSession = .shared
    ) {
        self.session = session
        self.registry = registry
        self.keychain = keychain
        self.signer = signer ?? (try? DeviceKeySigner.makeDefault(keychain: keychain))
        if ProcessInfo.processInfo.environment["HARNESS_RESET_STATE"] == "1" {
            registry.saveInstances([])
            registry.activeInstanceId = nil
        }
        self.instances = registry.loadInstances()
        self.activeInstanceId = instances.first(where: { $0.id == registry.activeInstanceId })?.id ?? instances.first?.id
        self.isOnboardingSheetPresented = instances.isEmpty && ProcessInfo.processInfo.environment["HARNESS_TEST_ORIGIN"] == nil
    }

    public func switchInstance(to id: String) {
        guard instances.contains(where: { $0.id == id }) else { return }
        activeInstanceId = id
    }

    public func selectOrg(slug: String) {
        guard let active = activeInstance,
              let idx = instances.firstIndex(where: { $0.id == active.id }) else { return }
        guard active.selectedOrgSlug != slug, active.orgs.contains(where: { $0.slug == slug }) else { return }
        pendingDeepLink = nil
        pendingGuardDecision = nil
        instances[idx].selectedOrgSlug = slug
        registry.saveInstances(instances)
    }

    public func apiClient(for instance: InstanceRecord) -> HarnessAPIClient {
        HarnessAPIClient(
            origin: instance.origin,
            tokenProvider: { [keychain] in keychain.getToken(for: instance.id) },
            sessionIdProvider: { [registry] in registry.loadInstances().first { $0.id == instance.id }?.sessionId },
            signer: signer,
            session: session
        )
    }

    public func currentAPIClient() -> HarnessAPIClient? {
        guard let active = activeInstance else { return nil }
        return apiClient(for: active)
    }

    public func handleDeepLink(url: URL, instanceOriginHint: String? = nil) -> Bool {
        guard let parsed = DeepLinkRouter.parse(url, instanceOriginHint: instanceOriginHint) else {
            return false
        }

        if case .pair = parsed.target {
            pendingGuardDecision = nil
            pendingDeepLink = url
            showPairing()
            return true
        }

        let origins = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .filter { $0.name == "origin" || $0.name == "instanceOrigin" }
            .map { $0.value ?? "" } ?? []
        let hints = origins + [instanceOriginHint].compactMap { $0 }
        if let origin = hints.first {
            let normalized = DeepLinkRouter.normalizeOrigin(origin)
            guard hints.allSatisfy({ DeepLinkRouter.normalizeOrigin($0) == normalized }),
                  let matched = uniqueInstance(for: normalized) else { return false }
            switchInstance(to: matched.id)
        }
        if case .chat(let slug?, _) = parsed.target {
            selectOrg(slug: slug)
        }
        pendingGuardDecision = nil
        pendingDeepLink = url
        if let tab = parsed.target.tab { selectedTab = tab }
        return true
    }

    private func uniqueInstance(for origin: String) -> InstanceRecord? {
        let matches = instances.filter { DeepLinkRouter.normalizeOrigin($0.origin) == origin }
        return matches.count == 1 ? matches.first : nil
    }

    public func showPairing() {
        isOnboardingSheetPresented = false
        isPairingSheetPresented = true
    }

    public func handlePushPayload(
        _ payload: PushNotificationPayload,
        guardAction: PushGuardAction? = nil
    ) -> Bool {
        if let deepLink = payload.deepLink {
            guard handleDeepLink(url: deepLink, instanceOriginHint: payload.instanceOrigin) else { return false }
            if let guardAction,
               let parsed = DeepLinkRouter.parse(deepLink, instanceOriginHint: payload.instanceOrigin),
               case .approval(let approvalId?) = parsed.target {
                pendingGuardDecision = (approvalId: approvalId, decision: guardAction.rawValue)
            }
            return true
        }
        guard payload.kind == "guard_approval" else { return false }
        if let origin = payload.instanceOrigin {
            guard let matched = uniqueInstance(for: DeepLinkRouter.normalizeOrigin(origin)) else { return false }
            switchInstance(to: matched.id)
        }
        pendingGuardDecision = nil
        pendingDeepLink = nil
        selectedTab = .approvals
        return true
    }

    @MainActor
    public func pair(
        origin: String,
        code: String,
        deviceName: String = "iPhone"
    ) async throws {
        guard let signer else { throw DeviceKeySignerError.keyGenerationFailed }
        let tempClient = HarnessAPIClient(
            origin: origin,
            tokenProvider: { nil },
            signer: signer,
            session: session
        )

        let optReq = MobilePairOptionsRequest(code: code, deviceName: deviceName)
        let optRes = try await tempClient.postPairOptions(optReq)

        let canonical = "harness-mobile-pair-v1|\(optRes.rpOrigin)|\(optRes.challengeId)|\(optRes.nonce)"
        let signature = try await signer.sign(canonicalAscii: canonical)

        let verifyReq = MobilePairVerifyRequest(
            challengeId: optRes.challengeId,
            code: code,
            deviceName: deviceName,
            publicKeySpki: signer.publicKeySpkiBase64Url,
            signature: signature
        )
        let verifyRes = try await tempClient.postPairVerify(verifyReq)

        try await saveSession(origin: tempClient.origin, token: verifyRes.token, deviceId: verifyRes.deviceId, user: verifyRes.user)
        isPairingSheetPresented = false
    }

    @MainActor
    public func enroll(origin: String, code: String, email: String, name: String, deviceName: String = "iPhone") async throws -> (recoveryCodes: [String], sessionError: String?) {
        guard let signer else { throw DeviceKeySignerError.keyGenerationFailed }
        let client = HarnessAPIClient(origin: origin, tokenProvider: { nil }, signer: signer, session: session)
        let options = try await client.postEnrollOptions(code: code, MobileEnrollOptionsRequest(email: email, name: name, deviceName: deviceName))
        let canonical = "harness-mobile-enroll-v1|\(options.rpOrigin)|\(options.challengeId)|\(options.nonce)"
        let signature = try await signer.sign(canonicalAscii: canonical)
        let verified = try await client.postEnrollVerify(code: code, MobileEnrollVerifyRequest(
            challengeId: options.challengeId,
            userId: options.userId,
            deviceName: deviceName,
            publicKeySpki: signer.publicKeySpkiBase64Url,
            signature: signature
        ))
        do {
            try await saveSession(origin: client.origin, token: verified.token, deviceId: verified.deviceId, user: verified.user)
        } catch {
            let failure = "Enrollment succeeded, but this device could not save the session. Save your recovery codes and pair again. \(error.localizedDescription)"
            return (verified.recoveryCodes, failure)
        }
        return (verified.recoveryCodes, nil)
    }

    @MainActor
    public func signInWithCloudflare(
        origin: String,
        assertion: String,
        deviceName: String = "iPhone"
    ) async throws {
        guard let signer else { throw DeviceKeySignerError.keyGenerationFailed }
        let tempClient = HarnessAPIClient(
            origin: origin,
            tokenProvider: { nil },
            signer: signer,
            session: session
        )
        let optRes = try await tempClient.postMobileCloudflareOptions(
            MobileCloudflareOptionsRequest(assertion: assertion, deviceName: deviceName)
        )
        let canonical = "harness-mobile-pair-v1|\(optRes.rpOrigin)|\(optRes.challengeId)|\(optRes.nonce)"
        let signature = try await signer.sign(canonicalAscii: canonical)
        let verifyRes = try await tempClient.postMobileCloudflareVerify(
            MobileCloudflareVerifyRequest(
                challengeId: optRes.challengeId,
                deviceName: deviceName,
                publicKeySpki: signer.publicKeySpkiBase64Url,
                signature: signature
            )
        )
        try await saveSession(origin: tempClient.origin, token: verifyRes.token, deviceId: verifyRes.deviceId, user: verifyRes.user)
        isPairingSheetPresented = false
    }

    @MainActor
    private func saveSession(origin: String, token: String, deviceId: String, user: User) async throws {
        let previous = instances.first {
            DeepLinkRouter.normalizeOrigin($0.origin) == DeepLinkRouter.normalizeOrigin(origin) && $0.user.id == user.id
        }
        let record = InstanceRecord(
            id: UUID().uuidString,
            origin: origin,
            deviceId: deviceId,
            user: user,
            orgs: [],
            selectedOrgSlug: previous?.selectedOrgSlug ?? ""
        )
        let previousSelection = activeInstanceId
        try keychain.saveToken(token, for: record.id)
        instances.append(record)
        registry.saveInstances(instances)
        activeInstanceId = record.id
        await refreshActiveSession(fallbackInstanceId: previousSelection)
        guard instances.contains(where: { $0.id == record.id }) else { throw HarnessAPIError.unauthorized }
    }

    @MainActor
    public func refreshActiveSession(fallbackInstanceId: String? = nil) async {
        guard let active = activeInstance, refreshingInstanceId != active.id else { return }
        refreshingInstanceId = active.id
        defer {
            if refreshingInstanceId == active.id { refreshingInstanceId = nil }
        }
        guard let token = keychain.getToken(for: active.id) else {
            errorMessage = "The saved session is unavailable. Unlock your device or pair again."
            showPairing()
            return
        }
        do {
            let client = HarnessAPIClient(origin: active.origin, tokenProvider: { token }, session: session)
            let me = try await client.getMe()
            guard !Task.isCancelled, activeInstanceId == active.id,
                  let index = instances.firstIndex(where: { $0.id == active.id }) else { return }
            guard me.user.id == active.user.id else { throw HarnessAPIError.unauthorized }
            var updated = instances[index]
            updated.user = me.user
            updated.sessionId = me.session.id
            updated.orgs = me.orgs
            if !me.orgs.contains(where: { $0.slug == updated.selectedOrgSlug }) {
                pendingGuardDecision = nil
                updated.selectedOrgSlug = me.orgs.first(where: { !$0.personal && $0.slug != "personal" })?.slug ?? me.orgs.first?.slug ?? "personal"
            }
            instances[index] = updated
            let origin = DeepLinkRouter.normalizeOrigin(updated.origin)
            let replaced = instances[..<index].filter {
                $0.user.id == updated.user.id && DeepLinkRouter.normalizeOrigin($0.origin) == origin
            }
            let replacedIds = Set(replaced.map(\.id))
            instances.removeAll { replacedIds.contains($0.id) }
            registry.saveInstances(instances)
            for id in replacedIds {
                haltedByInstance[id] = nil
                keychain.deleteToken(for: id)
            }
            errorMessage = nil
            if me.user.instanceAdmin {
                let priorState = haltedByInstance[active.id]
                guard let request = try? client.buildRequest(path: "/api/halt"),
                      let state: HaltResponse = try? await client.send(request, allowStepUpRetry: false),
                      !Task.isCancelled, activeInstanceId == active.id,
                      haltedByInstance[active.id] == priorState else { return }
                haltedByInstance[active.id] = state.halted
            }
        } catch HarnessAPIError.unauthorized {
            guard !Task.isCancelled, activeInstanceId == active.id else { return }
            keychain.deleteToken(for: active.id)
            registry.removeInstance(id: active.id)
            instances = registry.loadInstances()
            haltedByInstance[active.id] = nil
            activeInstanceId = instances.first(where: { $0.id == fallbackInstanceId })?.id ?? instances.first?.id
            isOnboardingSheetPresented = instances.isEmpty && !isPairingSheetPresented
            errorMessage = HarnessAPIError.unauthorized.localizedDescription
        } catch {
            guard !Task.isCancelled, activeInstanceId == active.id else { return }
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    public func toggleHalt(to halted: Bool) async throws {
        guard let active = activeInstance else { return }
        let client = apiClient(for: active)
        let res = try await client.postHalt(HaltRequest(halted: halted))
        guard instances.contains(where: { $0.id == active.id }) else { return }
        haltedByInstance[active.id] = res.halted
        guard activeInstanceId == active.id else { return }
        isHaltSheetPresented = false
    }
}
