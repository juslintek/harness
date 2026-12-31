import HarnessKit
import SwiftUI

struct MemoryView: View {
    private struct Request: Equatable {
        let query: String
        let revision: Int
    }

    let client: APIClient
    let orgSlug: String
    let isCurrent: () -> Bool
    let refreshAccount: () async -> Void

    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var request = Request(query: "", revision: 0)
    @State private var loaded: Request?
    @State private var notes: [MemoryNoteSummary] = []
    @State private var selectedID: String?
    @State private var phase = Phase.loading

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search notes", text: $query)
                    .accessibilityLabel("Search notes")
                    .focused($searchFocused)
                    .onSubmit(search)
                Button("Search", action: search)
            }
            .padding(12)
            Divider()
            if !isCurrent() {
                EmptyView()
            } else if loaded != request {
                ProgressView().accessibilityLabel("Loading notes")
            } else if phase != .ready {
                PhaseView(phase: phase) { reload(query: request.query) }
            } else if notes.isEmpty {
                ContentUnavailableView(request.query.isEmpty ? "No notes" : "No matching notes", systemImage: "book.closed")
            } else {
                HSplitView {
                    List(notes, selection: $selectedID) { note in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: note.title)
                            Text(verbatim: note.snippet ?? note.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .tag(note.id)
                    }
                    .frame(minWidth: 200, idealWidth: 270)
                    .accessibilityLabel("Memory notes")

                    if let selectedID {
                        MemoryNoteView(client: client, orgSlug: orgSlug, noteID: selectedID,
                                       isCurrent: { isCurrent() && loaded == request && self.selectedID == selectedID },
                                       accessLost: clearAccess)
                            .id(selectedID)
                            .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("Select a note", systemImage: "doc.text")
                            .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .navigationTitle("Memory")
        .task { searchFocused = true }
        .task(id: request) { [request] in await load(request) }
    }

    private func search() {
        reload(query: query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func reload(query: String) {
        request = Request(query: query, revision: request.revision + 1)
    }

    private func load(_ requested: Request) async {
        guard !Task.isCancelled, isCurrent(), request == requested else { return }
        notes = []
        selectedID = nil
        do {
            let fetched = try await client.memoryNotes(orgSlug: orgSlug, query: requested.query)
            guard !Task.isCancelled, isCurrent(), request == requested else { return }
            notes = fetched
            phase = .ready
            loaded = requested
        } catch {
            guard !Task.isCancelled, isCurrent(), request == requested else { return }
            phase = Phase(error)
            loaded = requested
            if deniedMemoryAccess(error) { clearAccess(error) }
        }
    }

    private func clearAccess(_ error: Error) {
        notes = []
        selectedID = nil
        phase = Phase(error)
        Task { await refreshAccount() }
    }
}

private struct MemoryNoteView: View {
    let client: APIClient
    let orgSlug: String
    let noteID: String
    let isCurrent: () -> Bool
    let accessLost: (Error) -> Void

    @State private var note: MemoryNote?
    @State private var phase = Phase.loading
    @State private var revision = 0

    var body: some View {
        Group {
            if !isCurrent() {
                EmptyView()
            } else if let note {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: note.title).font(.title2).accessibilityAddTraits(.isHeader)
                        Text(verbatim: note.path).font(.caption).foregroundStyle(.secondary)
                        Divider()
                        Text(verbatim: note.body)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .accessibilityLabel("Note detail")
            } else {
                PhaseView(phase: phase) { revision += 1 }
            }
        }
        .task(id: revision) { await load() }
    }

    private func load() async {
        guard !Task.isCancelled, isCurrent() else { return }
        phase = .loading
        do {
            let fetched = try await client.memoryNote(orgSlug: orgSlug, id: noteID)
            guard !Task.isCancelled, isCurrent() else { return }
            note = fetched
            phase = .ready
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            if deniedMemoryAccess(error) {
                accessLost(error)
            } else {
                phase = Phase(error)
            }
        }
    }
}

private func deniedMemoryAccess(_ error: Error) -> Bool {
    switch error as? APIError {
    case .unauthorized, .forbidden, .server(status: 404, code: _): true
    default: false
    }
}
