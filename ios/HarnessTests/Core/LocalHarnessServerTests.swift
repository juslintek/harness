import Foundation
@testable import Harness
import XCTest

final class LocalHarnessServerTests: XCTestCase {
    func testLocalHubServesHealthOnboardingPairAndTasks() async throws {
        let server = LocalHarnessServer(port: 0)
        let port = try await server.start()
        defer { server.stop() }

        let base = "http://127.0.0.1:\(port)"
        let (healthData, healthResp) = try await URLSession.shared.data(from: URL(string: "\(base)/api/health")!)
        XCTAssertEqual((healthResp as? HTTPURLResponse)?.statusCode, 200)
        let healthObj = try JSONSerialization.jsonObject(with: healthData) as? [String: Any]
        XCTAssertEqual(healthObj?["ok"] as? Bool, true)

        let code = server.createPairCodeForAdmin()
        var optReq = URLRequest(url: URL(string: "\(base)/api/auth/mobile/pair/options")!)
        optReq.httpMethod = "POST"
        optReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        optReq.httpBody = try JSONSerialization.data(withJSONObject: ["code": code])
        let (optData, optResp) = try await URLSession.shared.data(for: optReq)
        XCTAssertEqual((optResp as? HTTPURLResponse)?.statusCode, 200)
        let optJson = try JSONSerialization.jsonObject(with: optData) as? [String: Any]
        let challengeId = try XCTUnwrap(optJson?["challengeId"] as? String)

        var verReq = URLRequest(url: URL(string: "\(base)/api/auth/mobile/pair/verify")!)
        verReq.httpMethod = "POST"
        verReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        verReq.httpBody = try JSONSerialization.data(withJSONObject: ["challengeId": challengeId, "code": code])
        let (verData, verResp) = try await URLSession.shared.data(for: verReq)
        XCTAssertEqual((verResp as? HTTPURLResponse)?.statusCode, 200)
        let verJson = try JSONSerialization.jsonObject(with: verData) as? [String: Any]
        let token = try XCTUnwrap(verJson?["token"] as? String)
        XCTAssertTrue(token.hasPrefix("hmob_"))

        var createReq = URLRequest(url: URL(string: "\(base)/api/projects/proj_default/tasks")!)
        createReq.httpMethod = "POST"
        createReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        createReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        createReq.httpBody = try JSONSerialization.data(withJSONObject: ["title": "iOS Hub Task", "description": "Foreground"])
        let (_, createResp) = try await URLSession.shared.data(for: createReq)
        XCTAssertEqual((createResp as? HTTPURLResponse)?.statusCode, 201)

        var listReq = URLRequest(url: URL(string: "\(base)/api/projects/proj_default/tasks")!)
        listReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (listData, listResp) = try await URLSession.shared.data(for: listReq)
        XCTAssertEqual((listResp as? HTTPURLResponse)?.statusCode, 200)
        let listArr = try JSONSerialization.jsonObject(with: listData) as? [[String: Any]]
        XCTAssertEqual(listArr?.count, 1)
        XCTAssertEqual(listArr?.first?["title"] as? String, "iOS Hub Task")
    }

    func testRemoteServerTargetGuidesCoverAllTargets() {
        XCTAssertEqual(RemoteServerTarget.allCases.map(\.rawValue), ["macos", "linux", "windows", "android"])
        for target in RemoteServerTarget.allCases {
            XCTAssertFalse(target.installCommand.isEmpty)
            XCTAssertFalse(target.serviceCommand.isEmpty)
        }
    }

    func testCloudflareAuthModelsCodable() throws {
        let cfJson = #"{"enabled":true,"name":"Cloudflare Access","teamDomain":"acme.cloudflareaccess.com"}"#.data(using: .utf8)!
        let cf = try JSONDecoder().decode(CloudflareStatusResponse.self, from: cfJson)
        XCTAssertTrue(cf.enabled)
        XCTAssertEqual(cf.teamDomain, "acme.cloudflareaccess.com")

        let optReq = try JSONEncoder().encode(MobileCloudflareOptionsRequest(assertion: "jwt.1.2", deviceName: "iPhone"))
        let optStr = String(data: optReq, encoding: .utf8) ?? ""
        XCTAssertTrue(optStr.contains("jwt.1.2"))

        let verReq = try JSONEncoder().encode(MobileCloudflareVerifyRequest(challengeId: "c1", deviceName: "iPhone", publicKeySpki: "spki", signature: "sig"))
        let verStr = String(data: verReq, encoding: .utf8) ?? ""
        XCTAssertTrue(verStr.contains(#""platform":"ios""#))
    }
}
