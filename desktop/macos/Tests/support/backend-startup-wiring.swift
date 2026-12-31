import Darwin
import Foundation

let mode = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let environment = ProcessInfo.processInfo.environment
let instance = "12345678-1234-4234-8234-123456789abc"

func record(_ name: String, _ fields: [String: Any]) throws {
    try JSONSerialization.data(withJSONObject: fields).write(to: root.appendingPathComponent(name), options: .atomic)
}

func writeAll(_ descriptor: Int32, _ bytes: Data) throws {
    try bytes.withUnsafeBytes { storage in
        var offset = 0
        while offset < storage.count {
            let count = Darwin.write(descriptor, storage.baseAddress!.advanced(by: offset), storage.count - offset)
            if count <= 0 { throw NSError(domain: "fixture.write", code: Int(errno)) }
            offset += count
        }
    }
}

func readExactly(_ descriptor: Int32, count: Int) throws -> Data {
    var bytes = Data(count: count)
    try bytes.withUnsafeMutableBytes { storage in
        var offset = 0
        while offset < count {
            let received = Darwin.read(descriptor, storage.baseAddress!.advanced(by: offset), count - offset)
            if received <= 0 { throw NSError(domain: "fixture.read", code: Int(errno)) }
            offset += received
        }
    }
    return bytes
}

func envelope(_ operation: String, sequence: Int, body: [String: Any]) -> [String: Any] {
    ["v": 1, "op": operation, "epoch": environment["HARNESS_EMBEDDED_CONTROL_EPOCH"]!,
     "tx": "", "generation": Int(environment["HARNESS_EMBEDDED_CONTROL_GENERATION"]!)!, "seq": sequence, "body": body]
}

func send(_ descriptor: Int32, _ message: [String: Any]) throws {
    let body = try JSONSerialization.data(withJSONObject: message)
    var length = UInt32(body.count).bigEndian
    try withUnsafeBytes(of: &length) { try writeAll(descriptor, Data($0)) }
    try writeAll(descriptor, body)
}

func receive(_ descriptor: Int32) throws {
    let header = try readExactly(descriptor, count: 4)
    let length = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    _ = try readExactly(descriptor, count: Int(length))
}

func connectControl() throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(environment["HARNESS_EMBEDDED_CONTROL_SOCKET"]!.utf8CString)
    withUnsafeMutableBytes(of: &address.sun_path) { storage in
        for index in path.indices { storage[index] = UInt8(bitPattern: path[index]) }
    }
    let status = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard status == 0 else { throw NSError(domain: "fixture.connect", code: Int(errno)) }
    return descriptor
}

func run() throws {
    if CommandLine.arguments.dropFirst() == ["version", "--json"] {
        try record("probe.json", ["pid": getpid(), "home": environment["HOME"]!, "harnessHome": environment["HARNESS_HOME"]!])
        let metadata: [String: Any] = ["backend": "zig", "version": "fixture", "commit": NSNull(),
                                      "freshLinuxRuns": false, "controlProtocol": 1]
        try writeAll(STDOUT_FILENO, JSONSerialization.data(withJSONObject: metadata))
        return
    }
    if CommandLine.arguments.dropFirst() == ["intruder"] {
        let descriptor = try connectControl()
        defer { close(descriptor) }
        do {
            try send(descriptor, envelope("HELLO", sequence: 1, body: ["backend": "zig", "version": "fixture", "commit": NSNull(), "controlProtocol": 1]))
            try receive(descriptor)
            exit(3)
        } catch { return }
    }
    try record("serve.json", ["pid": getpid(), "parent": getppid(), "environment": environment])
    try writeAll(STDOUT_FILENO, Data("listening on http://127.0.0.1:1\nemail code for startup@example.test: 123456\n".utf8))
    if mode == "unregistered" {
        let sibling = Process()
        sibling.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        sibling.arguments = ["intruder"]
        sibling.environment = environment
        try sibling.run()
        sibling.waitUntilExit()
        try record("intruder.json", ["exit": sibling.terminationStatus])
    }
    if mode == "forged-only" { sleep(60); return }
    let control = try connectControl()
    defer { close(control) }
    let version = mode == "probe-mismatch" ? "changed" : "fixture"
    try send(control, envelope("HELLO", sequence: 1, body: ["backend": "zig", "version": version, "commit": NSNull(), "controlProtocol": 1]))
    try receive(control)
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(listener) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, listen(listener, 8) == 0 else { throw NSError(domain: "fixture.bind", code: Int(errno)) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
    }
    let port = UInt16(bigEndian: address.sin_port)
    try send(control, envelope("ACTIVE_READY", sequence: mode == "protocol-fail" ? 3 : 2,
                               body: ["port": port, "instanceId": instance, "version": version, "commit": NSNull()]))
    try receive(control)
    try record("ready.json", ["port": port, "socket": environment["HARNESS_EMBEDDED_CONTROL_SOCKET"]!])
    while true {
        if mode == "control-close", FileManager.default.fileExists(atPath: root.appendingPathComponent("close").path) {
            close(control)
            sleep(60)
            return
        }
        var polling = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&polling, 1, 10) > 0 else { continue }
        let client = accept(listener, nil, nil)
        if client < 0 { continue }
        _ = try readExactly(client, count: 1)
        let health: [String: Any] = ["ok": true, "instanceId": mode == "wrong-health" ? "wrong" : instance, "version": "fixture"]
        let body = try JSONSerialization.data(withJSONObject: health)
        try writeAll(client, Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body)
        close(client)
    }
}

signal(SIGPIPE, SIG_IGN)
do { try run() } catch {
    FileHandle.standardError.write(Data("fixture failed: \(error)\n".utf8))
    exit(1)
}
