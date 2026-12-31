import HarnessKit
import SwiftUI

struct PolicyProposalsView: View {
    private struct Request: Equatable {
        let status: PolicyProposal.Status
        let revision = UUID()
    }

    let client: APIClient
    let orgSlug: String
    let isCurrent: () -> Bool
    let refreshAccount: () async -> Void

    @State private var request = Request(status: .open)
    @State private var loaded: Request?
    @State private var proposals: [PolicyProposal] = []
    @State private var phase = Phase.loading

    var body: some View {
        VStack(spacing: 0) {
            Picker("Status", selection: Binding(get: { request.status }, set: select)) {
                ForEach(PolicyProposal.Status.allCases, id: \.self) { status in
                    Text(status.rawValue.capitalized).tag(status)
                }
            }
            .pickerStyle(.segmented)
            .padding(12)
            Divider()
            if !isCurrent() {
                EmptyView()
            } else if loaded != request {
                ProgressView().accessibilityLabel("Loading policy proposals")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if phase != .ready {
                PhaseView(phase: phase) { request = Request(status: request.status) }
            } else if proposals.isEmpty {
                ContentUnavailableView("No \(request.status.rawValue) proposals", systemImage: "doc.badge.ellipsis")
            } else {
                List(proposals) { proposal in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: proposal.key).font(.headline)
                        Text("Target: \(proposal.targetId)")
                        HStack(spacing: 4) {
                            Text("Proposed value:")
                            valueText(proposal.value)
                        }
                        Text(proposal.status.rawValue.capitalized)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !proposal.reason.isEmpty {
                            Text(verbatim: proposal.reason)
                        }
                        if let reason = proposal.decisionReason, !reason.isEmpty {
                            Text("Decision reason: \(reason)")
                                .foregroundStyle(.secondary)
                        }
                        Text(Date(timeIntervalSince1970: Double(proposal.createdAt) / 1000), format: .dateTime.month().day().hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .accessibilityLabel("Policy proposals")
            }
        }
        .navigationTitle("Policy Proposals")
        .task(id: request) { [request] in await load(request) }
    }

    private func valueText(_ value: PolicyProposal.Value?) -> Text {
        switch value {
        case .text(let text): Text(verbatim: text)
        case .number(let number): Text(number, format: .number.grouping(.never))
        case .flag(let flag): flag ? Text("True") : Text("False")
        case .list(let values): values.isEmpty ? Text("Empty list") : Text(verbatim: values.joined(separator: ", "))
        case .unsupported: Text("Unsupported value")
        case nil: Text("None")
        }
    }

    private func select(_ status: PolicyProposal.Status) {
        guard status != request.status else { return }
        request = Request(status: status)
    }

    private func load(_ requested: Request) async {
        guard !Task.isCancelled, isCurrent(), request == requested else { return }
        proposals = []
        do {
            let fetched = try await client.policyProposals(orgSlug: orgSlug, status: requested.status)
            guard !Task.isCancelled, isCurrent(), request == requested else { return }
            proposals = fetched
            phase = .ready
            loaded = requested
        } catch {
            guard !Task.isCancelled, isCurrent(), request == requested else { return }
            phase = Phase(error)
            loaded = requested
            switch error as? APIError {
            case .unauthorized, .forbidden, .server(status: 404, code: _):
                await refreshAccount()
            default:
                break
            }
        }
    }
}
