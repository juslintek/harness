import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel

    override convenience init() {
        self.init(model: AppModel())
    }

    init(model: AppModel) {
        self.model = model
        super.init()
    }
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched by `swift run`, which has no app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // A plain SIGTERM would skip applicationWillTerminate and orphan the backend.
        for signalNumber in [SIGTERM, SIGINT] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                RunLoop.main.perform {
                    MainActor.assumeIsolated { NSApp.terminate(nil) }
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private var terminationPending = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToTerminate { sender.reply(toApplicationShouldTerminate: $0) }
    }

    func prepareToTerminate(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        let generation = model.beginTermination()
        Task { @MainActor in
            let confirmed = await model.backend.stopVerified()
            if let warning = model.backend.shutdownWarning {
                NSLog("Harness backend shutdown warning: %@", warning)
            }
            model.backend.completeTermination(generation: generation, confirmed: confirmed)
            terminationPending = false
            reply(confirmed)
        }
        return .terminateLater
    }

}

@main
struct HarnessMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        let model = delegate.model
        WindowGroup("Harness") {
            RootView()
                .environment(model)
                .frame(minWidth: 760, minHeight: 480)
        }
        Window("Backend Log", id: "backend-log") {
            BackendView()
                .environment(model)
                .frame(minWidth: 520, minHeight: 360)
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .commands {
            // Cmd-N and Cmd-R belong to New Task and Refresh on the board.
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Harness") {
                Button("Setup Wizard…") { model.reopenOnboarding() }
                Divider()
                Button("Refresh Account") { Task { await model.refresh() } }
                    .disabled(model.me == nil)
                Button("Sign Out") { Task { await model.signOut() } }
                    .disabled(model.me == nil)
            }
        }
    }
}
