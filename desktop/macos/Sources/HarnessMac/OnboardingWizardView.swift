import AppKit
import HarnessKit
import SwiftUI

struct OnboardingWizardView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedMode = 0
    @State private var remoteOrigin = ""
    @State private var selectedPlatform: TargetPlatform = .macos
    @State private var portText = "4100"
    @State private var busy = false
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Harness Setup Wizard")
                    .font(.title.bold())
                Text("Install and run the Harness server as a service, or connect to an existing Harness server.")
                    .foregroundStyle(.secondary)

                Picker("Mode", selection: $selectedMode) {
                    Text("Run server on this Mac").tag(0)
                    Text("Connect to existing server").tag(1)
                    Text("Install on another device").tag(2)
                }
                .pickerStyle(.segmented)

                if let notice {
                    Label(notice, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                if selectedMode == 0 {
                    localServerSection
                } else if selectedMode == 1 {
                    remoteConnectSection
                } else {
                    otherPlatformsSection
                }
            }
            .padding(24)
            .frame(maxWidth: 680, alignment: .leading)
        }
        .onAppear {
            if remoteOrigin.isEmpty && model.remoteOrigin != "https://" {
                remoteOrigin = model.remoteOrigin
            }
        }
    }

    private var localServerSection: some View {
        GroupBox("Run Harness on this Mac") {
            VStack(alignment: .leading, spacing: 12) {
                Text("You can start the bundled server directly inside this app or install a persistent launchd user service (`dev.harness.server`).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Service port:")
                    TextField("4100", text: $portText)
                        .frame(width: 90)
                }
                HStack(spacing: 12) {
                    Button("Start Embedded Server") {
                        busy = true
                        error = nil
                        Task {
                            await model.useLocalServer()
                            busy = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)

                    Button("Install launchd Service") {
                        installLaunchd()
                    }
                    .disabled(busy)
                }
            }
            .padding(8)
        }
    }

    private var remoteConnectSection: some View {
        GroupBox("Connect to an Existing Server") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Enter your Harness HTTPS origin without a path. HTTP works only on localhost.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                TextField("https://harness.example.com", text: $remoteOrigin)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Connect & Verify") {
                        connectRemote()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || remoteOrigin.trimmingCharacters(in: .whitespaces).isEmpty)
                    if busy { ProgressView().controlSize(.small) }
                }
            }
            .padding(8)
        }
    }

    private var otherPlatformsSection: some View {
        GroupBox("Install Harness Server on Any Platform") {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Target", selection: $selectedPlatform) {
                    ForEach(TargetPlatform.allCases) { p in
                        Text(p.label).tag(p)
                    }
                }
                Text(selectedPlatform.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                commandBox("Install", selectedPlatform.installCommand)
                commandBox("Service setup", selectedPlatform.serviceCommand)
                Button("I have a server URL ready -> Connect") {
                    selectedMode = 1
                }
            }
            .padding(8)
        }
    }

    private func commandBox(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.4))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    notice = "Copied \(title.lowercased()) command."
                }
            }
        }
    }

    private func installLaunchd() {
        error = nil
        notice = nil
        guard let port = Int(portText), (1...65535).contains(port) else {
            error = "Enter a valid port between 1 and 65535."
            return
        }
        do {
            let envBin = ProcessInfo.processInfo.environment["HARNESS_BIN"]
            let bundled = Bundle.main.resourceURL?.appendingPathComponent("harness").path
            let fallback = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/harness").path
            guard let bin = [envBin, bundled, fallback].compactMap({ $0 }).first(where: FileManager.default.isExecutableFile(atPath:)) else {
                error = "No executable Harness server was found. Install the server before creating a LaunchAgent."
                return
            }
            let spec = try ServiceInstaller.makeLaunchdSpec(binaryPath: bin, homeDirectory: model.backend.home, port: port)
            try ServiceInstaller.installLaunchdService(spec: spec)
            notice = "Installed \(spec.plistURL.path) on port \(port)."
            remoteOrigin = "http://localhost:\(port)"
            selectedMode = 1
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func connectRemote() {
        busy = true
        error = nil
        notice = nil
        Task {
            do {
                try await model.connectRemote(origin: remoteOrigin)
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
