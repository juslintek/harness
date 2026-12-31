import Foundation

public enum APIError: Error, LocalizedError, Equatable, Sendable {
    case unauthorized
    case forbidden
    case notImplemented
    /// The route needs a passkey check in the last 5 minutes. An email-code session can never have one.
    case stepUpRequired
    /// A network or secret approval, which only an instance admin may decide. Carries the server's reason.
    case instanceAdminRequired(String)
    case server(status: Int, code: String)
    case transport(String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: "Not signed in, or the credentials were rejected."
        case .forbidden: "This account is not allowed to do that."
        case .notImplemented: "Not available on this backend"
        case .stepUpRequired: "This needs a fresh passkey check. The app cannot do one, so use the browser."
        case .instanceAdminRequired(let reason): "Only an instance admin can decide this one. The server answered: \(reason)"
        case .server(let status, let code): "Server error \(status): \(code)"
        case .transport(let message): "Could not reach the backend: \(message)"
        case .decoding(let message): "Unexpected response from the backend: \(message)"
        }
    }
}

public struct User: Codable, Sendable, Equatable {
    public let id: String
    public let email: String
    public let name: String
    public let instanceAdmin: Bool
    public let createdAt: Int
}

public struct SessionSummary: Codable, Sendable, Equatable {
    public let id: String
    public let method: String
    public let stepUpAt: Int?
    public let stepUpFresh: Bool
}

public struct Me: Codable, Sendable, Equatable {
    public let user: User
    public let session: SessionSummary
    public let orgs: [Org]
}

public struct CloudflareStatus: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let name: String
    public let teamDomain: String?
}

public struct OidcPublicProvider: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
}

/// `role` is only present on the copies inside `/api/auth/me`.
public struct Org: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let slug: String
    public let name: String
    public let createdAt: Int
    public let role: String?
}

public struct Project: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let orgId: String
    public let teamId: String?
    public let key: String
    public let name: String
    public let repo: String?
}

public struct OrgDetail: Decodable, Sendable {
    public let org: Org
    public let me: OrgMember
    public let teams: [OrgTeam]
    public let members: [OrgMember]
    public let positions: [OrgPosition]
    public let projects: [Project]
}

public struct OrgMember: Decodable, Sendable, Identifiable {
    public enum Role: String, Decodable, Sendable {
        case owner, admin, member, viewer

        public var canCreateTeam: Bool { self == .owner || self == .admin }
    }

    public let id: String
    public let handle: String
    public let displayName: String
    public let kind: String
    public let role: Role
}

public struct OrgTeam: Decodable, Sendable, Identifiable {
    public let id: String
    public let name: String
}

public struct OrgPosition: Decodable, Sendable, Identifiable {
    public let id: String
    public let teamId: String?
    public let title: String
    public let memberId: String?
    public let isManager: Bool
}

public enum TaskStatus: String, Codable, Sendable, CaseIterable, Identifiable {
    case backlog, todo
    case inProgress = "in_progress"
    case inReview = "in_review"
    case done, blocked, cancelled

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .backlog: "Backlog"
        case .todo: "Todo"
        case .inProgress: "In progress"
        case .inReview: "In review"
        case .done: "Done"
        case .blocked: "Blocked"
        case .cancelled: "Cancelled"
        }
    }
}

public struct MemberRef: Codable, Sendable, Equatable {
    public let handle: String
    public let displayName: String
    public let kind: String
}

public struct TaskItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let orgId: String
    public let projectId: String
    public let number: Int
    public let parentId: String?
    public let title: String
    public let description: String
    public let status: TaskStatus
    public let rank: Double
    public let assigneeId: String?
    public let holderId: String?
    public let assignee: MemberRef?
    public let holder: MemberRef?
    public let checkedOutAt: Int?
    public let estimateMinutes: Int?
    public let createdBy: String
    public let createdAt: Int
    public let updatedAt: Int
}

public struct TaskComment: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskId: String
    public let authorId: String?
    public let author: MemberRef?
    public let body: String
    public let createdAt: Int

    public var created: Date { Date(timeIntervalSince1970: Double(createdAt) / 1000) }
}

public struct TaskDetail: Codable, Sendable, Equatable {
    public let task: TaskItem
    public let deps: [TaskItem]
    public let subtasks: [TaskItem]
    public let comments: [TaskComment]
}

public struct ChatMember: Decodable, Sendable, Identifiable {
    public let id: String
    public let handle: String
    public let displayName: String
}

public struct OrgChatMembers: Decodable, Sendable {
    public let me: ChatMember
    public let members: [ChatMember]
}

public struct Channel: Codable, Sendable, Equatable, Identifiable, Hashable {
    public let id: String
    public let orgId: String
    public let kind: String
    public let name: String
    public let teamId: String?
    public let projectId: String?
    public let createdAt: Int
    public let unread: Int
}

public struct Message: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let channelId: String
    public let threadRootId: String?
    public let authorId: String?
    public let author: MemberRef?
    public let body: String
    public let createdAt: Int
    public let editedAt: Int?
    public let replyCount: Int
    public let mentions: [String]

    public var created: Date { Date(timeIntervalSince1970: Double(createdAt) / 1000) }
    /// The paging cursor for "messages before this one"; the id breaks ties inside one millisecond.
    public var cursor: String { "\(createdAt):\(id)" }
}

public struct SessionInfo: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let method: String
    public let userAgent: String?
    public let createdAt: Int
    public let lastSeenAt: Int
    public let expiresAt: Int
    public let current: Bool

    public var created: Date { Date(timeIntervalSince1970: Double(createdAt) / 1000) }
    public var lastSeen: Date { Date(timeIntervalSince1970: Double(lastSeenAt) / 1000) }
}

public struct RunAgent: Decodable, Sendable, Identifiable {
    public struct Model: Decodable, Sendable, Identifiable {
        public let id: String
        public let name: String
    }

    public let id: String
    public let name: String
    public let installed: Bool
    public let enabled: Bool
    public let models: [Model]
}

/// `state` stays a string: the server's set of states can grow, and a new word must not break the list.
public struct Run: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let memberId: String?
    public let agentId: String
    public let model: String?
    public let repo: String
    public let branch: String?
    public let prompt: String
    public let state: String
    public let reason: String?
    public let createdAt: Int
    public let startedAt: Int?
    public let endedAt: Int?
    public let inputTokens: Int
    public let outputTokens: Int

    public var isLive: Bool { ["queued", "starting", "running"].contains(state) }
    public var started: Date { Date(timeIntervalSince1970: Double(startedAt ?? createdAt) / 1000) }
    /// Time spent running; open-ended runs count up to `now`.
    public func duration(now: Date = Date()) -> TimeInterval? {
        guard let startedAt else { return nil }
        let end = endedAt.map { Double($0) / 1000 } ?? now.timeIntervalSince1970
        return max(0, end - Double(startedAt) / 1000)
    }
}

/// `kind` is an open string (message, approval, guard, error, ...); unknown kinds must still show.
public struct RunEvent: Codable, Sendable, Equatable, Identifiable {
    public let rowid: Int
    public let ts: Int?
    public let kind: String
    public let toolName: String?
    public let command: String?
    public let exitCode: Int?
    public let guardLayer: String?
    public let guardVerdict: String?
    public let guardRule: String?
    public let body: String?

    public var id: Int { rowid }
    public var time: Date? { ts.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
}

public struct RunDetail: Codable, Sendable, Equatable {
    public let run: Run
    public let events: [RunEvent]
}

public struct HiringRequestSummary: Decodable, Sendable, Identifiable {
    public struct Role: Decodable, Sendable {
        public let title: String
        public let specialty: String
        public let summary: String
        public let mustHave: [String]
        public let taskTypes: [String]
    }

    public let id: String
    public let orgId: String
    public let spec: Role
    public let status: String
}

public struct HiringRequest: Decodable, Sendable {
    public struct Candidate: Decodable, Sendable, Identifiable {
        public struct Profile: Decodable, Sendable {
            public struct Card: Decodable, Sendable {
                public let summary: String
                public let strengths: [String]
                public let limits: [String]
            }

            public let runtime: String
            public let model: String?
            public let card: Card?
        }

        public struct Answer: Decodable, Sendable {
            public let questionId: String
            public let body: String
        }

        public struct Scorecard: Decodable, Sendable {
            public let scorerId: String
            public let fit: Int
            public let depth: Int
            public let honesty: Int
            public let notes: String
        }

        public let id: String
        public let status: String
        public let systemScore: Double?
        public let total: Double?
        public let profile: Profile
        public let answers: [Answer]
        public let scorecards: [Scorecard]
    }

    public struct Question: Decodable, Sendable, Identifiable {
        public let id: String
        public let candidateId: String?
        public let body: String
    }

    public struct Reviewer: Decodable, Sendable {
        public let memberId: String
        public let asked: Bool
    }

    public let id: String
    public let orgId: String
    public let spec: HiringRequestSummary.Role
    public let status: String
    public let decisionReason: String?
    public let onboarding: String?
    public let candidates: [Candidate]
    public let questions: [Question]
    public let reviewers: [Reviewer]
}

public struct MemoryNoteSummary: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let path: String
    public let snippet: String?
}

public struct MemoryNote: Decodable, Equatable, Sendable {
    public let title: String
    public let path: String
    public let body: String
}

public struct PolicyProposal: Decodable, Equatable, Sendable, Identifiable {
    public enum Status: String, CaseIterable, Decodable, Sendable {
        case open, approved, rejected, withdrawn
    }

    public enum Value: Decodable, Equatable, Sendable {
        case text(String), number(Double), flag(Bool), list([String]), unsupported

        public init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) {
                self = .text(text)
            } else if let flag = try? value.decode(Bool.self) {
                self = .flag(flag)
            } else if let number = try? value.decode(Double.self) {
                self = .number(number)
            } else if let list = try? value.decode([String].self) {
                self = .list(list)
            } else {
                self = .unsupported
            }
        }
    }

    public let id: String
    public let targetId: String
    public let key: String
    public let value: Value?
    public let reason: String
    public let status: Status
    public let decisionReason: String?
    public let createdAt: Int64
}

public struct Wakeup: Decodable, Equatable, Sendable, Identifiable {
    public enum Status: String, Decodable, Sendable {
        case pending, started, done, failed, skipped
    }

    public let id: String
    public let reason: String
    public let taskNumber: Int?
    public let channelName: String?
    public let status: Status
    public let createdAt: Int64
    public let startedAt: Int64?
    public let endedAt: Int64?
}

public struct LogSearchHit: Decodable, Equatable, Sendable, Identifiable {
    public let rowid: Int
    public let runId: String?
    public let kind: String
    public let ts: Int
    public let snippet: String

    public var id: Int { rowid }
    public var time: Date { Date(timeIntervalSince1970: Double(ts) / 1000) }
}

public enum UsageGrouping: String, CaseIterable, Sendable {
    case agent, model, run
}

public struct UsageSummary: Decodable, Equatable, Sendable {
    public let key: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let reportedCostUsd: Double?
    public let events: Int
}

public struct Approval: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let runId: String
    public let command: String
    public let reason: String?
    public let status: String
    public let decidedBy: String?
    public let createdAt: Int
    public let expiresAt: Int
    public let decidedAt: Int?

    public var expires: Date { Date(timeIntervalSince1970: Double(expiresAt) / 1000) }
    public var decided: Date? { decidedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    /// A pending row past its deadline is shown as expired even before the server's sweep marks it.
    public func isWaiting(now: Date = Date()) -> Bool { status == "pending" && expires > now }
}

public struct Health: Codable, Sendable, Equatable {
    public let ok: Bool
    public let instanceId: String
    public let version: String
}

/// The session cookie lives only in this client's ephemeral URLSession, so it dies with the process.
public final class APIClient: Sendable {
    public let origin: String
    private let session: URLSession
    private let cookieStorage: HTTPCookieStorage?

    private let desktopAuthorizationGate = DesktopAuthorizationGate()

    public convenience init(port: Int) {
        // The server only accepts a localhost Origin/Host pair, not 127.0.0.1.
        self.init(origin: "http://localhost:\(port)")
    }

    public init(origin: String) {
        self.origin = origin.hasSuffix("/") ? String(origin.dropLast()) : origin
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.httpShouldSetCookies = true
        cookieStorage = configuration.httpCookieStorage
        session = URLSession(configuration: configuration)
    }

    public func health() async throws -> Health {
        try decode(await send("GET", "/api/health"))
    }

    public func onboardingStatus() async throws -> OnboardingStatus {
        try decode(await send("GET", "/api/onboarding/status"))
    }

    public func cloudflareStatus() async throws -> CloudflareStatus {
        try decode(await send("GET", "/api/auth/cloudflare/status"))
    }

    public func oidcPublicProviders() async throws -> [OidcPublicProvider] {
        try decode(await send("GET", "/api/auth/oidc/providers/public"))
    }

    public func requestCode(email: String) async throws {
        _ = try await send("POST", "/api/auth/email/request", body: ["email": email])
    }

    public func verify(email: String, code: String) async throws -> User {
        struct Reply: Decodable { let user: User }
        let reply: Reply = try decode(await send("POST", "/api/auth/email/verify", body: ["email": email, "code": code]))
        return reply.user
    }

    public func me() async throws -> Me {
        try decode(await send("GET", "/api/auth/me"))
    }

    public func sessions() async throws -> [SessionInfo] {
        try decode(await send("GET", "/api/auth/sessions"))
    }

    public func revokeSession(id: String) async throws {
        _ = try await send("DELETE", "/api/auth/sessions/\(seg(id))")
    }

    public func logout() async throws {
        _ = try await send("POST", "/api/auth/logout")
    }

    public static func browserLogin(port: Int, openBrowser: @escaping @Sendable (URL) throws -> Void) async throws -> APIClient? {
        try await browserLogin(origin: "http://localhost:\(port)", openBrowser: openBrowser)
    }

    public static func browserLogin(origin: String, openBrowser: @escaping @Sendable (URL) throws -> Void) async throws -> APIClient? {
        let candidate = APIClient(origin: origin)
        return try await candidate.authorizeInBrowser(purpose: "login", openBrowser: openBrowser) ? candidate : nil
    }

    public func browserStepUp(openBrowser: @escaping @Sendable (URL) throws -> Void) async throws -> Bool {
        try await authorizeInBrowser(purpose: "step_up", openBrowser: openBrowser)
    }

    private func authorizeInBrowser(purpose: String, openBrowser: @escaping @Sendable (URL) throws -> Void) async throws -> Bool {
        guard desktopAuthorizationGate.begin() else { throw APIError.transport("browser authorization is already in progress") }
        defer { desktopAuthorizationGate.end() }
        try Task.checkCancellation()
        let issuer = try DesktopAuthorization.validateIssuer(origin)
        let cookies = cookieStorage?.cookies(for: issuer) ?? []
        let sessionCookie = cookies.first(where: { $0.name == "harness_session" })
        if purpose == "step_up", sessionCookie == nil { throw APIError.unauthorized }
        return try await DesktopAuthorization.run(origin: origin, purpose: purpose, sessionCookie: sessionCookie?.value, openBrowser: openBrowser, validateSession: {
            let current = self.cookieStorage?.cookies(for: issuer)?.first(where: { $0.name == "harness_session" })?.value
            guard current == sessionCookie?.value else { throw APIError.unauthorized }
        }) { cookie in
            guard let cookie else { return }
            var properties: [HTTPCookiePropertyKey: Any] = [.name: "harness_session", .value: cookie, .domain: issuer.host ?? "localhost", .path: "/", HTTPCookiePropertyKey("HttpOnly"): "TRUE"]
            if issuer.scheme == "https" { properties[.secure] = true }
            guard let parsed = HTTPCookie(properties: properties) else { throw APIError.decoding("invalid native session cookie") }
            self.cookieStorage?.setCookie(parsed)
        }
    }

    /// Puts a `name=value` session cookie into this client's cookie store. For tests that start from a
    /// seeded session; the app itself signs in through the email code flow.
    public func installSessionCookie(_ pair: String) {
        let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
        let domain = URL(string: origin)?.host ?? "localhost"
        guard parts.count == 2,
              let cookie = HTTPCookie(properties: [.name: parts[0], .value: parts[1], .domain: domain, .path: "/"])
        else { return }
        cookieStorage?.setCookie(cookie)
    }

    public func orgs() async throws -> [Org] {
        try decode(await send("GET", "/api/orgs"))
    }

    public func createOrg(name: String, slug: String) async throws -> Org {
        try decode(await send("POST", "/api/orgs", body: ["name": name, "slug": slug]))
    }

    public func orgDetail(orgSlug: String) async throws -> OrgDetail {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))"))
    }

    public func createTeam(orgSlug: String, name: String) async throws -> OrgTeam {
        try decode(await send("POST", "/api/orgs/\(seg(orgSlug))/teams", body: ["name": name]))
    }

    public func addTeamMember(orgSlug: String, teamId: String, memberId: String) async throws {
        struct Response: Decodable { let ok: Bool }
        let _: Response = try decode(await send(
            "POST",
            "/api/orgs/\(seg(orgSlug))/teams/\(seg(teamId))/members",
            body: ["memberId": memberId]
        ))
    }

    /// Projects come with the org detail; there is no separate list route.
    public func projects(orgSlug: String) async throws -> [Project] {
        struct Detail: Decodable { let projects: [Project] }
        let detail: Detail = try decode(await send("GET", "/api/orgs/\(seg(orgSlug))"))
        return detail.projects
    }

    public func wakeups(orgSlug: String) async throws -> [Wakeup] {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))/wakeups?limit=200"))
    }

    public func memoryNotes(orgSlug: String, query: String = "") async throws -> [MemoryNoteSummary] {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))/memory/notes?limit=100&q=\(seg(query))"))
    }

    public func memoryNote(orgSlug: String, id: String) async throws -> MemoryNote {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))/memory/notes/\(seg(id))"))
    }

    public func hiringRequests(orgSlug: String) async throws -> [HiringRequestSummary] {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))/hires"))
    }

    public func hiringRequest(orgSlug: String, id: String) async throws -> HiringRequest {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))/hires/\(seg(id))"))
    }

    public func policyProposals(orgSlug: String, status: PolicyProposal.Status) async throws -> [PolicyProposal] {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))/policy-proposals?status=\(status.rawValue)"))
    }

    public func createProject(orgSlug: String, key: String, name: String) async throws -> Project {
        try decode(await send("POST", "/api/orgs/\(seg(orgSlug))/projects", body: ["key": key, "name": name]))
    }

    public func tasks(projectId: String) async throws -> [TaskItem] {
        try decode(await send("GET", "/api/projects/\(seg(projectId))/tasks"))
    }

    public func createTask(projectId: String, title: String, description: String = "", status: TaskStatus? = nil) async throws -> TaskItem {
        var body = ["title": title, "description": description]
        if let status { body["status"] = status.rawValue }
        return try decode(await send("POST", "/api/projects/\(seg(projectId))/tasks", body: body))
    }

    public func task(id: String) async throws -> TaskDetail {
        try decode(await send("GET", "/api/tasks/\(seg(id))"))
    }

    /// The board's drag-and-drop uses this route; PATCH /api/tasks/:id edits fields, not the column.
    public func moveTask(id: String, to status: TaskStatus, beforeId: String? = nil) async throws -> TaskItem {
        var body = ["to": status.rawValue]
        if let beforeId { body["beforeId"] = beforeId }
        return try decode(await send("POST", "/api/tasks/\(seg(id))/move", body: body))
    }

    public func addComment(taskId: String, body: String) async throws -> TaskComment {
        try decode(await send("POST", "/api/tasks/\(seg(taskId))/comments", body: ["body": body]))
    }

    /// Includes the org channel, teams, projects, groups and the caller's DMs, with `unread` counts.
    public func channels(orgSlug: String) async throws -> [Channel] {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))/channels"))
    }

    public func orgChatMembers(orgSlug: String) async throws -> OrgChatMembers {
        try decode(await send("GET", "/api/orgs/\(seg(orgSlug))"))
    }

    public func channelMembers(channelId: String) async throws -> [ChatMember] {
        try decode(await send("GET", "/api/channels/\(seg(channelId))/members"))
    }

    public func openDirectMessage(orgSlug: String, memberId: String) async throws -> Channel {
        try decode(await send("POST", "/api/orgs/\(seg(orgSlug))/dms", body: ["memberId": memberId]))
    }

    /// The contract has no plain "create channel"; a group is the user-made kind, and the creator is a member.
    public func createGroup(orgSlug: String, name: String, memberIds: [String] = []) async throws -> Channel {
        struct Body: Encodable { let name: String; let memberIds: [String] }
        return try decode(await send("POST", "/api/orgs/\(seg(orgSlug))/groups", body: Body(name: name, memberIds: memberIds)))
    }

    /// Oldest first. Without `thread` the list holds top-level messages; with it, that thread's replies.
    public func messages(channelId: String, before: String? = nil, thread: String? = nil, limit: Int = 50) async throws -> [Message] {
        var path = "/api/channels/\(seg(channelId))/messages?limit=\(limit)"
        if let before { path += "&before=\(seg(before))" }
        if let thread { path += "&thread=\(seg(thread))" }
        return try decode(await send("GET", path))
    }

    public func postMessage(channelId: String, body: String, threadRootId: String? = nil) async throws -> Message {
        struct Body: Encodable { let body: String; let threadRootId: String? }
        return try decode(await send("POST", "/api/channels/\(seg(channelId))/messages", body: Body(body: body, threadRootId: threadRootId)))
    }

    public func editMessage(channelId: String, messageId: String, body: String) async throws -> Message {
        try decode(await send("PATCH", "/api/channels/\(seg(channelId))/messages/\(seg(messageId))", body: ["body": body]))
    }

    public func markRead(channelId: String) async throws {
        _ = try await send("POST", "/api/channels/\(seg(channelId))/read")
    }

    /// Instance-wide log snippets for admins, capped by the server.
    public func searchLogs(_ query: String) async throws -> [LogSearchHit] {
        try decode(await send("GET", "/api/search?q=\(seg(query))"))
    }

    /// Instance-wide usage for admins. The server expects the lower bound in Unix milliseconds.
    public func usage(by grouping: UsageGrouping, since: Date? = nil) async throws -> [UsageSummary] {
        let sinceMs = since.map { Int($0.timeIntervalSince1970 * 1000) } ?? 0
        return try decode(await send("GET", "/api/usage?by=\(grouping.rawValue)&since=\(sinceMs)"))
    }

    /// Instance admins only. The server returns the latest 50, newest first.
    public func runs() async throws -> [Run] {
        try decode(await send("GET", "/api/runs"))
    }

    /// Events with a rowid above `after`; pass the last rowid already held to fetch only the new ones.
    public func run(id: String, after: Int = 0) async throws -> RunDetail {
        try decode(await send("GET", "/api/runs/\(seg(id))?after=\(after)"))
    }

    public func runAgents() async throws -> [RunAgent] {
        let agents: [RunAgent] = try decode(await send("GET", "/api/agents"))
        guard Set(agents.map(\.id)).count == agents.count,
              agents.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty }) else {
            throw APIError.decoding("invalid run agent list")
        }
        return agents
    }

    /// The server can require fresh verification of this session before creating the run.
    public func startRun(agentId: String, repo: String, prompt: String, model: String? = nil, accountId: String? = nil) async throws -> String {
        struct Body: Encodable {
            let agentId: String
            let repo: String
            let prompt: String
            let model: String?
            let accountId: String?
        }
        struct Reply: Decodable { let id: String }
        let body = Body(agentId: agentId, repo: repo, prompt: prompt, model: model, accountId: accountId)
        let reply: Reply = try decode(await send("POST", "/api/runs", body: body))
        guard !reply.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              reply.id != ".", reply.id != "..", !reply.id.contains("/"), !reply.id.contains("\\"),
              reply.id.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw APIError.decoding("invalid run creation receipt")
        }
        return reply.id
    }

    /// Needs a fresh step-up. 404 `no live run` when the run is unknown or already over.
    public func killRun(id: String) async throws {
        _ = try await send("POST", "/api/runs/\(seg(id))/kill", body: [String: String]())
    }

    /// `status` is pending, approved, denied or expired; nil lists all, oldest first.
    public func approvals(status: String? = nil) async throws -> [Approval] {
        try decode(await send("GET", "/api/approvals" + (status.map { "?status=\(seg($0))" } ?? "")))
    }

    /// Needs a fresh step-up; `.instanceAdminRequired` for network and secret actions.
    public func decideApproval(id: String, approve: Bool) async throws -> Approval {
        try decode(await send("POST", "/api/approvals/\(seg(id))", body: ["decision": approve ? "approve" : "deny"]))
    }

    /// Keeps a WebSocket on `topic` until the task is cancelled, reconnecting with a delay that doubles
    /// from 1 s to 30 s. `onEvent` gets `nil` each time a connection opens and the frame text for each
    /// frame, so callers refetch on both. Disconnects let monitor views revalidate their session.
    public func watch(
        topic: String,
        onEvent: @Sendable (String?) async -> Void,
        onDisconnect: @Sendable () async -> Void = {}
    ) async {
        var delay = 1.0
        while !Task.isCancelled {
            guard let url = URL(string: "ws" + origin.dropFirst(4) + "/ws?topic=" + (topic.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? topic)) else { return }
            var request = URLRequest(url: url)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            let socket = session.webSocketTask(with: request)
            socket.resume()
            // receive() ignores task cancellation, so the socket itself has to be closed to unblock it.
            await withTaskCancellationHandler {
                if await ping(socket) {
                    delay = 1
                    await onEvent(nil)
                    while !Task.isCancelled {
                        guard let message = try? await socket.receive() else { break }
                        if case .string(let text) = message { await onEvent(text) }
                    }
                }
            } onCancel: {
                socket.cancel(with: .goingAway, reason: nil)
            }
            socket.cancel(with: .goingAway, reason: nil)
            guard !Task.isCancelled else { return }
            await onDisconnect()
            if (try? await Task.sleep(for: .seconds(delay))) == nil { return }
            delay = min(delay * 2, 30)
        }
    }

    /// A pong proves the upgrade went through, which URLSessionWebSocketTask otherwise only reports on the first receive.
    private func ping(_ socket: URLSessionWebSocketTask) async -> Bool {
        await withCheckedContinuation { continuation in
            let completion = PingCompletion(continuation)
            socket.sendPing { completion.finish($0 == nil) }
        }
    }

    /// Raw GET for routes that have no typed method yet.
    public func get(_ path: String) async throws -> Data {
        try await send("GET", path)
    }

    /// One path segment or query value: `/`, `?`, `#` and `&` must not survive.
    private func seg(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "-._~").union(.alphanumerics)) ?? value
    }

    private func send(_ method: String, _ path: String, body: (any Encodable)? = nil) async throws -> Data {
        guard let url = URL(string: origin + path) else { throw APIError.transport("bad path \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(origin, forHTTPHeaderField: "Origin")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let data: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            (data, response) = try await session.data(for: request)
        } catch {
            throw APIError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.transport("not an HTTP response") }
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw APIError.unauthorized
        case 403:
            struct Body: Decodable { let error: String?; let reason: String? }
            let body = try? JSONDecoder().decode(Body.self, from: data)
            if body?.error == "step_up_required" { throw APIError.stepUpRequired }
            if body?.error == "instance_admin_required" { throw APIError.instanceAdminRequired(body?.reason ?? "no reason given") }
            throw APIError.forbidden
        case 501: throw APIError.notImplemented
        default:
            // Board moves refused with 409 carry `reason` (held, deps_open, children_open) instead of `error`.
            struct Body: Decodable { let error: String?; let reason: String? }
            let body = try? JSONDecoder().decode(Body.self, from: data)
            let code = body?.error ?? body?.reason ?? "unknown"
            throw APIError.server(status: http.statusCode, code: code)
        }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.decoding("\(error)")
        }
    }
}

private final class DesktopAuthorizationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    func begin() -> Bool { lock.lock(); defer { lock.unlock() }; guard !running else { return false }; running = true; return true }
    func end() { lock.lock(); running = false; lock.unlock() }
}

private final class PingCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: CheckedContinuation<Bool, Never>
    private var finished = false

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func finish(_ result: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        continuation.resume(returning: result)
    }
}
