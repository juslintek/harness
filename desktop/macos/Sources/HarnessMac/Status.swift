import AppKit
import HarnessKit
import SwiftUI

/// The status is always a word; the colour only backs it up.
struct StatusBadge: View {
    let word: String

    private var tint: Color {
        switch word {
        case "starting", "running", "in_progress": .blue
        case "completed", "done", "approved": .green
        case "pending", "waiting for you", "in_review": .orange
        case "failed", "killed", "blocked", "denied": .red
        default: .secondary
        }
    }

    var body: some View {
        Text(word.replacingOccurrences(of: "_", with: " "))
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
            .foregroundStyle(tint)
            .help(word)
    }
}

/// A result line: title and body, no icon.
struct Notice: View {
    let title: String
    var message: String?
    var isError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout.weight(.semibold))
            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
        }
        .textSelection(.enabled)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((isError ? Color.red : Color.secondary).opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct StepUpNotice: View {
    @Environment(AppModel.self) private var app
    let client: APIClient
    let url: URL
    let canActNow: () -> Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Notice(title: "This needs a passkey check",
                   message: "Verify this session in the browser, then return and choose the action again.",
                   isError: true)
            HStack {
                Button("Verify in Browser") {
                    Task {
                        await app.verifyMonitorAction(client: client, canActNow: canActNow,
                                                      openBrowser: openSystemBrowser)
                    }
                }
                .disabled(app.authorizingInBrowser || !canActNow())
                Button("Open in Browser") { NSWorkspace.shared.open(url) }
            }
            if app.authorizingInBrowser {
                ProgressView("Waiting for browser verification").controlSize(.small)
                Button("Cancel Browser Verification") { app.cancelBrowserAuthorization() }
            }
            if let message = app.errorMessage {
                Notice(title: "Browser verification", message: message, isError: true)
            }
        }
    }
}

/// Short, stable display form of a run id; the full id stays in the tooltip.
func runLabel(_ id: String) -> String { "r_" + id.suffix(6) }

func formatDuration(_ seconds: TimeInterval) -> String {
    let total = Int(seconds)
    if total < 60 { return "\(total) s" }
    if total < 3600 { return "\(total / 60) m \(total % 60) s" }
    return "\(total / 3600) h \(total % 3600 / 60) m"
}
