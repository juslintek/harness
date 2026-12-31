import HarnessKit
import SwiftUI

struct LogsView: View {
    private struct Search: Equatable {
        let id = UUID()
        let query: String
    }

    private struct RunMatches: Identifiable {
        let id: String?
        let hits: [LogSearchHit]
    }

    let client: APIClient
    let sessionGeneration: UInt64
    let isAuthorized: () -> Bool
    let onAuthorizationFailure: (APIError) async -> Void

    @FocusState private var queryFocused: Bool
    @State private var query = ""
    @State private var search: Search?
    @State private var phase = Phase.loading
    @State private var matches: [RunMatches] = []
    @State private var loadGate = MonitorLoadGate()

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSearch: Bool { !trimmedQuery.isEmpty && trimmedQuery.utf16.count <= 200 }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search run events", text: $query, prompt: Text("Command, message or rule"))
                    .accessibilityLabel("Search run events")
                    .focused($queryFocused)
                    .onSubmit(submit)
                    .onChange(of: query) { _, edited in
                        guard search?.query != edited else { return }
                        search = nil
                        matches = []
                    }
                Button("Search", action: submit)
                    .disabled(!canSearch)
            }
            .padding(12)

            if trimmedQuery.utf16.count > 200 {
                Text("Use 200 characters or fewer.")
                    .foregroundStyle(.secondary)
            }

            if search?.query != query {
                ContentUnavailableView("Search run events", systemImage: "doc.text.magnifyingglass",
                                       description: Text("Search commands, agent messages and guard decisions across this instance."))
            } else if phase != .ready {
                PhaseView(phase: phase, retry: submit)
            } else if matches.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass")
            } else {
                List(matches) { run in
                    Section {
                        ForEach(run.hits) { hit in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(hit.kind.replacingOccurrences(of: "_", with: " ").capitalized)
                                    Text(hit.time, format: .dateTime.year().month().day().hour().minute().second())
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                Text(hit.snippet)
                                    .font(hit.kind == "tool_call" ? .body.monospaced() : .body)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 4)
                        }
                    } header: {
                        Text(run.id.map { "Run \($0)" } ?? "No run")
                    }
                }
                .accessibilityLabel("Search results")
            }
        }
        .navigationTitle("Logs")
        .task { queryFocused = true }
        .task(id: search?.id) { [search] in
            if let search { await load(search) }
        }
    }

    private func submit() {
        guard canSearch, isAuthorized() else { return }
        phase = .loading
        matches = []
        search = Search(query: query)
    }

    private func load(_ requested: Search) async {
        guard !Task.isCancelled, isAuthorized(), search == requested, query == requested.query else { return }
        let request = loadGate.begin(sessionGeneration: sessionGeneration)
        do {
            let hits = try await client.searchLogs(requested.query)
            guard !Task.isCancelled, isAuthorized(), search == requested, query == requested.query,
                  loadGate.authorize(request, currentSessionGeneration: sessionGeneration) else { return }
            let newestFirst = hits.sorted { ($0.ts, $0.rowid) > ($1.ts, $1.rowid) }
            let byRun = Dictionary(grouping: newestFirst, by: \.runId)
            matches = byRun.map { RunMatches(id: $0.key, hits: $0.value) }.sorted {
                let first = $0.hits[0]
                let second = $1.hits[0]
                return (first.ts, first.rowid) > (second.ts, second.rowid)
            }
            phase = .ready
        } catch let failure as APIError where failure == .unauthorized || failure == .forbidden {
            guard isAuthorized(), loadGate.deny(request, currentSessionGeneration: sessionGeneration) else { return }
            search = nil
            matches = []
            // The account refresh must outlive the search task when the pane closes.
            Task { await onAuthorizationFailure(failure) }
        } catch {
            guard !Task.isCancelled, isAuthorized(), search == requested, query == requested.query,
                  loadGate.accepts(request, currentSessionGeneration: sessionGeneration) else { return }
            phase = Phase(error)
        }
    }
}
