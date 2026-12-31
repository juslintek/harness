import Darwin
import Foundation
import XCTest
@testable import HarnessKit

final class ProcessOutputStreamingTests: XCTestCase {
    private func write(_ bytes: Data, to pipe: Pipe, draining output: ProcessOutput) throws {
        let descriptor = pipe.fileHandleForWriting.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { (storage: UnsafeRawBufferPointer) in
                Darwin.write(descriptor, storage.baseAddress!.advanced(by: offset), storage.count - offset)
            }
            guard count > 0 else {
                throw POSIXError(count < 0 ? (POSIXErrorCode(rawValue: errno) ?? .EIO) : .EIO)
            }
            offset += count
            _ = output.readAvailable()
        }
    }

    func testOversizedLineIsBoundedDiscardedAndLaterLinesRecover() throws {
        let pipe = Pipe()
        let output = try ProcessOutput(pipe: pipe)
        for _ in 0..<80 {
            try write(Data(repeating: 120, count: 4096), to: pipe, draining: output)
            _ = output.readAvailable()
        }
        let buffer = try XCTUnwrap(Mirror(reflecting: output).children.first { $0.label == "buffer" }?.value)
        let pending = try XCTUnwrap(Mirror(reflecting: buffer).children.first { $0.label == "pending" }?.value as? Data)
        XCTAssertLessThanOrEqual(pending.count, 8192)
        try write(Data("secret-tail\nlate diagnostic\nemail code delivery failed\n".utf8), to: pipe, draining: output)
        _ = output.readAvailable()
        let lines = output.takeLines()
        XCTAssertTrue(lines.contains(where: { $0.contains("output truncated") }))
        XCTAssertFalse(lines.contains(where: { $0.contains("secret-tail") }))
        XCTAssertTrue(lines.contains("late diagnostic"))
        XCTAssertTrue(lines.contains("email code delivery failed"))
        try pipe.fileHandleForWriting.close()
        _ = output.finish()
    }

    func testRollingQueueReportsOverflowAndRetainsLaterDiagnostics() throws {
        let pipe = Pipe()
        let output = try ProcessOutput(pipe: pipe)
        for _ in 0..<80 {
            try write(Data(repeating: 10, count: 4096), to: pipe, draining: output)
            _ = output.readAvailable()
        }
        try write(Data("late diagnostic\n".utf8), to: pipe, draining: output)
        _ = output.readAvailable()
        let lines = output.takeLines()
        XCTAssertLessThanOrEqual(lines.count, 257)
        XCTAssertTrue(lines.contains(where: { $0.contains("output truncated") }))
        XCTAssertEqual(lines.last, "late diagnostic")
        try pipe.fileHandleForWriting.close()
        _ = output.finish()
    }
}
