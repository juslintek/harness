import SwiftUI
import UIKit

public enum RemoteServerTarget: String, CaseIterable, Identifiable, Sendable {
    case macos, linux, windows, android

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .macos: "macOS Service (launchd)"
        case .linux: "Linux Service (systemd)"
        case .windows: "Windows (run inside WSL2 with systemd)"
        case .android: "Android APK (Control-Plane Hub)"
        }
    }

    public var installCommand: String {
        switch self {
        case .macos, .linux:
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh"
        case .windows:
            "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh"
        case .android:
            "Download harness-android-debug.apk from https://github.com/juslintek/harness/releases/latest"
        }
    }

    public var serviceCommand: String {
        switch self {
        case .macos, .linux: "harness service install --port 4100"
        case .windows: "~/.local/bin/harness service install --port 4100"
        case .android: "Open Harness Android app -> Host Control Plane"
        }
    }
}

public struct OnboardingWizardView: View {
    @Bindable var store: AppSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedMode = 0
    @State private var selectedTarget: RemoteServerTarget = .macos
    @State private var localServer: LocalHarnessServer?
    @State private var localPairURI: String?
    @State private var busy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    public init(store: AppSessionStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Harness Setup Wizard")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(StudioNorthTheme.ink)

                    Text("Set up a remote Harness server on Mac/Linux/Windows (WSL2)/Android, connect to an existing server, or start a foreground local hub on this device.")
                        .font(.subheadline)
                        .foregroundStyle(StudioNorthTheme.inkMuted)

                    Picker("Setup Mode", selection: $selectedMode) {
                        Text("Remote Server").tag(0)
                        Text("Connect").tag(1)
                        Text("Local iOS Hub").tag(2)
                    }
                    .pickerStyle(.segmented)

                    if let statusMessage {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(StudioNorthTheme.ink)
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if selectedMode == 0 {
                        remoteSetupCard
                    } else if selectedMode == 1 {
                        connectCard
                    } else {
                        localHubCard
                    }
                }
                .padding()
            }
            .background(StudioNorthTheme.surface)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private var remoteSetupCard: some View {
        RaisedCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("1. Set up a Remote Server (Recommended)")
                    .font(.headline)
                    .foregroundStyle(StudioNorthTheme.ink)

                Picker("Host OS", selection: $selectedTarget) {
                    ForEach(RemoteServerTarget.allCases) { target in
                        Text(target.label).tag(target)
                    }
                }
                .pickerStyle(.menu)

                commandBox(title: "Install", text: selectedTarget.installCommand)
                commandBox(title: "Start Service", text: selectedTarget.serviceCommand)

                ActionPill(title: "Scan QR / Enter Pair Code", icon: "qrcode") {
                    dismiss()
                    store.isPairingSheetPresented = true
                }
            }
        }
    }

    private var connectCard: some View {
        RaisedCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("Connect to an Existing Server")
                    .font(.headline)
                    .foregroundStyle(StudioNorthTheme.ink)
                Text("Pair using a QR code, 6-digit code, bootstrap enrollment code, or Cloudflare Access.")
                    .font(.subheadline)
                    .foregroundStyle(StudioNorthTheme.inkMuted)
                ActionPill(title: "Open Connect & Pair", icon: "link") {
                    dismiss()
                    store.isPairingSheetPresented = true
                }
            }
        }
    }

    private var localHubCard: some View {
        RaisedCard {
            VStack(alignment: .leading, spacing: 14) {
                Text("Foreground Local Hub (iPhone / iPad)")
                    .font(.headline)
                    .foregroundStyle(StudioNorthTheme.ink)
                Text("iOS suspends background servers and forbids local claude/codex CLI subprocesses. Use this mode only for foreground local testing or temporary board/chat coordination.")
                    .font(.caption)
                    .foregroundStyle(StudioNorthTheme.inkMuted)

                if let uri = localPairURI {
                    Text("Local hub running! Pairing URI:")
                        .font(.caption.weight(.semibold))
                    Text(uri)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                    HStack {
                        SecondaryLinkButton(title: "Copy URI", icon: "doc.on.doc") {
                            UIPasteboard.general.string = uri
                            statusMessage = "Copied pairing URI"
                        }
                        Spacer()
                        SecondaryLinkButton(title: "Stop Hub", icon: "stop.circle") {
                            localServer?.stop()
                            localServer = nil
                            localPairURI = nil
                            statusMessage = "Stopped foreground hub"
                        }
                    }
                } else {
                    ActionPill(title: busy ? "Starting..." : "Start Foreground Hub", icon: "play.fill") {
                        startLocalHub()
                    }
                    .disabled(busy)
                }
            }
        }
    }

    private func commandBox(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(StudioNorthTheme.inkMuted)
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioNorthTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            SecondaryLinkButton(title: "Copy \(title)", icon: "doc.on.doc") {
                UIPasteboard.general.string = text
                statusMessage = "Copied \(title.lowercased()) command"
            }
        }
    }

    private func startLocalHub() {
        busy = true
        errorMessage = nil
        Task {
            do {
                let server = LocalHarnessServer(port: 4100)
                let port = try await server.start()
                let code = server.createPairCodeForAdmin()
                let origin = "http://127.0.0.1:\(port)"
                let encoded = origin.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? origin
                await MainActor.run {
                    self.localServer = server
                    self.localPairURI = "harness://pair?origin=\(encoded)&code=\(code)"
                    self.statusMessage = "Listening on \(origin)"
                    self.busy = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.busy = false
                }
            }
        }
    }
}
