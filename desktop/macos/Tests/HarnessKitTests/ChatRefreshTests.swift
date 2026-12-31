import Foundation
import HarnessKit
@testable import HarnessMac
import XCTest

@MainActor
final class ChatRefreshTests: XCTestCase {
    private func message(_ id: String, edited: Int = 0) throws -> Message {
        let json = """
        {"id":"\(id)","channelId":"c","body":"revision \(edited)","createdAt":100,"editedAt":\(edited),"replyCount":0,"mentions":[]}
        """
        return try JSONDecoder().decode(Message.self, from: Data(json.utf8))
    }

    func testOlderRootAndCoalescedEditRefreshOutsideLatestPage() async throws {
        var refresh = ChatRefresh()
        refresh.receive(#"{"type":"chat","channelId":"c","messageId":"a","threadRootId":null}"#, selection: "c")
        let previous = refresh
        refresh.receive(#"{"type":"chat","channelId":"c","messageId":"reply","threadRootId":"b"}"#, selection: "c")
        refresh.finish(previous)
        let latest = try (1...50).map { try message("z\($0)") }
        let cached = try [message("a"), message("b")] + latest
        var cursors = [String]()
        let updates = try await refresh.olderUpdates(cached: cached, latest: latest) { before, limit in
            cursors.append(before)
            XCTAssertEqual(limit, 1)
            return [try self.message(before == "100:a-" ? "a" : "b", edited: 10)]
        }
        XCTAssertEqual(cursors, ["100:a-", "100:b-"])
        let messages = merged(cached, updates)
        XCTAssertEqual(messages.first { $0.id == "a" }?.body, "revision 10")
        XCTAssertEqual(messages.first { $0.id == "b" }?.body, "revision 10")
        XCTAssertEqual(messages.count, 52)
        refresh.finish(refresh)
        let repeated = try await refresh.olderUpdates(cached: cached, latest: latest) { _, _ in
            XCTFail("Already applied edits should be cleared")
            return []
        }
        XCTAssertTrue(repeated.isEmpty)
    }

    func testReconnectRefreshesCachedRootsInBoundedPagesAcrossOverlappingEvents() async throws {
        var refresh = ChatRefresh()
        refresh.receive(nil, selection: "c")
        let reconnect = refresh
        refresh.receive(#"{"type":"chat","channelId":"c","messageId":"z"}"#, selection: "c")
        refresh.finish(reconnect)
        let history = try (100...301).map { try message("m\($0)") }
        let latest = try (100...149).map { try message("z\($0)") }
        let cached = history + latest
        var cursors = [String]()
        let updates = try await refresh.olderUpdates(cached: cached, latest: latest) { before, limit in
            cursors.append(before)
            XCTAssertLessThanOrEqual(limit, 200)
            return try history.filter { $0.cursor < before }.suffix(limit).map { try self.message($0.id, edited: 10) }
        }
        XCTAssertEqual(cursors, ["100:m301-", "100:m101-"])
        XCTAssertEqual(updates.count, history.count)
        XCTAssertEqual(merged(cached, updates).first?.body, "revision 10")
        refresh.finish(refresh)
        _ = try await refresh.olderUpdates(cached: cached, latest: latest) { _, _ in
            XCTFail("A completed reconnect should not refetch history")
            return []
        }
    }

    func testReconnectSkipsGapsWithoutImportingUncachedMessages() async throws {
        var refresh = ChatRefresh()
        refresh.receive(nil, selection: "c")
        let cached = try [message("a"), message("z")]
        let updates = try await refresh.olderUpdates(cached: cached, latest: []) { before, limit in
            if before == "100:z-" {
                XCTAssertEqual(limit, 2)
                return try [self.message("neighbor"), self.message("z", edited: 10)]
            }
            XCTAssertEqual(before, "100:a-")
            XCTAssertEqual(limit, 1)
            return [try self.message("a", edited: 11)]
        }
        XCTAssertEqual(merged(cached, updates).map(\.editedAt), [11, 10])
    }

    func testFullLengthIdUsesNextValidCursorWithoutExceedingLimit() async throws {
        let prefix = String(repeating: "a", count: 62)
        let id = prefix + "Zz"
        var refresh = ChatRefresh()
        refresh.receive(#"{"type":"chat","channelId":"c","messageId":"\#(id)"}"#, selection: "c")
        let updates = try await refresh.olderUpdates(cached: [message(id)], latest: []) { before, limit in
            XCTAssertEqual(before, "100:\(prefix)_")
            XCTAssertEqual(limit, 1)
            return [try self.message(id, edited: 10)]
        }
        XCTAssertEqual(updates.first?.editedAt, 10)
    }

    func testSkipsUnrelatedAndCurrentMessagesAndRejectsNeighbor() async throws {
        var refresh = ChatRefresh()
        for frame in ["invalid", #"{"type":"chat","channelId":"other","messageId":"other"}"#,
                      #"{"type":"chat","channelId":"c","messageId":"new"}"#,
                      #"{"type":"chat","channelId":"c","messageId":"uncached"}"#,
                      #"{"type":"chat","channelId":"c","messageId":"old"}"#] {
            refresh.receive(frame, selection: "c")
        }
        let cached = try [message("other"), message("old"), message("new")]
        let updates = try await refresh.olderUpdates(cached: cached, latest: [message("new")]) { before, _ in
            XCTAssertEqual(before, "100:old-")
            return [try self.message("neighbor")]
        }
        XCTAssertTrue(updates.isEmpty)
    }
}
