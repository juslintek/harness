import HarnessKit
import SwiftUI

struct NowView: View {
    let client: APIClient
    let orgSlug: String
    let isCurrent: () -> Bool
    let onUnauthorized: () async -> Void

    @State private var phase = Phase.loading
    @State private var wakeups: [Wakeup] = []
    @State private var retry = 0

    private var working: [Wakeup] {
        wakeups.filter { $0.status == .started }
            .sorted { ($0.startedAt ?? $0.createdAt) > ($1.startedAt ?? $1.createdAt) }
    }

    private var queued: [Wakeup] {
        wakeups.filter { $0.status == .pending }.sorted { $0.createdAt < $1.createdAt }
    }

    private var finished: [Wakeup] {
        wakeups.filter { [.done, .failed, .skipped].contains($0.status) }
            .sorted { ($0.endedAt ?? $0.createdAt) > ($1.endedAt ?? $1.createdAt) }
    }

    var body: some View {
        Group {
            if !isCurrent() {
                EmptyView()
            } else if phase != .ready {
                PhaseView(phase: phase) { retry += 1 }
            } else if wakeups.isEmpty {
                ContentUnavailableView("No agent activity", systemImage: "clock")
            } else {
                List {
                    section("Working", wakeups: working)
                    section("Queued", wakeups: queued)
                    section("Recent outcomes", wakeups: finished)
                }
                .accessibilityLabel("Agent activity")
            }
        }
        .navigationTitle("Now")
        .task(id: retry) {
            phase = .loading
            while await load() {
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
            }
        }
    }

    private func section(_ title: String, wakeups: [Wakeup]) -> some View {
        Section(title) {
            ForEach(wakeups) { wakeup in
                VStack(alignment: .leading) {
                    Text(wakeup.reason.replacingOccurrences(of: "_", with: " ").capitalized)
                    HStack {
                        if let number = wakeup.taskNumber { Text("Task #\(number)") }
                        if let channel = wakeup.channelName { Text(channel) }
                        if [.done, .failed, .skipped].contains(wakeup.status) {
                            Text(wakeup.status.rawValue.capitalized)
                        }
                        let milliseconds = wakeup.endedAt ?? wakeup.startedAt ?? wakeup.createdAt
                        Text(Date(timeIntervalSince1970: Double(milliseconds) / 1000), format: .dateTime.month().day().hour().minute())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func load() async -> Bool {
        guard !Task.isCancelled, isCurrent() else { return false }
        do {
            let fetched = try await client.wakeups(orgSlug: orgSlug)
            guard !Task.isCancelled, isCurrent() else { return false }
            wakeups = fetched
            phase = .ready
            return true
        } catch {
            guard !Task.isCancelled, isCurrent() else { return false }
            wakeups = []
            phase = Phase(error)
            if error as? APIError == .unauthorized {
                await onUnauthorized()
            }
            return false
        }
    }
}
