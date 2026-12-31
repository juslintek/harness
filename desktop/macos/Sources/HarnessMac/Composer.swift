import AppKit
import HarnessKit
import SwiftUI

struct MentionQuery {
    let range: NSRange
    let prefix: String

    init?(_ text: String, selection: NSRange) {
        let draft = text as NSString
        guard selection.length == 0, selection.location <= draft.length else { return nil }
        let leading = draft.substring(to: selection.location)
        let match = (leading as NSString).range(
            of: #"(?<![A-Za-z0-9_@.-])@[a-z0-9_-]*$"#,
            options: .regularExpression
        )
        guard match.location != NSNotFound, NSMaxRange(match) == selection.location else { return nil }
        let trailing = draft.substring(from: selection.location) as NSString
        let suffix = trailing.range(of: #"^[a-z0-9_-]+"#, options: .regularExpression)
        range = NSRange(location: match.location, length: match.length + (suffix.location == NSNotFound ? 0 : suffix.length))
        prefix = String((leading as NSString).substring(with: match).dropFirst())
    }

    func suggestions(from members: [ChatMember]) -> [ChatMember] {
        let byHandle = Dictionary(grouping: members, by: \.handle)
        return Array(members.filter { $0.handle.hasPrefix(prefix) && byHandle[$0.handle]?.count == 1 }.prefix(8))
    }

    func inserting(_ handle: String, into draft: String) -> (String, NSRange) {
        let token = "@\(handle)"
        let text = draft as NSString
        let replacement = NSMaxRange(range) < text.length &&
            text.substring(from: NSMaxRange(range)).first?.isWhitespace == true ? token : token + " "
        return (text.replacingCharacters(in: range, with: replacement),
                NSRange(location: range.location + replacement.utf16.count, length: 0))
    }
}

struct Composer: View {
    let label: String
    let members: [ChatMember]
    let membersPhase: Phase
    let retryMembers: () -> Void
    let initialBody: String?
    let cancel: (() -> Void)?
    let send: (String) async throws -> Void

    @State private var text: String
    @State private var selection: NSRange
    @State private var pendingBody: String?
    @State private var error: String?
    @State private var activeOption = 0
    @State private var dismissed = false

    init(label: String, members: [ChatMember], membersPhase: Phase, retryMembers: @escaping () -> Void,
         initialBody: String? = nil, cancel: (() -> Void)? = nil, send: @escaping (String) async throws -> Void) {
        self.label = label
        self.members = members
        self.membersPhase = membersPhase
        self.retryMembers = retryMembers
        self.initialBody = initialBody
        self.cancel = cancel
        self.send = send
        _text = State(initialValue: initialBody ?? "")
        _selection = State(initialValue: NSRange(location: initialBody?.utf16.count ?? 0, length: 0))
        _dismissed = State(initialValue: initialBody != nil)
    }

    private var canSubmit: Bool { pendingBody == nil && !trimmed.isEmpty && text != initialBody }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var mention: MentionQuery? { dismissed ? nil : MentionQuery(text, selection: selection) }

    private var options: [ChatMember] {
        guard let mention else { return [] }
        return mention.suggestions(from: members)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if mention != nil {
                switch membersPhase {
                case .ready: EmptyView()
                case .loading: ProgressView().accessibilityLabel("Loading mention suggestions")
                case .unavailable: Text("Mention suggestions are unavailable on this backend.").font(.caption)
                case .failed(let message):
                    HStack {
                        Text(message).font(.caption)
                        Button("Retry Mention Suggestions", action: retryMembers)
                    }
                }
            }
            if !options.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { index, member in
                        Button {
                            insert(member)
                        } label: {
                            HStack {
                                Text("@\(member.handle)").monospaced()
                                Text(member.displayName)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(index == activeOption ? Color.accentColor.opacity(0.18) : .clear)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(index == activeOption ? .isSelected : [])
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Mention suggestions")
            }
            HStack(alignment: .bottom) {
                PlainChatEditor(text: text, selection: selection, editable: pendingBody == nil, label: label,
                                onChange: updateDraft, onCommand: handle)
                    .frame(height: 60)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text(label).foregroundStyle(.secondary).padding(5).allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                if initialBody == nil {
                    Button("Send", systemImage: "paperplane", action: submit)
                        .labelStyle(.iconOnly)
                        .disabled(!canSubmit)
                }
            }
            if let cancel {
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel, action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .disabled(pendingBody != nil)
                    Button("Save Changes", action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSubmit)
                }
            }
        }
        .padding(8)
        .interactiveDismissDisabled(pendingBody != nil)
        .task(id: pendingBody) {
            guard let body = pendingBody else { return }
            do {
                try Task.checkCancellation()
                try await send(body)
                try Task.checkCancellation()
                text = ""
                selection = NSRange(location: 0, length: 0)
                error = nil
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    self.error = error.localizedDescription
                }
            }
            if !Task.isCancelled { pendingBody = nil }
        }
    }

    private func updateDraft(_ draft: String, _ range: NSRange) {
        guard text != draft || selection != range else { return }
        text = draft
        selection = range
        activeOption = 0
        dismissed = false
    }

    private func insert(_ member: ChatMember) {
        guard let mention, pendingBody == nil else { return }
        (text, selection) = mention.inserting(member.handle, into: text)
        dismissed = true
    }

    private func submit() {
        guard canSubmit else { return }
        pendingBody = initialBody == nil ? trimmed : text
        dismissed = true
    }

    private func handle(_ command: Selector) -> Bool {
        let options = self.options
        if !options.isEmpty {
            let index = min(activeOption, options.count - 1)
            switch command {
            case #selector(NSResponder.moveDown(_:)): activeOption = (index + 1) % options.count
            case #selector(NSResponder.moveUp(_:)): activeOption = (index + options.count - 1) % options.count
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                insert(options[index])
            case #selector(NSResponder.cancelOperation(_:)): dismissed = true
            default: return false
            }
            return true
        }
        guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
        submit()
        return true
    }
}

private struct PlainChatEditor: NSViewRepresentable {
    let text: String
    let selection: NSRange
    let editable: Bool
    let label: String
    let onChange: (String, NSRange) -> Void
    let onCommand: (Selector) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.textContainerInset = NSSize(width: 0, height: 5)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        context.coordinator.updating = true
        defer { context.coordinator.updating = false }
        editor.setAccessibilityLabel(label)
        editor.isEditable = editable
        guard !editor.hasMarkedText() else { return }
        if editor.string != text { editor.string = text }
        if editor.selectedRange() != selection {
            editor.setSelectedRange(selection)
            editor.scrollRangeToVisible(selection)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PlainChatEditor
        var updating = false

        init(_ parent: PlainChatEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) { changed(notification) }
        func textViewDidChangeSelection(_ notification: Notification) { changed(notification) }

        private func changed(_ notification: Notification) {
            guard !updating, let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            parent.onChange(editor.string, editor.selectedRange())
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard textView.isEditable, !textView.hasMarkedText() else { return false }
            if commandSelector == #selector(NSResponder.insertNewline(_:)),
               NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            return parent.onCommand(commandSelector)
        }
    }
}
