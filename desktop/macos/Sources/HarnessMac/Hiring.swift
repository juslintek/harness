import HarnessKit
import SwiftUI

struct HiringView: View {
    let client: APIClient
    let orgSlug: String
    let orgID: String
    let isCurrent: () -> Bool
    let refreshAccount: () async -> Void

    @State private var requests: [HiringRequestSummary] = []
    @State private var selectedID: String?
    @State private var phase = Phase.loading
    @State private var revision = UUID()
    @State private var loaded: UUID?

    var body: some View {
        Group {
            if !isCurrent() {
                EmptyView()
            } else if loaded != revision {
                PhaseView(phase: .loading) {}
            } else if phase != .ready {
                PhaseView(phase: phase, retry: refresh)
            } else if requests.isEmpty {
                ContentUnavailableView("No hiring requests", systemImage: "person.badge.plus")
            } else {
                HSplitView {
                    List(requests, selection: $selectedID) { request in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: request.spec.title)
                            Text(hiringStatus(request.status))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(request.id)
                    }
                    .frame(minWidth: 180, idealWidth: 230)
                    .accessibilityLabel("Hiring requests")

                    if let selectedID {
                        let listRevision = revision
                        HiringDetailView(client: client, orgSlug: orgSlug, orgID: orgID, requestID: selectedID,
                                         isCurrent: {
                                             isCurrent() && revision == listRevision && self.selectedID == selectedID
                                         },
                                         accessLost: clearAccess)
                            .id(selectedID)
                            .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("Select a hiring request", systemImage: "person.badge.plus")
                            .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .navigationTitle("Hiring")
        .toolbar {
            Button(action: refresh) { Label("Refresh hiring requests", systemImage: "arrow.clockwise") }
        }
        .task(id: revision) { [revision] in await load(revision) }
    }

    private func refresh() {
        revision = UUID()
    }

    private func load(_ requested: UUID) async {
        guard !Task.isCancelled, isCurrent(), revision == requested else { return }
        requests = []
        selectedID = nil
        do {
            let fetched = try await client.hiringRequests(orgSlug: orgSlug)
            guard !Task.isCancelled, isCurrent(), revision == requested else { return }
            requests = fetched.filter { $0.orgId == orgID }
            phase = .ready
            loaded = requested
        } catch {
            guard !Task.isCancelled, isCurrent(), revision == requested else { return }
            phase = Phase(error)
            loaded = requested
            if deniedHiringAccess(error) { clearAccess(error) }
        }
    }

    private func clearAccess(_ error: Error) {
        requests = []
        selectedID = nil
        phase = Phase(error)
        Task { await refreshAccount() }
    }
}

private struct HiringDetailView: View {
    let client: APIClient
    let orgSlug: String
    let orgID: String
    let requestID: String
    let isCurrent: () -> Bool
    let accessLost: (Error) -> Void

    @State private var request: HiringRequest?
    @State private var phase = Phase.loading
    @State private var revision = UUID()

    var body: some View {
        Group {
            if !isCurrent() {
                EmptyView()
            } else if let request {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: request.spec.title).font(.title2).accessibilityAddTraits(.isHeader)
                        Text("\(hiringStatus(request.status)) · \(request.spec.specialty)")
                            .foregroundStyle(.secondary)
                        Text(verbatim: request.spec.summary)
                        if !request.spec.mustHave.isEmpty {
                            Text("Requirements: \(request.spec.mustHave.joined(separator: ", "))")
                        }
                        Text("Task types: \(request.spec.taskTypes.joined(separator: ", "))")
                        if !request.reviewers.isEmpty {
                            Text("Reviewers done with follow-ups: \(request.reviewers.filter(\.asked).count) of \(request.reviewers.count)")
                        }
                        if let reason = request.decisionReason, !reason.isEmpty {
                            Text("Decision reason: \(reason)")
                        }
                        if let onboarding = request.onboarding, !onboarding.isEmpty {
                            Text("Onboarding: \(onboarding)")
                        }
                        Divider()
                        Text("Candidates").font(.headline).accessibilityAddTraits(.isHeader)
                        if request.candidates.isEmpty {
                            Text("No candidates yet").foregroundStyle(.secondary)
                        }
                        ForEach(request.candidates) { candidate in
                            candidateDetails(candidate, questions: request.questions)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .textSelection(.enabled)
                }
                .accessibilityLabel("Hiring request detail")
            } else {
                PhaseView(phase: phase) { revision = UUID() }
            }
        }
        .task(id: revision) { await load() }
    }

    private func candidateDetails(_ candidate: HiringRequest.Candidate, questions: [HiringRequest.Question]) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(hiringStatus(candidate.status)).foregroundStyle(.secondary)
                if let card = candidate.profile.card {
                    Text(verbatim: card.summary)
                    if !card.strengths.isEmpty {
                        Text("Strengths: \(card.strengths.joined(separator: ", "))")
                    }
                    if !card.limits.isEmpty {
                        Text("Limits: \(card.limits.joined(separator: ", "))")
                    }
                }
                if let score = candidate.systemScore {
                    Text("System score: \(score, format: .number.precision(.fractionLength(0...2)))")
                }
                if let total = candidate.total {
                    Text("Total score: \(total, format: .number.precision(.fractionLength(0...2)))")
                }
                ForEach(questions.filter { $0.candidateId == nil || $0.candidateId == candidate.id }) { question in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: question.body).font(.subheadline.weight(.semibold))
                        if let answer = candidate.answers.first(where: { $0.questionId == question.id }) {
                            Text(verbatim: answer.body)
                        } else {
                            Text("Awaiting answer").foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(candidate.scorecards, id: \.scorerId) { scorecard in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Fit \(scorecard.fit) · Depth \(scorecard.depth) · Honesty \(scorecard.honesty)")
                            .font(.subheadline.weight(.semibold))
                        if !scorecard.notes.isEmpty {
                            Text(verbatim: scorecard.notes)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(verbatim: [candidate.profile.runtime, candidate.profile.model].compactMap { $0 }.joined(separator: " · "))
        }
    }

    private func load() async {
        guard !Task.isCancelled, isCurrent() else { return }
        phase = .loading
        do {
            let fetched = try await client.hiringRequest(orgSlug: orgSlug, id: requestID)
            guard !Task.isCancelled, isCurrent() else { return }
            guard fetched.orgId == orgID, fetched.id == requestID else {
                accessLost(APIError.server(status: 404, code: "not_found"))
                return
            }
            request = fetched
            phase = .ready
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            if deniedHiringAccess(error) {
                accessLost(error)
            } else {
                phase = Phase(error)
            }
        }
    }
}

private func hiringStatus(_ status: String) -> String {
    switch status {
    case "followups": "Follow-ups"
    case "answering": "Answering follow-ups"
    case "deciding": "Awaiting decision"
    default: status.capitalized
    }
}

private func deniedHiringAccess(_ error: Error) -> Bool {
    switch error as? APIError {
    case .unauthorized, .forbidden, .server(status: 404, code: _): true
    default: false
    }
}
