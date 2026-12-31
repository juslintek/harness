import Foundation
@testable import HarnessKit
@testable import HarnessMac
import XCTest

final class OnboardingTests: XCTestCase {
    func testMakeLaunchdSpecProducesValidPlistAndRejectsUnsafePaths() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("harness-mac-onb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let spec = try ServiceInstaller.makeLaunchdSpec(
            binaryPath: "/usr/local/bin/harness",
            homeDirectory: dir,
            port: 4321,
            launchAgentsDir: dir
        )
        XCTAssertEqual(spec.plistURL.lastPathComponent, "dev.harness.server.plist")
        XCTAssertTrue(spec.plistContent.contains("<string>4321</string>"))
        XCTAssertTrue(spec.plistContent.contains("<string>/usr/local/bin/harness</string>"))
        XCTAssertThrowsError(
            try ServiceInstaller.makeLaunchdSpec(
                binaryPath: "/bad path/harness",
                homeDirectory: dir,
                port: 4100
            )
        )
        XCTAssertThrowsError(
            try ServiceInstaller.makeLaunchdSpec(
                binaryPath: "/usr/local/bin/harness",
                homeDirectory: dir,
                port: 70000
            )
        )
    }

    func testLaunchAgentInstallValidatesExecutableAndNeverReplacesAnExistingService() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let binary = home.appendingPathComponent("harness")
        let agents = home.appendingPathComponent("LaunchAgents")
        let spec = try ServiceInstaller.makeLaunchdSpec(binaryPath: binary.path, homeDirectory: home, launchAgentsDir: agents)
        let unexpected: ([String]) -> Void = { _ in XCTFail("No launchctl call expected") }
        XCTAssertThrowsError(try ServiceInstaller.installLaunchdService(spec: spec, launchctl: unexpected))
        try Data("fixture".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: binary.path)
        XCTAssertThrowsError(try ServiceInstaller.installLaunchdService(spec: spec, launchctl: unexpected))
        XCTAssertFalse(fm.fileExists(atPath: agents.path))
        XCTAssertFalse(fm.fileExists(atPath: spec.logDirURL.path))

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        let previous = Data("existing service".utf8)
        try previous.write(to: spec.plistURL)
        XCTAssertThrowsError(try ServiceInstaller.installLaunchdService(spec: spec, launchctl: unexpected))
        XCTAssertEqual(try Data(contentsOf: spec.plistURL), previous)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: agents.path), [spec.plistURL.lastPathComponent])
    }

    func testLaunchAgentBootstrapFailureRemovesOnlyTheNewPlistAndAllowsRetry() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let agents = home.appendingPathComponent("LaunchAgents")
        let spec = try ServiceInstaller.makeLaunchdSpec(binaryPath: "/usr/bin/true", homeDirectory: home, launchAgentsDir: agents)
        let bootstrap = ["bootstrap", "gui/\(getuid())", spec.plistURL.path]
        var calls: [[String]] = []
        XCTAssertThrowsError(try ServiceInstaller.installLaunchdService(spec: spec) { arguments in
            calls.append(arguments)
            XCTAssertEqual(try Data(contentsOf: spec.plistURL), Data(spec.plistContent.utf8))
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(calls, [bootstrap])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: agents.path), [])
        let replacement = Data("replacement service".utf8)
        for options: Data.WritingOptions in [.atomic, []] {
            XCTAssertThrowsError(try ServiceInstaller.installLaunchdService(spec: spec) { arguments in
                calls.append(arguments)
                try replacement.write(to: spec.plistURL, options: options)
                throw CocoaError(.fileWriteUnknown)
            })
            XCTAssertEqual(try Data(contentsOf: spec.plistURL), replacement)
            try fm.removeItem(at: spec.plistURL)
        }
        try ServiceInstaller.installLaunchdService(spec: spec) { calls.append($0) }
        XCTAssertEqual(calls, Array(repeating: bootstrap, count: 4))
        XCTAssertEqual(try Data(contentsOf: spec.plistURL), Data(spec.plistContent.utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: agents.path), [spec.plistURL.lastPathComponent])
    }

    func testTargetPlatformCoversAllFiveServerPlatforms() {
        XCTAssertEqual(TargetPlatform.allCases.map(\.rawValue), ["macos", "linux", "windows", "android", "ios"])
        for p in TargetPlatform.allCases {
            XCTAssertFalse(p.installCommand.isEmpty)
            XCTAssertFalse(p.serviceCommand.isEmpty)
        }
    }

    @MainActor
    func testAppModelOnboardingStateTransitions() async {
        let suiteName = "harness.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        XCTAssertFalse(model.onboardingCompleted)
        model.reopenOnboarding()
        XCTAssertFalse(model.onboardingCompleted)

        do {
            try await model.connectRemote(origin: "not-a-url", defaults: defaults)
            XCTFail("Expected invalid URL to throw")
        } catch {
            XCTAssertFalse(model.onboardingCompleted)
        }
    }

    @MainActor
    func testInvalidRemoteOriginsCannotBeProbedOrRestored() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "harness.macos.onboarding.completed")
        defaults.set("remote", forKey: "harness.macos.server.mode")
        for origin in ["http://example.test", "https://example.test/path", "https://user@example.test", "https://", "not-a-url"] {
            defaults.set(origin, forKey: "harness.macos.remote.origin")
            let model = AppModel(defaults: defaults)
            await model.boot()
            XCTAssertNil(model.client)
            XCTAssertFalse(model.onboardingCompleted)
            XCTAssertEqual(model.backend.state, .stopped)
            do {
                try await model.connectRemote(origin: origin, defaults: defaults)
                XCTFail("Accepted invalid origin")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("HTTPS"))
            }
        }
    }

    func testCloudflareAndOidcModelsDecode() throws {
        let cfData = #"{"enabled":true,"name":"Cloudflare Access","teamDomain":"acme.cloudflareaccess.com"}"#.data(using: .utf8)!
        let cf = try JSONDecoder().decode(CloudflareStatus.self, from: cfData)
        XCTAssertTrue(cf.enabled)
        XCTAssertEqual(cf.teamDomain, "acme.cloudflareaccess.com")

        let oidcData = #"[{"id":"cf-oidc","name":"Cloudflare Access OIDC"}]"#.data(using: .utf8)!
        let providers = try JSONDecoder().decode([OidcPublicProvider].self, from: oidcData)
        XCTAssertEqual(providers.first?.id, "cf-oidc")
    }
}
