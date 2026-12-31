import AppKit
import HarnessKit
import SwiftUI

struct ApprovalActionSnapshot {
    private var rows: [String: Approval] = [:]
    private(set) var isCurrent = false

    mutating func confirm(_ approvals: [Approval]) {
        rows = Dictionary(uniqueKeysWithValues: approvals.map { ($0.id, $0) })
        isCurrent = true
    }

    mutating func invalidate() {
        isCurrent = false
    }

    mutating func invalidateAfterConflict(status: Int) -> Bool {
        guard status == 404 || status == 409 else { return false }
        invalidate()
        return true
    }

    mutating func applyDecision(_ approval: Approval) {
        rows[approval.id] = approval
        invalidate()
    }

    func resolve(_ id: String) -> Approval? {
        guard isCurrent else { return nil }
        return rows[id]
    }
}

struct ApprovalsView: View {
    let client: APIClient
    let approvals: [Approval]
    let phase: Phase
    let actionsEnabled: Bool
    let canActNow: () -> Bool
    let reload: () async -> Void
    let applyDecision: (Approval) -> Void
    let invalidateSnapshot: (Int) -> Void
    let resolveApproval: (String) -> Approval?
    let onAuthorizationFailure: (APIError) async -> Void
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
                ApprovalDetail(client: client, approval: approval, actionsEnabled: actionsEnabled,
                               phase: phase, canActNow: canActNow, reload: reload, applyDecision: applyDecision,
                               invalidateSnapshot: invalidateSnapshot, resolveApproval: resolveApproval,
                               onAuthorizationFailure: onAuthorizationFailure, openRun: openRun)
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
    @Environment(AppModel.self) private var app
    let client: APIClient
    let approval: Approval
    let actionsEnabled: Bool
    let phase: Phase
    let canActNow: () -> Bool
    let reload: () async -> Void
    let applyDecision: (Approval) -> Void
    let invalidateSnapshot: (Int) -> Void
    let resolveApproval: (String) -> Approval?
    let onAuthorizationFailure: (APIError) async -> Void
    let openRun: ((String) -> Void)?

    @State private var busy = false
    @State private var error: APIError?
    @State private var result: String?
    @State private var decidedApproval: Approval?

    private var currentApproval: Approval { decidedApproval ?? resolveApproval(approval.id) ?? approval }
    private var canDecideNow: Bool {
        guard let current = resolveApproval(approval.id) else { return false }
        return MonitorActionPolicy.canDecide(current, snapshotCurrent: actionsEnabled,
                                      authorized: canActNow(), busy: busy || app.authorizingInBrowser)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(currentApproval.id).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    StatusBadge(word: currentApproval.isWaiting() ? "waiting for you" : (currentApproval.status == "pending" ? "expired" : currentApproval.status))
                }
                Text(currentApproval.reason ?? "The guard needs a decision.")
                Text(currentApproval.command)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                if case .failed(let message) = phase {
                    HStack {
                        Notice(title: "Approval data may be out of date", message: message, isError: true)
                        Button("Retry") { Task { await reload() } }
                    }
                }
                HStack {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(currentApproval.command, forType: .string)
                    }
                    if let openRun {
                        Button("Open run \(runLabel(approval.runId))") { openRun(approval.runId) }
                    }
                }
                if currentApproval.isWaiting() {
                    Text("Expires at \(currentApproval.expires.formatted(date: .omitted, time: .standard))")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Button("Deny") { Task { await decide(false) } }
                        Button("Approve command") { Task { await decide(true) } }
                            .buttonStyle(.borderedProminent)
                    }
                    .disabled(!canDecideNow)
                    if !actionsEnabled {
                        Text("Refresh the monitor before deciding.").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Deciding may ask you to verify this session in the browser.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let decided = currentApproval.decided {
                    Text("\(currentApproval.status.capitalized) by \(currentApproval.decidedBy ?? "unknown") at \(decided.formatted(date: .omitted, time: .standard))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let result { Notice(title: result) }
                if let error {
                    if error == .stepUpRequired, let url = URL(string: "\(client.origin)/#/approvals/\(currentApproval.id)") {
                        StepUpNotice(client: client, url: url, canActNow: { canDecideNow })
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
        guard canDecideNow, let current = resolveApproval(approval.id), current.isWaiting() else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let decided = try await client.decideApproval(id: current.id, approve: approve)
            decidedApproval = decided
            applyDecision(decided)
            result = "\(decided.status.capitalized) \(decided.command)"
            await reload()
        } catch let failure as APIError {
            error = failure
            if failure == .unauthorized || failure == .forbidden {
                await onAuthorizationFailure(failure)
            } else if case .server(let status, _) = failure, status == 404 || status == 409 {
                result = nil
                invalidateSnapshot(status)
                await reload()
            }
        } catch {
            self.error = .transport(error.localizedDescription)
        }
    }
}
