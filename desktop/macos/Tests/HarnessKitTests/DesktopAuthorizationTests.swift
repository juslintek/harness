import XCTest
import Darwin
@testable import HarnessKit

final class DesktopAuthorizationTests: XCTestCase, @unchecked Sendable {
    private let state = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private let code = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB8"

    func testAcceptsCodeAndDenialAndRejectsMalformedRequests() {
        let host = "127.0.0.1:49152"
        let valid = "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nHost: \(host)"
        XCTAssertEqual(DesktopAuthorization.parseCallback(valid, host: host, state: state).code, code)
        let paddedHost = "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nHost:\t\(host) "
        XCTAssertEqual(DesktopAuthorization.parseCallback(paddedHost, host: host, state: state).code, code)
        let unicodePaddedHost = "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nHost:\u{00a0}\(host)"
        XCTAssertFalse(DesktopAuthorization.parseCallback(unicodePaddedHost, host: host, state: state).accepted)
        let denied = "GET /desktop/callback?state=\(state)&error=access_denied HTTP/1.1\r\nHost: \(host)"
        XCTAssertTrue(DesktopAuthorization.parseCallback(denied, host: host, state: state).accepted)
        for request in [
            "GET /desktop/callback?code=\(code)&state=wrong HTTP/1.1\r\nHost: \(host)",
            "GET /desktop/callback/?code=\(code)&state=\(state) HTTP/1.1\r\nHost: \(host)",
            "GET /desktop/callback?code=\(code)&state=\(state)&extra=x HTTP/1.1\r\nHost: \(host)",
            "GET /desktop/callback?code=%42&state=\(state) HTTP/1.1\r\nHost: \(host)",
            "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nHost: attacker",
            "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nHost: \(host)\r\nHost: \(host)",
            "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nBad Header: value\r\nHost: \(host)",
            "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nHost: \(host)\r\nContent-Length: 0",
            "GET /desktop/callback?code=\(code)&state=\(state)&state=\(state) HTTP/1.1\r\nHost: \(host)"
        ] {
            XCTAssertFalse(DesktopAuthorization.parseCallback(request, host: host, state: state).accepted)
        }
    }

    func testIssuerPolicy() throws {
        XCTAssertNoThrow(try DesktopAuthorization.validateIssuer("https://example.test"))
        XCTAssertNoThrow(try DesktopAuthorization.validateIssuer("http://localhost:3000"))
        XCTAssertThrowsError(try DesktopAuthorization.validateIssuer("http://127.0.0.1:3000"))
    }
}

extension DesktopAuthorizationTests {
    func testRealLoopbackCallbackAndExpiry() async throws {
        let listener = try LoopbackListener()
        let host = "127.0.0.1:\(listener.port)"
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let pending = Task { try await listener.receive(host: host, state: state, deadline: deadline) }
        var malformed = URLRequest(url: URL(string: "http://\(host)/desktop/callback?code=\(code)&state=wrong")!)
        malformed.timeoutInterval = 2
        let (_, malformedResponse) = try await URLSession.shared.data(for: malformed)
        XCTAssertEqual((malformedResponse as? HTTPURLResponse)?.statusCode, 400)
        var request = URLRequest(url: URL(string: "http://\(host)/desktop/callback?state=\(state)&code=\(code)")!)
        request.timeoutInterval = 2
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let received = try await pending.value
        XCTAssertEqual(received.code, code)

        let expiring = try LoopbackListener()
        do {
            _ = try await expiring.receive(host: "127.0.0.1:\(expiring.port)", state: state, deadline: ContinuousClock.now.advanced(by: .milliseconds(50)))
            XCTFail("listener did not expire")
        } catch let error as APIError {
            XCTAssertEqual(error, .transport("browser authorization expired"))
        }
        expiring.close()

        let partial = try LoopbackListener()
        let partialHost = "127.0.0.1:\(partial.port)"
        let partialStart = ContinuousClock.now
        let partialTask = Task { try await partial.receive(host: partialHost, state: state, deadline: partialStart.advanced(by: .milliseconds(250))) }
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socket, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = partial.port.bigEndian
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(connected, 0)
        let partialBytes = "GET /desktop/callback?code=\(code)&state=\(state) HTTP/1.1\r\nHost: \(partialHost)"
        _ = partialBytes.withCString { Darwin.send(socket, $0, strlen($0), 0) }
        do {
            _ = try await partialTask.value
            XCTFail("partial callback extended the listener deadline")
        } catch let error as APIError {
            XCTAssertEqual(error, .transport("browser authorization expired"))
        }
        Darwin.close(socket)

        let cancelled = try LoopbackListener()
        let cancelledTask = Task { try await cancelled.receive(host: "127.0.0.1:\(cancelled.port)", state: state, deadline: ContinuousClock.now.advanced(by: .seconds(10))) }
        try await Task.sleep(for: .milliseconds(50))
        let cancelStart = ContinuousClock.now
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("cancelled callback listener returned")
        } catch is CancellationError {
            XCTAssertLessThan(cancelStart.duration(to: ContinuousClock.now), .seconds(1))
        }
    }
}

extension DesktopAuthorizationTests {
    func testLoginAndStepUpUseIsolatedCookieTransport() async throws {
        let bun = Process()
        bun.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        bun.arguments = ["-e", #"""
            const net = require("node:net");
            let callbackUri = ""; let pendingState = ""; let pendingPurpose = "";
            const redirectNext = { value: false }; const redirectHits = { value: 0 };
            const holdRedeem = { value: false }; const redeemGate = { reached: Promise.resolve(), markReached: null, release: null };
            const websocketInfo = { cookie: "none", upgraded: false };
            const redeemCount = { value: 0 }; const numericRedeemNext = { value: false };
            const stallNext = { value: false }; const expireNext = { value: false };
            const partial = { connected: Promise.resolve(), markConnected: null, socket: null };
            const id = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA8";
            const code = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB8";
            const session = "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC8";
            const server = Bun.serve({ hostname: "127.0.0.1", port: 0,
              websocket: { open(socket) { socket.send("authenticated"); } },
              async fetch(request, server) {
              const url = new URL(request.url);
              if (url.pathname === "/fixture/redirect-next") { redirectNext.value = true; return new Response("ready"); }
              if (url.pathname === "/fixture/redirect-hits") return Response.json({count: redirectHits.value});
              if (url.pathname === "/fixture/redeem-count") return Response.json({count: redeemCount.value});
              if (url.pathname === "/fixture/numeric-redeem-next") { numericRedeemNext.value = true; return new Response("ready"); }
              if (url.pathname === "/fixture/stall-next") {
                stallNext.value = true;
                partial.connected = new Promise(resolve => partial.markConnected = resolve);
                return new Response("ready");
              }
              if (url.pathname === "/fixture/expire-next") { expireNext.value = true; return new Response("ready"); }
              if (url.pathname === "/fixture/partial-connected") { await partial.connected; return new Response("connected"); }
              if (url.pathname === "/fixture/close-partial") { partial.socket?.destroy(); return new Response("closed"); }
              if (url.pathname === "/fixture/websocket-info") return Response.json(websocketInfo);
              if (url.pathname === "/fixture/hold-redeem") {
                holdRedeem.value = true;
                redeemGate.reached = new Promise(resolve => redeemGate.markReached = resolve);
                return new Response("ready");
              }
              if (url.pathname === "/fixture/redeem-reached") { await redeemGate.reached; return new Response("reached"); }
              if (url.pathname === "/fixture/release-redeem") { holdRedeem.value = false; redeemGate.release(); return new Response("released"); }
              if (url.pathname === "/fixture/redirect-hit") { redirectHits.value++; return new Response("redirected"); }
              if (url.pathname === "/ws") {
                websocketInfo.cookie = request.headers.get("cookie") ?? "no-cookie";
                if (!request.headers.get("cookie")?.includes("harness_session=")) return new Response("missing session", {status: 401});
                websocketInfo.upgraded = server.upgrade(request);
                return websocketInfo.upgraded ? undefined : new Response("upgrade failed", {status: 500});
              }
              if (url.pathname === "/api/auth/desktop/requests" && request.method === "POST") {
                if (redirectNext.value) { redirectNext.value = false; return Response.redirect(`http://localhost:${server.port}/fixture/redirect-hit`, 302); }
                const body = await request.json();
                callbackUri = body.callbackUri; pendingState = body.state; pendingPurpose = body.purpose;
                if (!/^[A-Za-z0-9_-]{43}$/.test(body.state) || !/^[A-Za-z0-9_-]{43}$/.test(body.codeChallenge) || body.codeChallengeMethod !== "S256" || !callbackUri.startsWith("http://127.0.0.1:") || callbackUri.includes("?")) return new Response("bad request body", {status: 400});
                if (body.purpose === "step_up" && !request.headers.get("cookie")?.includes("harness_session=")) return new Response("missing session", {status: 401});
                if (stallNext.value) {
                  stallNext.value = false;
                  const target = new URL(callbackUri);
                  queueMicrotask(() => {
                    partial.socket = net.connect(Number(target.port), "127.0.0.1", () => {
                      partial.socket.write("GET /desktop/callback?");
                      partial.markConnected();
                    });
                  });
                } else {
                  queueMicrotask(async () => {
                    const callbackResponse = await fetch(`${callbackUri}?code=${code}&state=${pendingState}`);
                    if (callbackResponse.status !== 200) throw new Error(`callback returned ${callbackResponse.status}`);
                  });
                }
                const expiresAt = Date.now() + (expireNext.value ? 250 : 60000);
                expireNext.value = false;
                return Response.json({requestId: id, authorizationUrl: `http://localhost:${server.port}/#/desktop/authorize/${id}`, expiresAt}, {status: 201});
              }
              if (url.pathname === "/api/auth/desktop/redeem" && request.method === "POST") {
                redeemCount.value++;
                const body = await request.json();
                if (body.code !== code || !pendingState || body.state !== pendingState || !body.codeVerifier || !body.callbackUri) return new Response("bad grant", {status: 400});
                if (holdRedeem.value) { redeemGate.markReached(); await new Promise(resolve => redeemGate.release = resolve); }
                if (numericRedeemNext.value) { numericRedeemNext.value = false; return Response.json({ok: 1}); }
                const headers = pendingPurpose === "login" ? {"Set-Cookie": `harness_session=${session}; Path=/; HttpOnly`} : {};
                return Response.json({ok: true}, {headers});
              }
              if (url.pathname === "/fixture/cookie-check") return new Response(request.headers.get("cookie") ?? "no-cookie");
              return new Response("missing", {status: 404});
            }});
            console.log(`HARNESS_FIXTURE_PORT=${server.port}`);
            """#]
        bun.arguments = ["bun"] + (bun.arguments ?? [])
        let output = Pipe()
        bun.standardOutput = output
        bun.standardError = output
        try bun.run()
        defer { bun.terminate(); bun.waitUntilExit() }
        let startupTimeout = DispatchWorkItem { if bun.isRunning { bun.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: startupTimeout)
        let startup = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        startupTimeout.cancel()
        let portLine = startup.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("HARNESS_FIXTURE_PORT=") })
        let port = try XCTUnwrap(portLine.flatMap { Int($0.dropFirst("HARNESS_FIXTURE_PORT=".count)) }, "disposable Bun auth fixture did not report its listening port")
        func fixtureData(_ path: String) async throws -> (Data, URLResponse) {
            var request = URLRequest(url: URL(string: "http://localhost:\(port)\(path)")!)
            request.timeoutInterval = 3
            return try await URLSession.shared.data(for: request)
        }
        let openBrowser: @Sendable (URL) throws -> Void = { url in
            guard url.host == "localhost" else { throw APIError.transport("fixture browser step failed") }
        }
        let loginResult = try await APIClient.browserLogin(port: port, openBrowser: openBrowser)
        let client = try XCTUnwrap(loginResult)
        let cookieReply = try await client.get("/fixture/cookie-check")
        XCTAssertEqual(String(decoding: cookieReply, as: UTF8.self), "harness_session=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC8")

        let watcher = Task {
            await client.watch(topic: "private", onEvent: { _ in })
        }
        defer { watcher.cancel() }
        var websocketInfo = try await fixtureData("/fixture/websocket-info")
        var websocketState = try XCTUnwrap(try JSONSerialization.jsonObject(with: websocketInfo.0) as? [String: AnyHashable])
        for _ in 0..<40 where websocketState["upgraded"] as? Bool != true {
            try await Task.sleep(for: .milliseconds(50))
            websocketInfo = try await fixtureData("/fixture/websocket-info")
            websocketState = try XCTUnwrap(try JSONSerialization.jsonObject(with: websocketInfo.0) as? [String: AnyHashable])
        }
        watcher.cancel()
        await watcher.value
        XCTAssertEqual(websocketState["cookie"] as? String, "harness_session=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC8")
        XCTAssertEqual(websocketState["upgraded"] as? Bool, true)

        let stepUpClient = APIClient(port: port)
        stepUpClient.installSessionCookie("harness_session=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC8")
        let stepUpSucceeded = try await stepUpClient.browserStepUp(openBrowser: openBrowser)
        XCTAssertTrue(stepUpSucceeded)
        let preserved = try await stepUpClient.get("/fixture/cookie-check")
        XCTAssertEqual(String(decoding: preserved, as: UTF8.self), "harness_session=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC8")

        _ = try await fixtureData("/fixture/numeric-redeem-next")
        var numericReplyRejected = false
        do {
            _ = try await APIClient.browserLogin(port: port, openBrowser: openBrowser)
            XCTFail("numeric redeem value was accepted as boolean true")
        } catch let error as APIError {
            XCTAssertEqual(error, .server(status: 200, code: "desktop authorization redemption failed"))
            numericReplyRejected = true
        } catch {
            XCTFail("unexpected numeric redeem failure: \(error)")
        }
        XCTAssertTrue(numericReplyRejected)

        _ = try await fixtureData("/fixture/redirect-next")
        var redirectRejected = false
        do {
            _ = try await APIClient.browserLogin(port: port, openBrowser: openBrowser)
            XCTFail("authorization followed an issuer redirect")
        } catch let error as APIError {
            XCTAssertEqual(error, .server(status: 302, code: "desktop authorization request failed"))
            redirectRejected = true
        } catch {
            XCTFail("unexpected issuer redirect failure: \(error)")
        }
        XCTAssertTrue(redirectRejected)
        let redirectHits = try await fixtureData("/fixture/redirect-hits")
        let hitObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: redirectHits.0) as? [String: Int])
        XCTAssertEqual(hitObject["count"], 0)

        _ = try await fixtureData("/fixture/stall-next")
        let cancelledAuthorization = Task { try await APIClient.browserLogin(port: port, openBrowser: openBrowser) }
        _ = try await fixtureData("/fixture/partial-connected")
        let cancellationStart = ContinuousClock.now
        cancelledAuthorization.cancel()
        do {
            _ = try await cancelledAuthorization.value
            XCTFail("cancelled authorization returned while a partial callback was open")
        } catch is CancellationError {
            XCTAssertLessThan(cancellationStart.duration(to: ContinuousClock.now), .seconds(1))
        }
        _ = try await fixtureData("/fixture/close-partial")
        let redeemCount = try await fixtureData("/fixture/redeem-count")
        let redemptionStats = try XCTUnwrap(try JSONSerialization.jsonObject(with: redeemCount.0) as? [String: Int])
        XCTAssertEqual(redemptionStats["count"], 3)

        _ = try await fixtureData("/fixture/stall-next")
        _ = try await fixtureData("/fixture/expire-next")
        let expiredAuthorization = Task { try await APIClient.browserLogin(port: port, openBrowser: openBrowser) }
        _ = try await fixtureData("/fixture/partial-connected")
        let expiryStart = ContinuousClock.now
        do {
            _ = try await expiredAuthorization.value
            XCTFail("server expiry was ignored while a partial callback was open")
        } catch let error as APIError {
            XCTAssertEqual(error, .transport("browser authorization expired"))
            XCTAssertLessThan(expiryStart.duration(to: ContinuousClock.now), .seconds(1))
        }
        _ = try await fixtureData("/fixture/close-partial")
        let afterExpiry = try await fixtureData("/fixture/redeem-count")
        let afterExpiryStats = try XCTUnwrap(try JSONSerialization.jsonObject(with: afterExpiry.0) as? [String: Int])
        XCTAssertEqual(afterExpiryStats["count"], 3)

        _ = try await fixtureData("/fixture/hold-redeem")
        let replacementStepUp = Task { try await stepUpClient.browserStepUp(openBrowser: openBrowser) }
        _ = try await fixtureData("/fixture/redeem-reached")
        let normalReadStart = ContinuousClock.now
        let concurrentRead = try await stepUpClient.get("/fixture/cookie-check")
        XCTAssertEqual(String(decoding: concurrentRead, as: UTF8.self), "harness_session=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC8")
        XCTAssertLessThan(normalReadStart.duration(to: ContinuousClock.now), .seconds(1))
        stepUpClient.installSessionCookie("harness_session=DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD8")
        _ = try await fixtureData("/fixture/release-redeem")
        do {
            _ = try await replacementStepUp.value
            XCTFail("step-up succeeded after its native session was replaced")
        } catch let error as APIError {
            XCTAssertEqual(error, .unauthorized)
        }
        let replacementCookie = try await stepUpClient.get("/fixture/cookie-check")
        XCTAssertEqual(String(decoding: replacementCookie, as: UTF8.self), "harness_session=DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD8")
    }
}
