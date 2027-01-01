import Foundation
import Observation

@Observable
@MainActor
public final class ChatStore {
    public var channels: [ChatChannel] = []
    public var activeChannel: ChatChannel?
    public var messages: [ChatMessage] = []
    public var channelMembers: [ChatMember] = []
    public var orgMembers: [ChatMember] = []
    public var activeThread: ChatMessage?
    public var threadMessages: [ChatMessage] = []
    public var isLoading: Bool = false
    public var isLoadingOlder: Bool = false
    public var hasOlderMessages: Bool = false
    public var isLoadingThread: Bool = false
    public var bannerMessage: String?
    public var isNewDmPresented: Bool = false
    public var isNewGroupPresented: Bool = false

    public let apiClient: HarnessAPIClient?
    public var currentSlug: String?
    public var currentMemberId: String?
    public var wsClient: HarnessWSClient?
    private var wsTask: Task<Void, Never>?
    private var channelListRequest = UUID()
    private var channelSelection = UUID()
    private var threadSelection = UUID()
    private var latestMessagesRequest = UUID()
    private var deletedMessages: Set<String> = []

    public init(apiClient: HarnessAPIClient? = nil, currentSlug: String? = nil, currentMemberId: String? = nil) {
        self.apiClient = apiClient
        self.currentSlug = currentSlug
        self.currentMemberId = currentMemberId
    }

    public var generalChannels: [ChatChannel] { channels.filter { $0.kind != "dm" } }
    public var directMessages: [ChatChannel] { channels.filter { $0.kind == "dm" } }

    public func loadChannels(slug: String) async {
        guard let apiClient else { return }
        self.currentSlug = slug
        let request = UUID()
        channelListRequest = request
        do {
            let req = try apiClient.buildRequest(path: "/api/orgs/\(slug)/channels")
            let loaded: [ChatChannel] = try await apiClient.send(req)
            guard channelListRequest == request, currentSlug == slug, !Task.isCancelled else { return }
            self.channels = loaded
            if let active = activeChannel {
                if let refreshed = loaded.first(where: { $0.id == active.id }) {
                    activeChannel = refreshed
                } else {
                    resetChannel(to: nil)
                }
            }
        } catch {
            if channelListRequest == request, currentSlug == slug, !Task.isCancelled {
                bannerMessage = error.localizedDescription
            }
        }
    }

    public func loadOrgDirectory(slug: String) async {
        guard let apiClient else { return }
        self.currentSlug = slug
        do {
            let req = try apiClient.buildRequest(path: "/api/orgs/\(slug)")
            let res: OrgDirectoryResponse = try await apiClient.send(req)
            guard currentSlug == slug, !Task.isCancelled else { return }
            currentMemberId = res.me?.id
            self.orgMembers = (res.members ?? []).filter { $0.id != currentMemberId }.map {
                ChatMember(id: $0.id, kind: $0.kind, handle: $0.handle, displayName: $0.displayName)
            }
        } catch {
            bannerMessage = error.localizedDescription
        }
    }

    public func selectChannel(_ channel: ChatChannel) async {
        resetChannel(to: channel)
        async let loadMsg: Void = loadInitialMessages(channelId: channel.id)
        async let loadMbr: Void = loadChannelMembers(channelId: channel.id)
        async let mark: Void = markChannelRead(channelId: channel.id)
        _ = await (loadMsg, loadMbr, mark)
    }

    private func resetChannel(to channel: ChatChannel?) {
        channelSelection = UUID()
        activeChannel = channel
        messages = []
        channelMembers = []
        deletedMessages = []
        hasOlderMessages = false
        isLoading = false
        isLoadingOlder = false
        closeThread()
    }

    public func leaveChannel() {
        resetChannel(to: nil)
    }

    public func loadInitialMessages(channelId: String) async {
        await loadLatestMessages(channelId: channelId, keepingHistory: false)
    }

    private func loadLatestMessages(channelId: String, keepingHistory: Bool, affectedId: String? = nil) async {
        guard let apiClient, activeChannel?.id == channelId else { return }
        let selection = channelSelection
        let request = UUID()
        latestMessagesRequest = request
        isLoading = true
        defer { if channelSelection == selection, latestMessagesRequest == request { isLoading = false } }
        do {
            let req = try apiClient.buildRequest(path: "/api/channels/\(channelId)/messages?limit=50")
            let loaded: [ChatMessage] = try await apiClient.send(req)
            guard channelSelection == selection, latestMessagesRequest == request, !Task.isCancelled else { return }
            if !keepingHistory || messages.isEmpty {
                hasOlderMessages = loaded.count >= 50
            }
            let visible = loaded.filter { !deletedMessages.contains($0.id) }
            messages = keepingHistory ? messages.mergedWith(visible) : visible.sortedChronologically()
            if let affectedId, !visible.contains(where: { $0.id == affectedId }),
               let index = messages.firstIndex(where: { $0.id == affectedId }),
               index + 1 < messages.count {
                let next = messages[index + 1]
                let cursor = "\(next.createdAt):\(next.id)"
                let req = try apiClient.buildRequest(path: "/api/channels/\(channelId)/messages?before=\(cursor)&limit=50")
                let older: [ChatMessage] = try await apiClient.send(req)
                guard channelSelection == selection, latestMessagesRequest == request, !Task.isCancelled else { return }
                messages = messages.mergedWith(older.filter { $0.id == affectedId && !deletedMessages.contains($0.id) })
            }
            if let root = activeThread, let refreshed = messages.first(where: { $0.id == root.id }) {
                activeThread = refreshed
            }
        } catch {
            if channelSelection == selection, latestMessagesRequest == request, !Task.isCancelled {
                bannerMessage = error.localizedDescription
            }
        }
    }

    public func loadOlderMessages() async {
        guard let apiClient, let active = activeChannel, let oldest = messages.first,
              hasOlderMessages, !isLoadingOlder else { return }
        let selection = channelSelection
        isLoadingOlder = true
        defer { if channelSelection == selection { isLoadingOlder = false } }
        do {
            let cursor = "\(oldest.createdAt):\(oldest.id)"
            let req = try apiClient.buildRequest(path: "/api/channels/\(active.id)/messages?before=\(cursor)&limit=50")
            let older: [ChatMessage] = try await apiClient.send(req)
            guard channelSelection == selection, !Task.isCancelled else { return }
            self.messages = self.messages.mergedWith(older.filter { !deletedMessages.contains($0.id) })
            self.hasOlderMessages = older.count >= 50
        } catch {
            if channelSelection == selection, !Task.isCancelled { bannerMessage = error.localizedDescription }
        }
    }

    public func loadChannelMembers(channelId: String) async {
        guard let apiClient, activeChannel?.id == channelId else { return }
        let selection = channelSelection
        do {
            let req = try apiClient.buildRequest(path: "/api/channels/\(channelId)/members")
            let members: [ChatMember] = try await apiClient.send(req)
            guard channelSelection == selection, !Task.isCancelled else { return }
            self.channelMembers = members
        } catch {
            if channelSelection == selection, !Task.isCancelled { bannerMessage = error.localizedDescription }
        }
    }

    public func markChannelRead(channelId: String) async {
        let updateChannel: (ChatChannel) -> ChatChannel = { ch in
            ChatChannel(id: ch.id, orgId: ch.orgId, kind: ch.kind, name: ch.name,
                        teamId: ch.teamId, projectId: ch.projectId, createdAt: ch.createdAt, unread: 0)
        }
        if let idx = channels.firstIndex(where: { $0.id == channelId }) {
            channels[idx] = updateChannel(channels[idx])
        }
        if activeChannel?.id == channelId {
            activeChannel = updateChannel(activeChannel!)
        }
        guard let apiClient else { return }
        do {
            let req = try apiClient.buildRequest(path: "/api/channels/\(channelId)/read", method: "POST")
            let _: ReadChannelResponse = try await apiClient.send(req)
        } catch {
            bannerMessage = error.localizedDescription
        }
    }

    public func sendMessage(body: String, threadRootId: String? = nil) async throws -> ChatMessage {
        guard let apiClient, let active = activeChannel else {
            throw HarnessAPIError.invalidURL("No active channel")
        }
        let selection = channelSelection
        let previousCount = threadRootId.flatMap { root in messages.first { $0.id == root }?.replyCount }
        let previousReplies = threadRootId == activeThread?.id ? threadMessages : []
        let payload = PostMessageRequest(body: body, threadRootId: threadRootId)
        let bodyData = try JSONEncoder().encode(payload)
        let req = try apiClient.buildRequest(path: "/api/channels/\(active.id)/messages", method: "POST", body: bodyData)
        let created: ChatMessage = try await apiClient.send(req)
        guard channelSelection == selection, !deletedMessages.contains(created.id) else { return created }
        if threadRootId == nil {
            messages = messages.mergedWith([created])
        } else if !previousReplies.contains(where: { $0.id == created.id }) {
            let isOpen = activeThread?.id == threadRootId
            let echoed = isOpen && threadMessages.contains(where: { $0.id == created.id })
            if isOpen && !echoed {
                threadMessages = threadMessages.mergedWith([created])
            }
            if let rootIdx = messages.firstIndex(where: { $0.id == threadRootId }) {
                let r = messages[rootIdx]
                let count = echoed ? max(r.replyCount, (previousCount ?? 0) + 1, threadMessages.count) : r.replyCount + 1
                messages[rootIdx] = ChatMessage(id: r.id, channelId: r.channelId, threadRootId: r.threadRootId,
                    authorId: r.authorId, author: r.author, body: r.body, createdAt: r.createdAt,
                    editedAt: r.editedAt, replyCount: count, mentions: r.mentions,
                    taskIds: r.taskIds, tasks: r.tasks)
                if activeThread?.id == r.id { activeThread = messages[rootIdx] }
            }
        }
        return created
    }

    public func createDm(slug: String, memberId: String) async throws -> ChatChannel {
        guard let apiClient else { throw HarnessAPIError.invalidURL("No API client") }
        let bodyData = try JSONEncoder().encode(CreateDmRequest(memberId: memberId))
        let req = try apiClient.buildRequest(path: "/api/orgs/\(slug)/dms", method: "POST", body: bodyData)
        let created: ChatChannel = try await apiClient.send(req)
        if !channels.contains(where: { $0.id == created.id }) { channels.append(created) }
        await selectChannel(created)
        return created
    }

    public func createGroup(slug: String, name: String, memberIds: [String]) async throws -> ChatChannel {
        guard let apiClient else { throw HarnessAPIError.invalidURL("No API client") }
        let bodyData = try JSONEncoder().encode(CreateGroupRequest(name: name, memberIds: memberIds))
        let req = try apiClient.buildRequest(path: "/api/orgs/\(slug)/groups", method: "POST", body: bodyData)
        let created: ChatChannel = try await apiClient.send(req)
        if !channels.contains(where: { $0.id == created.id }) { channels.append(created) }
        await selectChannel(created)
        return created
    }

    public func openThread(_ message: ChatMessage) async {
        guard activeChannel?.id == message.channelId, !deletedMessages.contains(message.id) else { return }
        closeThread()
        activeThread = message
        await loadThreadMessages(rootId: message.id)
    }

    public func closeThread() {
        threadSelection = UUID()
        activeThread = nil
        threadMessages = []
        isLoadingThread = false
    }

    public func loadThreadMessages(rootId: String) async {
        guard let apiClient, let active = activeChannel, activeThread?.id == rootId else { return }
        let selection = threadSelection
        isLoadingThread = true
        defer { if threadSelection == selection { isLoadingThread = false } }
        do {
            let req = try apiClient.buildRequest(path: "/api/channels/\(active.id)/messages?thread=\(rootId)&limit=100")
            let loaded: [ChatMessage] = try await apiClient.send(req)
            guard threadSelection == selection, !Task.isCancelled else { return }
            self.threadMessages = loaded.filter { !deletedMessages.contains($0.id) }.sortedChronologically()
        } catch {
            if threadSelection == selection, !Task.isCancelled { bannerMessage = error.localizedDescription }
        }
    }

    public func handleWsChat(channelId: String, messageId: String, threadRootId: String?, deleted: Bool = false) async {
        if channelId == activeChannel?.id {
            let selection = channelSelection
            if deleted {
                deletedMessages.insert(messageId)
                messages.removeAll { $0.id == messageId }
                threadMessages.removeAll { $0.id == messageId }
                if activeThread?.id == messageId { closeThread() }
            } else {
                deletedMessages.remove(messageId)
            }
            if let root = threadRootId, activeThread?.id == root {
                await loadThreadMessages(rootId: root)
            }
            if channelSelection == selection {
                await loadLatestMessages(channelId: channelId, keepingHistory: true, affectedId: threadRootId ?? messageId)
                if !deleted, channelSelection == selection {
                    await markChannelRead(channelId: channelId)
                }
            }
        }
        await handleWsChatChannels()
    }

    public func handleWsChatChannels() async {
        if let slug = currentSlug { await loadChannels(slug: slug) }
    }

    public func handleDeepLink(url: URL, orgSlug: String) async -> Bool {
        guard let parsed = DeepLinkRouter.parse(url),
              case .chat(let slug, let channelId) = parsed.target,
              let cid = channelId else { return false }
        let targetSlug = slug ?? orgSlug

        if let existing = channels.first(where: { $0.id == cid }) {
            await selectChannel(existing)
            return true
        }
        await loadChannels(slug: targetSlug)
        if let found = channels.first(where: { $0.id == cid }) {
            await selectChannel(found)
            return true
        }
        let fallback = ChatChannel(id: cid, orgId: "", kind: "org", name: cid, createdAt: 0, unread: 0)
        await selectChannel(fallback)
        return true
    }

    public func subscribeToRealtime(orgId: String) {
        guard let apiClient else { return }
        wsTask?.cancel()
        let ws = HarnessWSClient(origin: apiClient.origin, topic: "org:\(orgId)", tokenProvider: apiClient.tokenProvider)
        self.wsClient = ws
        wsTask = Task { [weak self] in
            let stream = ws.connect()
            for await message in stream {
                guard let self else { break }
                await self.handleRealtimeMessage(message)
            }
        }
    }

    func handleRealtimeMessage(_ message: WsMessage) async {
        guard !Task.isCancelled else { return }
        switch message {
        case .chat(let channelId, let messageId, let threadRootId):
            await handleWsChat(channelId: channelId, messageId: messageId, threadRootId: threadRootId)
        case .chatDeleted(let channelId, let messageId, let threadRootId):
            await handleWsChat(channelId: channelId, messageId: messageId, threadRootId: threadRootId, deleted: true)
        case .chatChannels:
            await handleWsChatChannels()
        default:
            break
        }
    }

    public func stopRealtime() {
        wsTask?.cancel()
        wsTask = nil
        Task { [wsClient] in await wsClient?.disconnect() }
    }
}
