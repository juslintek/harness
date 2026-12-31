import HarnessKit
import SwiftUI

struct UsageView: View {
    private enum Range: Int, CaseIterable {
        case week = 7, month = 30, all = 0

        var label: String {
            switch self {
            case .week: "Last 7 days"
            case .month: "Last 30 days"
            case .all: "All time"
            }
        }

        var since: Date? {
            self == .all ? nil : Date().addingTimeInterval(-Double(rawValue) * 86_400)
        }
    }

    private struct Filters: Equatable {
        var grouping: UsageGrouping = .agent
        var range: Range = .week
    }

    private struct Entry: Identifiable {
        let id: Int
        let usage: UsageSummary
    }

    let client: APIClient
    let sessionGeneration: UInt64
    let isAuthorized: () -> Bool
    let onAuthorizationFailure: (APIError) async -> Void

    @State private var filters = Filters()
    @State private var phase = Phase.loading
    @State private var loadedFilters: Filters?
    @State private var entries: [Entry] = []
    @State private var refresh = 0
    @State private var loadGate = MonitorLoadGate()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Group by", selection: $filters.grouping) {
                    ForEach(UsageGrouping.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                Picker("Range", selection: $filters.range) {
                    ForEach(Range.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Spacer()
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)

            if loadedFilters == filters && !entries.isEmpty {
                if case .failed(let message) = phase {
                    Notice(title: "Could not refresh usage", message: message, isError: true)
                        .padding(.horizontal, 12)
                }
                Table(entries) {
                    TableColumn(filters.grouping.rawValue.capitalized) {
                        Text($0.usage.key).lineLimit(1).help($0.usage.key)
                    }.width(84)
                    TableColumn("Input") { Text($0.usage.inputTokens, format: .number) }.width(40)
                    TableColumn("Output") { Text($0.usage.outputTokens, format: .number) }.width(42)
                    TableColumn("Cache read") { Text($0.usage.cacheReadTokens, format: .number) }.width(69)
                    TableColumn("Cache write") { Text($0.usage.cacheWriteTokens, format: .number) }.width(69)
                    TableColumn("Events") { Text($0.usage.events, format: .number) }.width(44)
                    TableColumn("Cost (USD)") { entry in
                        if let cost = entry.usage.reportedCostUsd {
                            Text(cost, format: .currency(code: "USD").precision(.significantDigits(1...4)))
                        } else {
                            Text("Unknown").foregroundStyle(.secondary)
                        }
                    }.width(80)
                }
            } else if loadedFilters == filters && phase == .ready {
                ContentUnavailableView("No usage in this period", systemImage: "chart.bar",
                                       description: Text("Usage appears when the backend records tokens or cost."))
            } else {
                PhaseView(phase: loadedFilters == filters ? phase : .loading, retry: reload)
            }
        }
        .navigationTitle("Usage")
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise", action: reload)
                .keyboardShortcut("r")
        }
        .task(id: [filters.grouping.rawValue, String(filters.range.rawValue), String(refresh)]) {
            await load(filters)
        }
    }

    private func reload() { refresh &+= 1 }

    private func load(_ requested: Filters) async {
        guard !Task.isCancelled, isAuthorized(), requested == filters else { return }
        if loadedFilters != requested || entries.isEmpty { phase = .loading }
        let request = loadGate.begin(sessionGeneration: sessionGeneration)
        do {
            let usage = try await client.usage(by: requested.grouping, since: requested.range.since)
            guard !Task.isCancelled, isAuthorized(), requested == filters,
                  loadGate.authorize(request, currentSessionGeneration: sessionGeneration) else { return }
            entries = usage.enumerated().map { Entry(id: $0.offset, usage: $0.element) }
            loadedFilters = requested
            phase = .ready
        } catch let failure as APIError where failure == .unauthorized || failure == .forbidden {
            guard isAuthorized(), loadGate.deny(request, currentSessionGeneration: sessionGeneration) else { return }
            entries = []
            loadedFilters = requested
            phase = Phase(failure)
            await onAuthorizationFailure(failure)
        } catch {
            guard !Task.isCancelled, isAuthorized(), requested == filters,
                  loadGate.accepts(request, currentSessionGeneration: sessionGeneration) else { return }
            if loadedFilters != requested || error as? APIError == .notImplemented { entries = [] }
            loadedFilters = requested
            phase = Phase(error)
        }
    }
}
