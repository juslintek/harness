import AppKit
import HarnessKit
import SwiftUI

struct ApprovalsView: View {
    let client: APIClient
    let approvals: [Approval]
    let phase: Phase
    let reload: () async -> Void
    /// nil when the user cannot open runs (only instance admins can).
    let openRun: ((String) -> Void)?

    private enum Tab: String { case waiting = "Waiting", decided = "Decided" }

    @State private var tab = Tab.waiting
    @State private var selection: String?

    private var waiting: [Approval] { approvals.filter { $0.isWaiting() }.sorted { $0.expiresAt < $1.expiresAt } }
    private var decided: [Approval] {
        approvals.filter { !$0.isWaiting() }.sorted { ($0.decidedAt ?? $0.expiresAt) > ($1.decidedAt ?? $1.expiresAt) }
    }
    private var shown: [Approval] { tab == .waiting ? waiting : decided }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Show", selection: $tab) {
                Text("Waiting (\(waiting.count))").tag(Tab.waiting)
                Text("Decided").tag(Tab.decided)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)
            Text(tab == .waiting
                 ? "Instance admins and org owners or admins can decide. Soonest to expire first. If nobody decides in time, the request expires and the agent is told no."
                 : "Newest first. Approved, denied and expired requests stay here.")
                .font(.callout).foregroundStyle(.secondary)
            Table(shown, selection: $selection) {
                TableColumn("Status") { StatusBadge(word: $0.isWaiting() ? "waiting for you" : ($0.status == "pending" ? "expired" : $0.status)) }
                    .width(min: 110, ideal: 130)
                TableColumn("Command") { Text($0.command).font(.system(.body, design: .monospaced)).lineLimit(1) }
                TableColumn("Run") { Text(runLabel($0.runId)).font(.system(.body, design: .monospaced)).help($0.runId) }
                    .width(min: 70, ideal: 80)
                TableColumn(tab == .waiting ? "Expires" : "Decided") { approval in
                    Text(tab == .waiting ? approval.expires : (approval.decided ?? approval.expires),
                         format: .dateTime.hour().minute().second())
                }
                .width(min: 70, ideal: 80)
                TableColumn("By") { Text($0.decidedBy.map { $0.replacingOccurrences(of: "user:", with: "") } ?? "") }
                    .width(min: 60, ideal: 120)
            }
            .overlay {
                if phase != .ready {
                    PhaseView(phase: phase) { Task { await reload() } }
                } else if shown.isEmpty {
                    empty
                }
            }
        }
        .padding()
        .inspector(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let selection, let approval = approvals.first(where: { $0.id == selection }) {
                ApprovalDetail(client: client, approval: approval, reload: reload, openRun: openRun)
                    .id(approval.id)
                    .inspectorColumnWidth(min: 300, ideal: 380, max: 600)
            }
        }
        .navigationTitle("Approvals")
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                .keyboardShortcut("r")
        }
    }

    @ViewBuilder private var empty: some View {
        if tab == .waiting {
            ContentUnavailableView {
                Label("No agent is waiting for you", systemImage: "checkmark.shield")
            } description: {
                Text("When an agent wants to run a command the guard does not allow by itself, the request shows here and in the sidebar count.")
            } actions: {
                Button("See decided approvals") { tab = .decided }
            }
        } else {
            ContentUnavailableView("Nothing decided yet", systemImage: "checkmark.shield",
                                   description: Text("Approved, denied and expired requests appear here."))
        }
    }
}

private struct ApprovalDetail: View {
    let client: APIClient
    let approval: Approval
    let reload: () async -> Void
    let openRun: ((String) -> Void)?

    @State private var busy = false
    @State private var error: APIError?
    @State private var result: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(approval.id).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    StatusBadge(word: approval.isWaiting() ? "waiting for you" : (approval.status == "pending" ? "expired" : approval.status))
                }
                Text(approval.reason ?? "The guard needs a decision.")
                Text(approval.command)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                HStack {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(approval.command, forType: .string)
                    }
                    if let openRun {
                        Button("Open run \(runLabel(approval.runId))") { openRun(approval.runId) }
                    }
                }
                if approval.isWaiting() {
                    Text("Expires at \(approval.expires.formatted(date: .omitted, time: .standard))")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Button("Deny") { Task { await decide(false) } }
                        Button("Approve command") { Task { await decide(true) } }
                            .buttonStyle(.borderedProminent)
                    }
                    .disabled(busy)
                    Text("Deciding asks for a passkey check, which this app cannot do yet.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let decided = approval.decided {
                    Text("\(approval.status.capitalized) by \(approval.decidedBy ?? "unknown") at \(decided.formatted(date: .omitted, time: .standard))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let result { Notice(title: result) }
                if let error {
                    if error == .stepUpRequired, let url = URL(string: "\(client.origin)/#/approvals/\(approval.id)") {
                        StepUpNotice(url: url)
                    } else if case .instanceAdminRequired(let reason) = error {
                        Notice(title: "Only an instance admin can decide this one",
                               message: "The server answered: \(reason). Ask an instance admin.", isError: true)
                    } else {
                        Notice(title: "Could not decide", message: error.localizedDescription, isError: true)
                    }
                }
            }
            .padding()
        }
    }

    private func decide(_ approve: Bool) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let decided = try await client.decideApproval(id: approval.id, approve: approve)
            result = "\(decided.status.capitalized) \(decided.command)"
            await reload()
        } catch let failure as APIError {
            error = failure
            // A 409 means someone else decided first; the list should show that.
            if case .server(409, _) = failure { await reload() }
        } catch {
            self.error = .transport(error.localizedDescription)
        }
    }
}
