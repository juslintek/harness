import HarnessKit
import SwiftUI

struct RunsView: View {
    let client: APIClient
    @Binding var selection: String?

    @State private var runs: [Run] = []
    @State private var phase = Phase.loading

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
                                       description: Text("A run is one agent working on one job in its own git worktree. It appears here when you assign a task to an agent, mention an agent in chat, or press Run now on a task."))
            }
        }
        .inspector(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let selection {
                RunDetailView(client: client, runId: selection) { await load() }
                    .id(selection)
                    .inspectorColumnWidth(min: 320, ideal: 440, max: 700)
            }
        }
        .navigationTitle("Runs")
        .navigationSubtitle(runs.isEmpty ? "" : summary)
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                .keyboardShortcut("r")
        }
        .task {
            await load()
            await client.watch(topic: "runs") { _ in await load() }
        }
    }

    private func load() async {
        do {
            runs = try await client.runs()
            phase = .ready
        } catch {
            if !Task.isCancelled { phase = Phase(error) }
        }
    }
}

struct RunDetailView: View {
    let client: APIClient
    let runId: String
    /// Called after a kill so the list behind the inspector updates.
    let changed: () async -> Void

    @State private var run: Run?
    @State private var events: [RunEvent] = []
    @State private var phase = Phase.loading
    @State private var refreshError: String?
    @State private var confirmStop = false
    @State private var stopError: APIError?
    @State private var stopping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let run {
                HStack {
                    Text(runLabel(run.id)).font(.title3.monospaced()).help(run.id).textSelection(.enabled)
                    StatusBadge(word: run.state)
                    Spacer()
                    if run.isLive && refreshError == nil {
                        Button("Stop run", role: .destructive) { confirmStop = true }
                            .disabled(stopping)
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
                        StepUpNotice(url: url)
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
            await client.watch(topic: "run:\(runId)") { _ in await load() }
        }
    }

    /// Fetches only the events after the last rowid held, so a frame costs one small request.
    private func load() async {
        do {
            let detail = try await client.run(id: runId, after: events.last?.rowid ?? 0)
            run = detail.run
            let known = Set(events.map(\.rowid))
            events += detail.events.filter { !known.contains($0.rowid) }
            refreshError = nil
            phase = .ready
        } catch {
            if !Task.isCancelled {
                if run == nil {
                    phase = Phase(error)
                } else {
                    refreshError = error.localizedDescription
                }
            }
        }
    }

    private func stop() async {
        stopping = true
        stopError = nil
        defer { stopping = false }
        do {
            try await client.killRun(id: runId)
            await load()
            await changed()
        } catch let error as APIError {
            stopError = error
        } catch {
            stopError = .transport(error.localizedDescription)
        }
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
