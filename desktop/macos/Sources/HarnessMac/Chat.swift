import HarnessKit
import SwiftUI

private let pageSize = 50

struct ChatRefresh {
    private struct Event: Decodable {
        let type: String
        let channelId: String
        let messageId: String
        let threadRootId: String?
    }

    private(set) var tick = 0
    private var pending = Set<String>()
    private var reconnecting = false

    mutating func receive(_ frame: String?, selection: String?) {
        tick += 1
        guard let frame else {
            reconnecting = true
            return
        }
        guard let event = try? JSONDecoder().decode(Event.self, from: Data(frame.utf8)),
              event.type == "chat", event.channelId == selection else { return }
        pending.insert(event.threadRootId ?? event.messageId)
    }

    mutating func finish(_ snapshot: ChatRefresh) {
        guard tick == snapshot.tick else { return }
        pending.removeAll()
        reconnecting = false
    }

    @MainActor
    func olderUpdates(cached: [Message], latest: [Message],
                      fetch: (String, Int) async throws -> [Message]) async throws -> [Message] {
        if reconnecting {
            let current = Set(latest.map(\.id))
            var older = cached.filter { !current.contains($0.id) }
            let expected = Set(older.map(\.id))
            var updates = [Message]()
            while let newest = older.last {
                try Task.checkCancellation()
                let limit = min(older.count, 200)
                let page = try await fetch(cursorAfter(newest), limit)
                updates.append(contentsOf: page.filter { expected.contains($0.id) })
                guard let oldest = page.first, page.count == limit else { break }
                older.removeLast()
                while let next = older.last, (next.createdAt, next.id) >= (oldest.createdAt, oldest.id) {
                    older.removeLast()
                }
            }
            return updates
        }
        let missing = pending.subtracting(latest.map(\.id))
        guard !missing.isEmpty else { return [] }
        var updates = [Message]()
        for message in cached where missing.contains(message.id) {
            try Task.checkCancellation()
            let page = try await fetch(cursorAfter(message), 1)
            if let updated = page.first(where: { $0.id == message.id }) { updates.append(updated) }
        }
        return updates
    }

    private func cursorAfter(_ message: Message) -> String {
        if message.id.utf8.count < 64 { return message.cursor + "-" }
        let alphabet = "-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz"
        var prefix = message.id
        while let last = prefix.popLast() {
            if let next = alphabet.first(where: { $0 > last }) {
                return "\(message.createdAt):\(prefix)\(next)"
            }
        }
        return String(message.createdAt + 1)
    }
}

func merged(_ a: [Message], _ b: [Message]) -> [Message] {
    Dictionary((a + b).map { ($0.id, $0) }, uniquingKeysWith: { ($0.editedAt ?? 0) > ($1.editedAt ?? 0) ? $0 : $1 }).values
        .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
}

struct ChatView: View {
    let client: APIClient
    let org: Org

    @Environment(AppModel.self) private var model

    var body: some View {
        let generation = model.sessionGeneration
        OrgChatView(client: client, org: org, accountOrgs: model.orgs, isCurrent: { model.isCurrent(client, generation: generation) })
            .id("\(org.id):\(generation)")
    }
}

private struct OrgChatView: View {
    let client: APIClient
    let org: Org
    let accountOrgs: [Org]
    let isCurrent: () -> Bool

    @State private var channels: [Channel] = []
    @State private var phase = Phase.loading
    @State private var selection: String?
    @State private var refresh = ChatRefresh()
    @State private var showNewChannel = false
    @State private var showDirectMessage = false
    @State private var currentMemberId: String?
    @State private var dmNames: [String: String] = [:]
    @State private var visible = false
    @State private var channelLoad = 0

    private var canCreate: Bool {
        phase == .ready && ["owner", "admin", "member"].contains(org.role ?? "")
    }

    private var active: Bool { visible && isCurrent() && !Task.isCancelled }

    var body: some View {
        HSplitView {
            List(channels, selection: $selection) { channel in
                Label(dmNames[channel.id] ?? channel.name, systemImage: Self.icon(channel.kind))
                    .badge(channel.unread)
                    .tag(channel.id)
                    .task(id: currentMemberId) {
                        guard channel.kind == "dm", let ownId = currentMemberId else { return }
                        do {
                            let members = try await client.channelMembers(channelId: channel.id)
                            guard active else { return }
                            dmNames[channel.id] = members.first { $0.id != ownId }?.displayName
                        } catch {
                            if active { dmNames[channel.id] = nil }
                        }
                    }
            }
            .accessibilityLabel("Channels")
            .frame(minWidth: 160, idealWidth: 200, maxWidth: 300)
            Group {
                if let channel = channels.first(where: { $0.id == selection }) {
                    MessagesPane(client: client, channel: channel, refresh: $refresh, actorId: currentMemberId,
                                 otherOwnerSlug: channel.orgId == org.id ? nil : accountOrgs.first { $0.id == channel.orgId }?.slug,
                                 isCurrent: {
                        active && selection == channel.id
                    }) { await loadChannels() }
                    .id(channel.id)
                } else {
                    ContentUnavailableView("Select a channel", systemImage: "bubble.left.and.bubble.right")
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity)
        }
        .opacity(phase == .ready ? 1 : 0)
        .accessibilityHidden(phase != .ready)
        .overlay {
            if phase != .ready {
                PhaseView(phase: phase) { Task { await loadChannels() } }
            } else if channels.isEmpty {
                ContentUnavailableView("No channels yet", systemImage: "bubble.left.and.bubble.right",
                                       description: canCreate ? Text("Create one with New Channel.") : nil)
            }
        }
        .navigationTitle("Chat")
        .toolbar {
            Button("New Channel", systemImage: "plus") { showNewChannel = true }
                .disabled(!canCreate)
            Button("New Direct Message", systemImage: "person.badge.plus") { showDirectMessage = true }
                .disabled(!canCreate)
        }
        .sheet(isPresented: $showNewChannel) {
            NewChannelSheet(load: {
                guard active, canCreate else { throw CancellationError() }
                let directory = try await client.orgChatMembers(orgSlug: org.slug)
                guard active else { throw CancellationError() }
                return directory
            }) { name, memberIds in
                guard active, canCreate else { throw CancellationError() }
                let created = try await client.createGroup(orgSlug: org.slug, name: name, memberIds: memberIds)
                guard active else { throw CancellationError() }
                selectCreated(created)
            }
        }
        .sheet(isPresented: $showDirectMessage) {
            DirectMessageSheet(load: { try await client.orgChatMembers(orgSlug: org.slug) }) { member in
                guard active, canCreate else { throw CancellationError() }
                let channel = try await client.openDirectMessage(orgSlug: org.slug, memberId: member.id)
                guard active else { throw CancellationError() }
                dmNames[channel.id] = member.displayName
                selectCreated(channel)
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task {
            await loadChannels()
            await client.watch(topic: "org:\(org.id)") { frame in
                await bump(frame)
                await loadChannels()
            }
        }
        .task(id: refresh.tick) {
            guard active else { return }
            let directory = try? await client.orgChatMembers(orgSlug: org.slug)
            if active { currentMemberId = directory?.me.id }
        }
    }

    private func selectCreated(_ channel: Channel) {
        guard active else { return }
        channelLoad += 1
        if !channels.contains(where: { $0.id == channel.id }) { channels.append(channel) }
        selection = channel.id
    }

    private static func icon(_ kind: String) -> String {
        switch kind {
        case "org": "building.2"
        case "team": "person.2"
        case "project": "rectangle.3.group"
        case "dm": "person"
        default: "number"
        }
    }

    private func bump(_ frame: String?) {
        if active { refresh.receive(frame, selection: selection) }
    }

    private func loadChannels() async {
        guard active else { return }
        channelLoad += 1
        let thisLoad = channelLoad
        do {
            let loaded = try await client.channels(orgSlug: org.slug)
            guard active, thisLoad == channelLoad else { return }
            channels = loaded
            phase = .ready
            if !channels.contains(where: { $0.id == selection }) {
                selection = (channels.first { $0.kind == "org" } ?? channels.first)?.id
            }
        } catch {
            if active, thisLoad == channelLoad { phase = Phase(error) }
        }
    }
}

private struct DirectMessageSheet: View {
    let load: () async throws -> OrgChatMembers
    let create: (ChatMember) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var members: [ChatMember] = []
    @State private var phase = Phase.loading
    @State private var selection: String?
    @State private var submitting: String?
    @State private var reload = 0
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading) {
            Text("New Direct Message").font(.headline).accessibilityAddTraits(.isHeader)
            if phase != .ready {
                PhaseView(phase: phase) { reload += 1 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if members.isEmpty {
                ContentUnavailableView("No other members", systemImage: "person.2")
            } else {
                List(members, selection: $selection) { member in
                    VStack(alignment: .leading) {
                        Text(member.displayName)
                        Text("@\(member.handle)").foregroundStyle(.secondary)
                    }
                    .tag(member.id)
                }
                .accessibilityLabel("Members")
                .disabled(submitting != nil)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open Conversation") { submitting = selection }
                    .keyboardShortcut(.defaultAction)
                    .disabled(phase != .ready || selection == nil || submitting != nil)
            }
        }
        .padding()
        .frame(width: 380, height: 320)
        .task(id: reload) {
            phase = .loading
            do {
                let directory = try await load()
                try Task.checkCancellation()
                members = directory.members.filter { $0.id != directory.me.id }
                if !members.contains(where: { $0.id == selection }) { selection = nil }
                phase = .ready
            } catch {
                if !Task.isCancelled { phase = Phase(error) }
            }
        }
        .task(id: submitting) {
            guard let member = members.first(where: { $0.id == submitting }) else { return }
            error = nil
            do {
                try await create(member)
                try Task.checkCancellation()
                dismiss()
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    submitting = nil
                }
            }
        }
    }
}

private struct MessagesPane: View {
    let client: APIClient
    let channel: Channel
    @Binding var refresh: ChatRefresh
    private var tick: Int { refresh.tick }
    let actorId: String?
    let otherOwnerSlug: String?
    let isCurrent: () -> Bool
    let channelsChanged: () async -> Void

    @State private var messages: [Message] = []
    @State private var hasOlder = false
    @State private var phase = Phase.loading
    @State private var atBottom = true
    @State private var loadingOlder = false
    @State private var thread: Message?
    @State private var editing: Message?
    @State private var otherOwnerActorId: String?
    @State private var members: [ChatMember] = []
    @State private var membersPhase = Phase.loading
    @State private var membersRetry = 0

    private var actorIds: Set<String> { Set([actorId, otherOwnerActorId].compactMap { $0 }) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if hasOlder {
                            Button("Load earlier") { Task { await loadOlder(proxy) } }
                                .disabled(loadingOlder)
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(messages) { message in row(message) }
                        Color.clear.frame(height: 1).id("bottom")
                            .onAppear { atBottom = true }
                            .onDisappear { atBottom = false }
                    }
                    .padding()
                }
                .onChange(of: messages.last?.id) { _, _ in
                    if atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .overlay {
                    if phase != .ready {
                        PhaseView(phase: phase) { Task { await load() } }
                    } else if messages.isEmpty {
                        ContentUnavailableView("No messages yet", systemImage: "text.bubble")
                    }
                }
                .task(id: channel.id) {
                    messages = []
                    thread = nil
                    atBottom = true
                    phase = .loading
                    await load()
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                .task(id: tick) { if tick > 0 { await load() } }
            }
            Divider()
            Composer(label: "Message #\(channel.name)", members: members, membersPhase: membersPhase,
                     retryMembers: { membersRetry += 1 }) { text in
                guard isCurrent() else { throw CancellationError() }
                _ = try await client.postMessage(channelId: channel.id, body: text)
                guard isCurrent() else { throw CancellationError() }
                atBottom = true
                await load()
            }
        }
        .task(id: "\(tick):\(membersRetry)") { await loadMembers() }
        .task(id: "\(otherOwnerSlug ?? ""):\(tick)") {
            guard let otherOwnerSlug else {
                otherOwnerActorId = nil
                return
            }
            let directory = try? await client.orgChatMembers(orgSlug: otherOwnerSlug)
            if isCurrent(), !Task.isCancelled { otherOwnerActorId = directory?.me.id }
        }
        .sheet(item: $editing) { message in
            MessageEditSheet(message: message, members: members, membersPhase: membersPhase,
                             retryMembers: { membersRetry += 1 }) { body in
                guard isCurrent(), editing?.id == message.id else { throw CancellationError() }
                let updated = try await client.editMessage(channelId: channel.id, messageId: message.id, body: body)
                guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
                messages = merged(messages, [updated])
            }
        }
        .inspector(isPresented: Binding(get: { thread != nil }, set: { if !$0 { thread = nil } })) {
            if let selected = thread {
                let root = messages.first { $0.id == selected.id } ?? selected
                ThreadPanel(client: client, root: root, tick: tick, actorIds: actorIds, members: members, membersPhase: membersPhase,
                            retryMembers: { membersRetry += 1 }, isCurrent: { isCurrent() && thread?.id == root.id }) {
                    thread = nil
                }
                    .id(root.id)
                    .inspectorColumnWidth(min: 260, ideal: 320, max: 460)
            }
        }
    }

    private func loadMembers() async {
        do {
            let loaded = try await client.channelMembers(channelId: channel.id)
            guard isCurrent(), !Task.isCancelled else { return }
            members = loaded
            membersPhase = .ready
        } catch {
            guard isCurrent(), !Task.isCancelled else { return }
            members = []
            membersPhase = Phase(error)
        }
    }

    private func row(_ message: Message) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            MessageText(message: message)
            HStack {
                Button(message.replyCount > 0 ? "\(message.replyCount) \(message.replyCount == 1 ? "reply" : "replies")" : "Reply") {
                    thread = message
                }
                .accessibilityLabel(message.replyCount > 0 ? "Open thread, \(message.replyCount) replies" : "Reply in thread")
                if let authorId = message.authorId, actorIds.contains(authorId) {
                    Button("Edit Message") { editing = message }
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() async {
        do {
            let snapshot = refresh
            let latest = try await client.messages(channelId: channel.id, limit: pageSize)
            guard isCurrent(), !Task.isCancelled else { return }
            let updates = try await snapshot.olderUpdates(cached: messages, latest: latest) { before, limit in
                try await client.messages(channelId: channel.id, before: before, limit: limit)
            }
            guard isCurrent(), !Task.isCancelled else { return }
            refresh.finish(snapshot)
            if messages.isEmpty { hasOlder = latest.count >= pageSize }
            // Keep pages the user loaded earlier and messages a busy channel pushed out of the latest window.
            messages = merged(messages, latest + updates)
            phase = .ready
            try? await client.markRead(channelId: channel.id)
            await channelsChanged()
        } catch {
            if isCurrent(), !Task.isCancelled { phase = Phase(error) }
        }
    }

    private func loadOlder(_ proxy: ScrollViewProxy) async {
        guard let oldest = messages.first else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let page = try await client.messages(channelId: channel.id, before: oldest.cursor, limit: pageSize)
            guard isCurrent(), !Task.isCancelled else { return }
            hasOlder = page.count >= pageSize
            messages = merged(messages, page)
            proxy.scrollTo(oldest.id, anchor: .top)
        } catch {
            if isCurrent(), !Task.isCancelled { phase = Phase(error) }
        }
    }
}

private struct ThreadPanel: View {
    let client: APIClient
    let root: Message
    let tick: Int
    let actorIds: Set<String>
    let members: [ChatMember]
    let membersPhase: Phase
    let retryMembers: () -> Void
    let isCurrent: () -> Bool
    let close: () -> Void

    @State private var replies: [Message] = []
    @State private var phase = Phase.loading
    @State private var editing: Message?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Thread").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close Thread", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            .padding()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    MessageText(message: root)
                    Divider()
                    ForEach(replies) { entry($0) }
                }
                .padding(.horizontal)
            }
            .overlay { if phase != .ready { PhaseView(phase: phase) { Task { await load() } } } }
            Divider()
            Composer(label: "Reply in thread", members: members, membersPhase: membersPhase, retryMembers: retryMembers) { text in
                guard isCurrent() else { throw CancellationError() }
                _ = try await client.postMessage(channelId: root.channelId, body: text, threadRootId: root.id)
                guard isCurrent() else { throw CancellationError() }
                await load()
            }
        }
        .task(id: "\(root.id)-\(tick)") { await load() }
        .sheet(item: $editing) { message in
            MessageEditSheet(message: message, members: members, membersPhase: membersPhase,
                             retryMembers: retryMembers) { body in
                guard isCurrent(), editing?.id == message.id else { throw CancellationError() }
                let updated = try await client.editMessage(channelId: root.channelId, messageId: message.id, body: body)
                guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
                replies = merged(replies, [updated])
            }
        }
    }

    private func entry(_ message: Message) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            MessageText(message: message)
            if let authorId = message.authorId, actorIds.contains(authorId) {
                Button("Edit Reply") { editing = message }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() async {
        do {
            let loaded = try await client.messages(channelId: root.channelId, thread: root.id, limit: 200)
            guard isCurrent(), !Task.isCancelled else { return }
            let currentIds = Set(loaded.map(\.id))
            replies = merged(replies.filter { currentIds.contains($0.id) }, loaded)
            phase = .ready
        } catch {
            if isCurrent(), !Task.isCancelled { phase = Phase(error) }
        }
    }
}

private struct MessageText: View {
    let message: Message

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("\(message.author?.displayName ?? "Unknown") · \(message.created.formatted(date: .abbreviated, time: .shortened))")
                if let timestamp = message.editedAt {
                    let edited = Date(timeIntervalSince1970: Double(timestamp) / 1000)
                    Text("Edited \(edited.formatted(date: .abbreviated, time: .shortened))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(message.body).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MessageEditSheet: View {
    let message: Message
    let members: [ChatMember]
    let membersPhase: Phase
    let retryMembers: () -> Void
    let save: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text(message.threadRootId == nil ? "Edit Message" : "Edit Reply")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Composer(label: "Message text", members: members, membersPhase: membersPhase,
                     retryMembers: retryMembers, initialBody: message.body, cancel: { dismiss() }) { body in
                try await save(body)
                dismiss()
            }
        }
        .padding()
        .frame(width: 440)
    }
}

private struct NewChannelSheet: View {
    let load: () async throws -> OrgChatMembers
    let create: (String, [String]) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var members: [ChatMember] = []
    @State private var selectedIds: Set<String> = []
    @State private var phase = Phase.loading
    @State private var reload = 0
    @State private var busy = false
    @State private var error: String?

    private let memberLimit = 200
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validName: Bool { (1...80).contains(trimmedName.utf16.count) }

    var body: some View {
        VStack(alignment: .leading) {
            Text("New Channel").font(.headline).accessibilityAddTraits(.isHeader)
            TextField("Name", text: $name)
                .accessibilityLabel("Name")
                .disabled(busy)
            if trimmedName.utf16.count > 80 {
                Text("Use at most 80 characters.").foregroundStyle(.secondary)
            }
            Text("Members (optional)").font(.subheadline).accessibilityAddTraits(.isHeader)
            if phase != .ready {
                PhaseView(phase: phase) { reload += 1 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(busy)
            } else if members.isEmpty {
                ContentUnavailableView("No other members", systemImage: "person.2")
            } else {
                List(members) { member in
                    Toggle(isOn: Binding(
                        get: { selectedIds.contains(member.id) },
                        set: { selected in
                            if selected {
                                if selectedIds.count < memberLimit { selectedIds.insert(member.id) }
                            } else {
                                selectedIds.remove(member.id)
                            }
                        }
                    )) {
                        VStack(alignment: .leading) {
                            Text(member.displayName)
                            Text("@\(member.handle)").foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityLabel("\(member.displayName), @\(member.handle)")
                    .disabled(selectedIds.count == memberLimit && !selectedIds.contains(member.id))
                }
                .accessibilityLabel("Members")
                .disabled(busy)
                if selectedIds.count == memberLimit {
                    Text("200 members selected.").foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { busy = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || !validName)
            }
        }
        .padding()
        .frame(width: 380, height: 360)
        .task(id: reload) {
            phase = .loading
            do {
                let directory = try await load()
                try Task.checkCancellation()
                members = directory.members.filter { $0.id != directory.me.id }
                selectedIds.formIntersection(members.map(\.id))
                phase = .ready
            } catch {
                if !Task.isCancelled { phase = Phase(error) }
            }
        }
        .task(id: busy) {
            guard busy else { return }
            error = nil
            do {
                try await create(trimmedName, selectedIds.sorted())
                try Task.checkCancellation()
                dismiss()
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    busy = false
                }
            }
        }
    }
}
