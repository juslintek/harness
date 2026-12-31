import HarnessKit
import Observation
import SwiftUI

@MainActor @Observable
final class NewRunDraft {
    var isPresented = false
    var agentID: String?
    var repository = ""
    var prompt = ""
    var model = ""
    fileprivate(set) var agents: [RunAgent] = []
    fileprivate(set) var loadingAgents = false
    fileprivate(set) var submitting = false
    fileprivate(set) var verifying = false
    fileprivate(set) var needsVerification = false
    fileprivate(set) var agentError: String?
    fileprivate(set) var submitError: String?
    fileprivate(set) var createdRunID: String?

    var selectedAgent: RunAgent? { agents.first { $0.id == agentID } }
    var requestedModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }

    var validationMessage: String? {
        guard repository.hasPrefix("/"), repository.utf16.count <= 4096,
              !repository.utf8.contains(0) else {
            return "Enter an absolute repository path on the Harness server, starting with /."
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf16.count <= 20_000 else {
            return "Enter a prompt of up to 20,000 characters."
        }
        guard requestedModel.utf16.count <= 200 else {
            return "Enter a model of up to 200 characters."
        }
        return nil
    }
}

extension AppModel {
    func loadRunAgents(
        canActNow: () -> Bool, onAuthorizationFailure: (APIError) async -> Void
    ) async {
        let draft = newRun
        guard let client, canActNow(), !draft.loadingAgents else { return }
        let generation = sessionGeneration
        draft.loadingAgents = true
        draft.agentError = nil
        defer { draft.loadingAgents = false }
        do {
            let agents = try await client.runAgents()
            guard isCurrent(client, generation: generation), canActNow() else { return }
            draft.agents = agents.filter { $0.enabled && $0.installed }
            if draft.selectedAgent == nil { draft.agentID = nil }
        } catch let failure as APIError where failure == .unauthorized || failure == .forbidden {
            guard isCurrent(client, generation: generation), canActNow() else { return }
            await onAuthorizationFailure(failure)
        } catch {
            guard isCurrent(client, generation: generation), canActNow() else { return }
            draft.agentError = error.localizedDescription
        }
    }

    func startRunFromDraft(
        canActNow: () -> Bool, openBrowser: @escaping @Sendable (URL) throws -> Void,
        onAuthorizationFailure: (APIError) async -> Void, onCreated: (String) -> Void
    ) async {
        let draft = newRun
        guard let client, canActNow(), draft.isPresented,
              !draft.loadingAgents, !draft.submitting, !draft.needsVerification,
              !authorizingInBrowser, let agent = draft.selectedAgent else { return }
        let generation = sessionGeneration
        draft.submitError = draft.validationMessage
        guard draft.submitError == nil else { return }
        draft.submitting = true
        defer { draft.submitting = false }
        let requestedModel = draft.requestedModel
        do {
            let id = try await client.startRun(
                agentId: agent.id, repo: draft.repository, prompt: draft.prompt,
                model: requestedModel.isEmpty ? nil : requestedModel
            )
            guard isCurrent(client, generation: generation), canActNow() else { return }
            draft.agentID = nil
            draft.repository = ""
            draft.prompt = ""
            draft.model = ""
            draft.isPresented = false
            draft.createdRunID = id
            onCreated(id)
        } catch APIError.stepUpRequired {
            guard isCurrent(client, generation: generation), canActNow() else { return }
            draft.needsVerification = true
            await verifyRunDraft(canActNow: canActNow, openBrowser: openBrowser)
        } catch let failure as APIError where failure == .unauthorized || failure == .forbidden {
            guard isCurrent(client, generation: generation), canActNow() else { return }
            await onAuthorizationFailure(failure)
        } catch {
            guard isCurrent(client, generation: generation), canActNow() else { return }
            switch error as? APIError {
            case .transport, .decoding:
                draft.submitError = "The server did not confirm the new run. Check recent runs before trying again."
            default:
                draft.submitError = error.localizedDescription
            }
        }
    }

    func verifyRunDraft(
        canActNow: () -> Bool, openBrowser: @escaping @Sendable (URL) throws -> Void
    ) async {
        let draft = newRun
        guard canActNow(), draft.isPresented, draft.needsVerification, !authorizingInBrowser else { return }
        draft.verifying = true
        defer { draft.verifying = false }
        guard await stepUpInBrowser(openBrowser: openBrowser), newRun === draft, canActNow() else { return }
        draft.needsVerification = false
        draft.submitError = nil
    }
}

struct NewRunView: View {
    @Environment(AppModel.self) private var app
    let canActNow: () -> Bool
    let onAuthorizationFailure: (APIError) async -> Void
    let onCreated: (String) -> Void

    var body: some View {
        @Bindable var draft = app.newRun
        VStack(alignment: .leading, spacing: 16) {
            Text("New Run").font(.title2)
            Form {
                Picker("Agent", selection: $draft.agentID) {
                    Text("Select an agent").tag(nil as String?)
                    ForEach(draft.agents) { agent in
                        Text(agent.name).tag(Optional(agent.id))
                    }
                }
                HStack {
                    if draft.loadingAgents {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading run agents")
                    } else if let error = draft.agentError {
                        Text(error).foregroundStyle(.red)
                    } else if draft.agents.isEmpty {
                        Text("No linked agent is installed on this Harness server.").foregroundStyle(.secondary)
                    }
                    Button("Refresh Agents", systemImage: "arrow.clockwise") { Task { await loadAgents() } }
                        .disabled(draft.loadingAgents)
                }
                TextField("Repository", text: $draft.repository, prompt: Text("/absolute/path"))
                TextField("Prompt", text: $draft.prompt, axis: .vertical)
                    .lineLimit(4...8)
                HStack {
                    TextField("Model (optional)", text: $draft.model)
                    if let options = draft.selectedAgent?.models, !options.isEmpty {
                        Menu("Choose Model") {
                            ForEach(options) { model in
                                Button(model.name) { draft.model = model.id }
                            }
                        }
                    }
                }
            }
            .formStyle(.columns)
            .disabled(draft.submitting || draft.verifying)

            if draft.needsVerification {
                Text("Verify your identity, then select Start Run again.")
                if let error = app.errorMessage { Text(error).foregroundStyle(.red) }
                if draft.verifying {
                    HStack {
                        ProgressView().controlSize(.small).accessibilityLabel("Waiting for browser verification")
                        Button("Cancel Browser Verification") { app.cancelBrowserAuthorization() }
                    }
                } else {
                    Button("Verify in Browser") {
                        Task { await app.verifyRunDraft(canActNow: canActNow, openBrowser: openSystemBrowser) }
                    }
                    .disabled(app.authorizingInBrowser)
                }
            } else if let error = draft.submitError {
                Notice(title: "Could not start the run", message: error, isError: true)
            }

            HStack {
                Spacer()
                Button("Close") { draft.isPresented = false }
                    .keyboardShortcut(.cancelAction)
                    .disabled(draft.submitting || draft.verifying)
                Button("Start Run") {
                    Task {
                        await app.startRunFromDraft(
                            canActNow: canActNow, openBrowser: openSystemBrowser,
                            onAuthorizationFailure: onAuthorizationFailure, onCreated: onCreated
                        )
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.selectedAgent == nil || draft.loadingAgents || draft.submitting ||
                          draft.needsVerification || app.authorizingInBrowser)
            }
        }
        .padding(24)
        .frame(width: 560)
        .interactiveDismissDisabled(draft.submitting || draft.verifying)
        .onAppear { Task { await loadAgents() } }
    }

    private func loadAgents() async {
        await app.loadRunAgents(canActNow: canActNow, onAuthorizationFailure: onAuthorizationFailure)
    }
}

struct RunsView: View {
    let client: APIClient
    @Binding var selection: String?
    @Binding var stopLatch: RunStopLatch
    let sessionGeneration: UInt64
    let sessionIdentity: String
    let canActNow: () -> Bool
    let onAuthorizationFailure: (APIError) async -> Void
    let newRun: NewRunDraft

    @State private var runs: [Run] = []
    @State private var phase = Phase.loading
    @State private var loadGate = MonitorLoadGate()

    private var summary: String {
        let active = runs.filter(\.isLive).count
        return "\(active) active · \(runs.count - active) finished"
    }

    var body: some View {
        Table(runs, selection: $selection) {
            TableColumn("Status") { StatusBadge(word: $0.state) }.width(min: 80, ideal: 100)
            TableColumn("What") { Text($0.prompt).lineLimit(1).help($0.prompt) }
            TableColumn("Agent") { run in
                Text(run.model.map { "\(run.agentId) · \($0)" } ?? run.agentId).lineLimit(1)
            }
            TableColumn("Started") { Text($0.started, format: .dateTime.day().month().hour().minute().second()) }
            TableColumn("Duration") { run in
                // A live run has no end time, so the cell needs its own clock to keep counting.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(run.duration(now: context.date).map(formatDuration) ?? "not started").monospacedDigit()
                }
            }
            .width(min: 70, ideal: 90)
        }
        .overlay {
            if phase != .ready {
                PhaseView(phase: phase) { Task { await load() } }
            } else if runs.isEmpty {
                ContentUnavailableView("No runs yet", systemImage: "play.circle",
                                       description: Text("A run is one agent working on one job in its own git worktree. It appears here when you assign a task to an agent, mention an agent in chat, press Run now on a task, or create one here."))
            }
        }
        .inspector(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let selection {
                RunDetailView(client: client, runId: selection, sessionGeneration: sessionGeneration,
                              sessionIdentity: sessionIdentity,
                              canActNow: canActNow, onAuthorizationFailure: onAuthorizationFailure,
                              stopLatch: $stopLatch) { await load() }
                    .id(selection)
                    .inspectorColumnWidth(min: 320, ideal: 440, max: 700)
            }
        }
        .navigationTitle("Runs")
        .navigationSubtitle(runs.isEmpty ? "" : summary)
        .toolbar {
            Button("New Run", systemImage: "plus") { newRun.isPresented = true }
                .disabled(phase != .ready || !canActNow())
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                .keyboardShortcut("r")
        }
        .onChange(of: newRun.createdRunID) { _, _ in Task { await load() } }
        .task {
            await load()
            await client.watch(topic: "runs", onEvent: { _ in await load() }, onDisconnect: { await load() })
        }
    }

    private func load() async {
        let request = loadGate.begin(sessionGeneration: sessionGeneration)
        do {
            let fetched = try await client.runs()
            guard loadGate.authorize(request, currentSessionGeneration: sessionGeneration), canActNow() else { return }
            runs = fetched
            phase = .ready
        } catch let failure as APIError where failure == .unauthorized || failure == .forbidden {
            guard loadGate.deny(request, currentSessionGeneration: sessionGeneration), canActNow() else { return }
            runs = []
            phase = Phase(failure)
            await onAuthorizationFailure(failure)
        } catch {
            guard !Task.isCancelled,
                  loadGate.accepts(request, currentSessionGeneration: sessionGeneration), canActNow() else { return }
            phase = Phase(error)
        }
    }
}

struct RunDetailView: View {
    @Environment(AppModel.self) private var app
    let client: APIClient
    let runId: String
    let sessionGeneration: UInt64
    let sessionIdentity: String
    let canActNow: () -> Bool
    let onAuthorizationFailure: (APIError) async -> Void
    @Binding var stopLatch: RunStopLatch
    /// Called after a kill so the list behind the inspector updates.
    let changed: () async -> Void

    @State private var run: Run?
    @State private var events: [RunEvent] = []
    @State private var phase = Phase.loading
    @State private var refreshError: String?
    @State private var confirmStop = false
    @State private var stopError: APIError?
    @State private var stopping = false
    @State private var actionUnavailable = false
    @State private var loadGate = MonitorLoadGate()

    private var stopUnavailable: Bool {
        actionUnavailable || stopLatch.isLatched(runID: runId, sessionIdentity: sessionIdentity)
    }

    private var canStop: Bool {
        MonitorActionPolicy.canStop(run, snapshotCurrent: refreshError == nil && !stopUnavailable,
                                    authorized: canActNow(), busy: stopping || app.authorizingInBrowser)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let run {
                HStack {
                    Text(runLabel(run.id)).font(.title3.monospaced()).help(run.id).textSelection(.enabled)
                    StatusBadge(word: run.state)
                    Spacer()
                    if canStop {
                        Button("Stop run", role: .destructive) { beginStopConfirmation() }
                    }
                }
                if let refreshError {
                    HStack {
                        Notice(title: "Run details may be out of date", message: refreshError, isError: true)
                        Button("Retry", systemImage: "arrow.clockwise") { Task { await load() } }
                    }
                }
                Form {
                    LabeledContent("Agent", value: run.model.map { "\(run.agentId) · \($0)" } ?? run.agentId)
                    LabeledContent("Repo", value: run.repo)
                    if let branch = run.branch { LabeledContent("Branch", value: branch) }
                    LabeledContent("Tokens", value: "\(run.inputTokens) in · \(run.outputTokens) out")
                    if let reason = run.reason { LabeledContent("Reason", value: reason) }
                    LabeledContent("Prompt", value: run.prompt)
                }
                .formStyle(.columns)
                .textSelection(.enabled)
                if let stopError {
                    if stopError == .stepUpRequired, let url = URL(string: "\(client.origin)/#/runs/\(runId)") {
                        StepUpNotice(client: client, url: url, canActNow: { canStop })
                    } else {
                        Notice(title: "Could not stop the run", message: stopError.localizedDescription, isError: true)
                    }
                }
                Text("Events (\(events.count))").font(.headline)
                if events.isEmpty {
                    Text("No events yet.").foregroundStyle(.secondary)
                } else {
                    List(events) { EventRow(event: $0) }
                        .defaultScrollAnchor(.bottom)
                        .accessibilityLabel("Run events")
                }
                Spacer(minLength: 0)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay { if run == nil { PhaseView(phase: phase) { Task { await load() } } } }
        .confirmationDialog("Stop run \(runLabel(runId))?", isPresented: $confirmStop) {
            Button("Stop run", role: .destructive) { Task { await stop() } }
        } message: {
            Text("The agent stops now and the run ends as killed.")
        }
        .task {
            await load()
            await client.watch(topic: "run:\(runId)", onEvent: { _ in await load() }, onDisconnect: { await load() })
        }
    }

    /// Fetches only the events after the last rowid held, so a frame costs one small request.
    private func load() async {
        let request = loadGate.begin(sessionGeneration: sessionGeneration)
        let after = events.last?.rowid ?? 0
        do {
            let detail = try await client.run(id: runId, after: after)
            guard loadGate.authorize(request, currentSessionGeneration: sessionGeneration), canActNow() else { return }
            run = detail.run
            let known = Set(events.map(\.rowid))
            events += detail.events.filter { !known.contains($0.rowid) }
            actionUnavailable = stopLatch.isUnavailable(detail.run, sessionIdentity: sessionIdentity)
            refreshError = nil
            phase = .ready
        } catch let failure as APIError where failure == .unauthorized || failure == .forbidden {
            guard loadGate.deny(request, currentSessionGeneration: sessionGeneration) else { return }
            run = nil
            events = []
            phase = Phase(failure)
            confirmStop = false
            await onAuthorizationFailure(failure)
        } catch {
            if !Task.isCancelled, loadGate.accepts(request, currentSessionGeneration: sessionGeneration), canActNow() {
                if run == nil {
                    phase = Phase(error)
                } else {
                    refreshError = error.localizedDescription
                    confirmStop = false
                }
            }
        }
    }

    private func stop() async {
        guard canStop else { return }
        stopping = true
        stopError = nil
        defer { stopping = false }
        do {
            try await client.killRun(id: runId)
            guard canActNow() else { return }
            stopLatch.acknowledge(runID: runId, sessionIdentity: sessionIdentity)
            actionUnavailable = true
            confirmStop = false
            loadGate.invalidate()
            await load()
            await changed()
        } catch let error as APIError {
            stopError = error
            if error == .unauthorized || error == .forbidden { await onAuthorizationFailure(error) }
            if case .server(404, _) = error {
                stopLatch.acknowledge(runID: runId, sessionIdentity: sessionIdentity)
                actionUnavailable = true
                loadGate.invalidate()
                await load()
                await changed()
            }
        } catch {
            stopError = .transport(error.localizedDescription)
        }
    }

    private func beginStopConfirmation() {
        guard canStop else { return }
        confirmStop = true
    }
}

private struct EventRow: View {
    let event: RunEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let time = event.time {
                    Text(time, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)
                }
                Text(event.kind.replacingOccurrences(of: "_", with: " ")).fontWeight(.medium)
                if let verdict = event.guardVerdict {
                    StatusBadge(word: "guard \(verdict)")
                }
            }
            .font(.caption)
            if let command = event.command {
                Text(command).font(.system(.caption, design: .monospaced))
            }
            if let body = event.body {
                Text(body).font(.system(.caption, design: .monospaced)).lineLimit(6)
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 2)
    }
}
