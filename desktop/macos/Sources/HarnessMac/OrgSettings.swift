import HarnessKit
import SwiftUI

struct OrgSettingsView: View {
    let client: APIClient
    let org: Org
    let isCurrent: () -> Bool
    let refreshAccount: () async -> Void

    @State private var detail: OrgDetail?
    @State private var phase = Phase.loading
    @State private var loadID = UUID()
    @State private var teamName = ""
    @State private var pendingTeam: String?
    @State private var createError: String?
    @State private var pendingTeamMember: (teamId: String, memberId: String)?
    @State private var teamMemberError: String?
    @State private var teamMemberNotice: String?

    private var trimmedName: String { teamName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSaving: Bool { pendingTeam != nil || pendingTeamMember != nil }
    private var canSubmit: Bool {
        detail?.me.role.canCreateTeam == true && !isSaving && (1...80).contains(trimmedName.utf16.count)
    }

    var body: some View {
        Group {
            if isCurrent() {
                if let detail {
                    sections(detail)
                } else {
                    PhaseView(phase: phase, retry: refresh)
                }
            }
        }
        .navigationTitle("Organisation Settings")
        .navigationSubtitle(org.name)
        .toolbar {
            Button("Refresh Settings", systemImage: "arrow.clockwise", action: refresh)
                .disabled(isSaving || phase == .loading)
        }
        .task(id: loadID) { await load() }
        .task(id: pendingTeam) { [pendingTeam] in
            if let pendingTeam { await createTeam(pendingTeam) }
        }
        .task(id: pendingTeamMember.map { "\($0.teamId):\($0.memberId)" }) { [pendingTeamMember] in
            if let pendingTeamMember { await addTeamMember(teamId: pendingTeamMember.teamId, memberId: pendingTeamMember.memberId) }
        }
    }

    private func sections(_ detail: OrgDetail) -> some View {
        List {
            Section("Members") {
                if detail.members.isEmpty { Text("No members").foregroundStyle(.secondary) }
                ForEach(detail.members) { member in
                    LabeledContent {
                        Text(member.role.rawValue.capitalized)
                    } label: {
                        Text(member.displayName)
                        Text("@\(member.handle) · \(member.kind.capitalized)")
                    }
                }
            }
            Section("Teams") {
                if detail.teams.isEmpty { Text("No teams").foregroundStyle(.secondary) }
                ForEach(detail.teams) { team in
                    HStack {
                        Text(team.name)
                        Spacer()
                        if detail.me.role.canCreateTeam {
                            Menu("Add member") {
                                ForEach(detail.members) { member in
                                    Button("\(member.displayName) @\(member.handle)") {
                                        submitTeamMember(teamId: team.id, memberId: member.id)
                                    }
                                    .disabled(isSaving)
                                }
                            }
                            .disabled(isSaving)
                            .accessibilityLabel("Add member to \(team.name)")
                        }
                    }
                }
                if detail.me.role.canCreateTeam {
                    HStack {
                        TextField("New team name", text: $teamName)
                            .disabled(pendingTeam != nil)
                            .onSubmit(submit)
                        Button("Create Team", action: submit)
                            .disabled(!canSubmit)
                    }
                    if let createError { Text(createError).foregroundStyle(.red) }
                    if let teamMemberError { Text(teamMemberError).foregroundStyle(.red) }
                    if let teamMemberNotice { Text(teamMemberNotice).foregroundStyle(.green) }
                }
            }
            Section("Positions") {
                if detail.positions.isEmpty { Text("No positions").foregroundStyle(.secondary) }
                ForEach(detail.positions) { position in
                    LabeledContent {
                        if let team = detail.teams.first(where: { $0.id == position.teamId }) {
                            Text(team.name)
                        }
                    } label: {
                        Text(position.title)
                        let member = detail.members.first { $0.id == position.memberId }
                        Text("\(member?.displayName ?? "Vacant")\(position.isManager ? " · Manager" : "")")
                    }
                }
            }
            Section("Projects") {
                if detail.projects.isEmpty { Text("No projects").foregroundStyle(.secondary) }
                ForEach(detail.projects) { project in
                    LabeledContent(project.name, value: project.key)
                }
            }
        }
    }

    private func refresh() {
        guard isCurrent(), !isSaving else { return }
        detail = nil
        phase = .loading
        loadID = UUID()
    }

    private func load() async {
        guard !Task.isCancelled, isCurrent() else { return }
        detail = nil
        phase = .loading
        do {
            let fetched = try await client.orgDetail(orgSlug: org.slug)
            guard !Task.isCancelled, isCurrent() else { return }
            guard fetched.org.id == org.id else { throw APIError.decoding("Wrong organisation") }
            detail = fetched
            phase = .ready
            if !fetched.me.role.canCreateTeam { clearDraft() }
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            phase = Phase(error)
            if lostAccess(error) {
                clearDraft()
                await refreshAccount()
            }
        }
    }

    private func submit() {
        guard isCurrent(), canSubmit else { return }
        createError = nil
        pendingTeam = trimmedName
    }

    private func createTeam(_ name: String) async {
        guard !Task.isCancelled, isCurrent(), detail?.me.role.canCreateTeam == true else { return }
        defer { pendingTeam = nil }
        do {
            _ = try await client.createTeam(orgSlug: org.slug, name: name)
            guard !Task.isCancelled, isCurrent() else { return }
            clearTeamDraft()
            await load()
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            if lostAccess(error) {
                detail = nil
                phase = .loading
                clearDraft()
                await refreshAccount()
                await load()
            } else {
                createError = error.localizedDescription
            }
        }
    }

    private func clearDraft() {
        clearTeamDraft()
        teamMemberError = nil
        teamMemberNotice = nil
    }

    private func clearTeamDraft() {
        teamName = ""
        createError = nil
    }

    private func submitTeamMember(teamId: String, memberId: String) {
        guard isCurrent(), detail?.me.role.canCreateTeam == true, !isSaving else { return }
        teamMemberError = nil
        teamMemberNotice = nil
        pendingTeamMember = (teamId, memberId)
    }

    private func addTeamMember(teamId: String, memberId: String) async {
        guard !Task.isCancelled, isCurrent(), detail?.me.role.canCreateTeam == true else { return }
        defer { pendingTeamMember = nil }
        do {
            try await client.addTeamMember(orgSlug: org.slug, teamId: teamId, memberId: memberId)
            guard !Task.isCancelled, isCurrent() else { return }
            if let team = detail?.teams.first(where: { $0.id == teamId }),
               let member = detail?.members.first(where: { $0.id == memberId }) {
                teamMemberNotice = "Added @\(member.handle) to \(team.name)"
            }
            await load()
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            if lostAccess(error) {
                detail = nil
                phase = .loading
                clearDraft()
                await refreshAccount()
                await load()
            } else {
                teamMemberError = error.localizedDescription
            }
        }
    }

    private func lostAccess(_ error: Error) -> Bool {
        switch error as? APIError {
        case .unauthorized, .forbidden, .server(status: 404, code: _): true
        default: false
        }
    }
}
