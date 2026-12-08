import Foundation
import HarnessKit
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
