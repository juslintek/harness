const std = @import("std");
const sessions = @import("../auth/sessions.zig");
const Fixture = @import("../auth/fixture.zig").Fixture;
const tokens = @import("../mcp/tokens.zig");
const run_listener = @import("run_listener.zig");
const Listener = run_listener.Listener;
const Context = run_listener.Context;
const server = @import("server.zig");

const testing = std.testing;
const hook_body = "{\"runId\":\"run-a\",\"verdict\":\"allow\",\"rule\":null,\"command\":\"fixture-command\"}";
const cross_run_hook_body = "{\"runId\":\"run-b\",\"verdict\":\"allow\",\"rule\":\"fixture.rule\",\"command\":\"fixture-command\"}";
const report_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"report\",\"arguments\":{\"text\":\"fixture-report\"}}}";

fn address(port: u16) std.Io.net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
}

pub const Request = struct {
    method: []const u8 = "POST",
    path: []const u8,
    token: ?[]const u8 = null,
    body: []const u8 = "",
    length: ?usize = null,
    host_port: ?u16 = null,
    extra_headers: []const u8 = "",
    accept: []const u8 = "application/json, text/event-stream",
    expected_type: ?[]const u8 = null,
    exact_body: bool = false,
};

pub fn expectResponse(port: u16, req: Request, status: u16, needle: []const u8) !void {
    const stream = try address(port).connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var send_buffer: [8192]u8 = undefined;
    var out = stream.writer(testing.io, &send_buffer);
    try out.interface.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n", .{ req.method, req.path, req.host_port orelse port });
    if (req.token) |token| try out.interface.print("Authorization: Bearer {s}\r\n", .{token});
    try out.interface.print("Accept: {s}\r\nContent-Type: application/json\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{
        req.accept, req.extra_headers, req.length orelse req.body.len, req.body,
    });
    try out.interface.flush();
    var read_buffer: [8192]u8 = undefined;
    var in = stream.reader(testing.io, &read_buffer);
    const status_line = (try in.interface.takeDelimiter('\n')) orelse return error.TruncatedResponse;
    var prefix_buffer: [16]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&prefix_buffer, "HTTP/1.1 {d} ", .{status});
    if (!std.mem.startsWith(u8, status_line, prefix)) {
        std.debug.print("{s} {s}: wanted {d}; response: {s}\n", .{ req.method, req.path, status, status_line });
        return error.UnexpectedResponse;
    }
    var content_length: ?usize = null;
    var content_type: ?[]const u8 = null;
    while (true) {
        const line = (try in.interface.takeDelimiter('\n')) orelse return error.TruncatedResponse;
        if (std.mem.eql(u8, line, "\r")) break;
        try testing.expect(!std.ascii.startsWithIgnoreCase(line, "location:"));
        const type_prefix = "content-type: ";
        if (std.ascii.startsWithIgnoreCase(line, type_prefix)) content_type = std.mem.trimEnd(u8, line[type_prefix.len..], "\r");
        const length_prefix = "content-length: ";
        if (std.ascii.startsWithIgnoreCase(line, length_prefix)) {
            const length = std.mem.trimEnd(u8, line[length_prefix.len..], "\r");
            content_length = try std.fmt.parseInt(usize, length, 10);
        }
    }
    if (req.expected_type) |expected| try testing.expectEqualStrings(expected, content_type orelse return error.MissingContentType);
    const body = try in.interface.take(content_length orelse return error.MissingContentLength);
    if (req.exact_body) try testing.expectEqualStrings(needle, body) else try testing.expect(std.mem.indexOf(u8, body, needle) != null);
    if (status == 200) try testing.expectError(error.EndOfStream, in.interface.takeByte());
}

test "run listener serves only authenticated run posts, persists events and shuts down independently" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.db.exec(
        \\INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES
        \\  ('run-a', 'claude', '/fixture', 'fixture', 'running', 1),
        \\  ('run-b', 'claude', '/fixture', 'fixture', 'running', 1);
    );
    const token = try sessions.newToken(testing.io);
    const neighbor_token = try sessions.newToken(testing.io);
    const internal = try tokens.mint(&fixture.app, "run-a", &.{ .report, .guard_hook }, .none, 1);
    const neighbor_internal = try tokens.mint(&fixture.app, "run-b", &.{ .report, .guard_hook }, .none, 1);
    const context: Context = .{ .app = &fixture.app, .deps = .{} };
    var owner: ?*Listener = try Listener.start(testing.allocator, testing.io, context, &token, &internal);
    defer if (owner) |listener| listener.deinit();
    var neighbor: ?*Listener = try Listener.start(testing.allocator, testing.io, context, &neighbor_token, &neighbor_internal);
    defer if (neighbor) |listener| listener.deinit();
    const port = owner.?.port();
    const neighbor_port = neighbor.?.port();
    try testing.expect(port != 0 and neighbor_port != 0 and neighbor_port != port);
    try testing.expectEqual(address(port), owner.?.bound.socket.address);
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .body = report_body }, 200, "\"text\":\"ok\"");
    try expectResponse(port, .{ .path = "/mcp", .expected_type = "text/plain;charset=utf-8", .exact_body = true }, 401, "unauthorized");
    try expectResponse(port, .{ .path = "/api/guard/hook", .expected_type = "application/json" }, 401, "{\"error\":\"unauthorized\"}");
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .accept = "application/json", .expected_type = "application/json" }, 406, "\"jsonrpc\":\"2.0\"");
    try expectResponse(port, .{ .path = "/api/guard/hook", .token = &token, .body = hook_body }, 200, "{\"ok\":true}");
    try expectResponse(port, .{ .path = "/api/guard/hook", .token = &token, .body = cross_run_hook_body }, 403, "forbidden");
    try expectResponse(port, .{ .path = "/api/guard/hook", .token = &token, .body = "{\"runId\":\"run-a\",\"verdict\":\"allow\",\"command\":\"missing-rule\"}" }, 400, "invalid body");
    for ([_][]const u8{ "/mcp", "/api/guard/hook" }) |path| {
        try expectResponse(port, .{ .path = path }, 401, "unauthorized");
        try expectResponse(port, .{ .path = path, .token = &internal }, 401, "unauthorized");
        try expectResponse(port, .{ .path = path, .token = &neighbor_token }, 401, "unauthorized");
        try expectResponse(port, .{ .path = path, .method = "GET", .token = &token }, 405, "method not allowed");
    }
    var dupe_buffer: [128]u8 = undefined;
    const duplicate_auth = try std.fmt.bufPrint(&dupe_buffer, "Authorization: Bearer {s}\r\n", .{&token});
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = duplicate_auth }, 401, "unauthorized");
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .host_port = neighbor_port }, 403, "forbidden host");
    var host_buffer: [48]u8 = undefined;
    const duplicate_host = try std.fmt.bufPrint(&host_buffer, "hOsT: 127.0.0.1:{d}\r\n", .{port});
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = duplicate_host }, 403, "forbidden host");
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = "Transfer-Encoding: chunked\r\n" }, 400, "invalid framing");
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = "Content-Length: 0\r\n" }, 400, "invalid request");
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = "Expect: 100-continue\r\n" }, 417, "expectation failed");
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = "Content-Encoding: gzip\r\n" }, 415, "unsupported content encoding");
    const filler: [8192]u8 = @splat('x');
    const huge_header = "X-Fixture: " ++ filler ++ "\r\n";
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = huge_header }, 431, "");
    const many_headers = comptime blk: {
        const line = "X-Fixture: x\r\n";
        var buf: [line.len * 32]u8 = undefined;
        for (0..32) |i| @memcpy(buf[i * line.len ..][0..line.len], line);
        break :blk buf;
    };
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .extra_headers = &many_headers }, 431, "too many headers");
    try expectResponse(port, .{ .path = "/mcp", .token = &token, .length = server.max_request_body_bytes + 1 }, 413, "");
    for ([_][]const u8{ "/", "/health", "/api/approvals", "/mcp?", "/mcp?x=1", "/api/guard/hook?x=1", "/mcp/", "/%6dcp", "/api/guard//hook" }) |path| {
        try expectResponse(port, .{ .path = path, .token = &token }, 404, "not_found");
    }
    var target_buf: [64]u8 = undefined;
    const absolute_target = try std.fmt.bufPrint(&target_buf, "http://127.0.0.1:{d}/mcp", .{port});
    try expectResponse(port, .{ .path = absolute_target, .token = &token }, 404, "not_found");

    {
        const events = try fixture.db.prepare("SELECT count(DISTINCT source) FROM events WHERE run_id = 'run-a' AND ((source = 'hook' AND kind = 'guard' AND command = 'fixture-command') OR (source = 'mcp' AND kind = 'message' AND EXISTS (SELECT 1 FROM pending_payloads WHERE event_rowid = events.rowid AND pending_payloads.run_id = 'run-a' AND body = 'fixture-report')))");
        defer events.finalize();
        try testing.expect(try events.step());
        try testing.expectEqual(@as(i64, 2), events.int(0));
    }
    {
        const events = try fixture.db.prepare("SELECT count(*) FROM events");
        defer events.finalize();
        try testing.expect(try events.step());
        try testing.expectEqual(@as(i64, 2), events.int(0));
    }

    const idle = try address(port).connect(testing.io, .{ .mode = .stream });
    defer idle.close(testing.io);
    var idle_buffer: [128]u8 = undefined;
    var idle_out = idle.writer(testing.io, &idle_buffer);
    try idle_out.interface.writeAll("POST /mcp HTTP/1.1\r\n");
    try idle_out.interface.flush();
    try testing.io.sleep(.fromMilliseconds(30), .awake);
    const stop_start = std.Io.Clock.awake.now(testing.io);
    owner.?.deinit();
    owner = null;
    const stop_duration = stop_start.durationTo(std.Io.Clock.awake.now(testing.io));
    try testing.expect(stop_duration.toMilliseconds() < 2000);
    try testing.expectError(error.ConnectionRefused, address(port).connect(testing.io, .{ .mode = .stream }));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try tokens.verify(&fixture.app, arena.allocator(), &internal)) != null);
    try testing.expect((try tokens.verify(&fixture.app, arena.allocator(), &token)) == null);
    try expectResponse(neighbor_port, .{ .path = "/mcp", .token = &neighbor_token, .body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}" }, 200, "\"id\":2");
    try tokens.revoke(&fixture.app, "run-b");
    try expectResponse(neighbor_port, .{ .path = "/mcp", .token = &neighbor_token, .body = report_body }, 401, "unauthorized");
    neighbor.?.deinit();
    neighbor = null;
    try testing.expectError(error.ConnectionRefused, address(neighbor_port).connect(testing.io, .{ .mode = .stream }));
}

test "run listener closes the bound socket if accept scheduling fails" {
    const Stub = struct {
        var bound: ?std.Io.net.IpAddress = null;

        fn bind(userdata: ?*anyopaque, ip: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ListenOptions) std.Io.net.IpAddress.ListenError!std.Io.net.Socket {
            const socket = try testing.io.vtable.netListenIp(userdata, ip, options);
            bound = socket.address;
            return socket;
        }

        fn decline(_: ?*anyopaque, _: *std.Io.Group, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque) void) std.Io.ConcurrentError!void {
            return error.ConcurrencyUnavailable;
        }
    };
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var vtable = testing.io.vtable.*;
    vtable.netListenIp = Stub.bind;
    vtable.groupConcurrent = Stub.decline;
    const failing_io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const token: [tokens.token_len]u8 = @splat('x');
    try testing.expectError(error.ConcurrencyUnavailable, Listener.start(testing.allocator, failing_io, .{ .app = &fixture.app, .deps = .{} }, &token, &token));
    const bound = Stub.bound orelse return error.SocketWasNotBound;
    try testing.expect(bound.getPort() != 0);
    try testing.expectError(error.ConnectionRefused, bound.connect(testing.io, .{ .mode = .stream }));
    var rebound = try bound.listen(testing.io, .{});
    rebound.deinit(testing.io);
}

fn partialRequest(port: u16, text: []const u8) !std.Io.net.Stream {
    const stream = try address(port).connect(testing.io, .{ .mode = .stream });
    errdefer stream.close(testing.io);
    var buf: [512]u8 = undefined;
    var out = stream.writer(testing.io, &buf);
    try out.interface.writeAll(text);
    try out.interface.flush();
    return stream;
}

fn expectClosed(stream: std.Io.net.Stream) !void {
    var buf: [1]u8 = undefined;
    var input = stream.reader(testing.io, &buf);
    _ = input.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        error.ReadFailed => if (input.err != null and input.err.? == error.ConnectionResetByPeer) return else return err,
    };
    return error.UnexpectedResponse;
}

test "run listener delivers a rejected head and cancels its bounded closing read" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    const token: [tokens.token_len]u8 = @splat('x');
    var owner: ?*Listener = try Listener.start(testing.allocator, testing.io, .{ .app = &fixture.app, .deps = .{} }, &token, &token);
    defer if (owner) |listener| listener.deinit();
    const port = owner.?.port();
    const filler: [8192]u8 = @splat('x');
    const request = try std.fmt.allocPrint(testing.allocator, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nX-Fixture: {s}\r\n\r\n", .{ port, &filler });
    defer testing.allocator.free(request);
    const stream = try partialRequest(port, request);
    defer stream.close(testing.io);
    var buffer: [1024]u8 = undefined;
    var input = stream.reader(testing.io, &buffer);
    const first = (try input.interface.takeDelimiter('\n')) orelse return error.TruncatedResponse;
    try testing.expect(std.mem.startsWith(u8, first, "HTTP/1.1 431 "));
    while (true) {
        const line = (try input.interface.takeDelimiter('\n')) orelse return error.TruncatedResponse;
        if (std.mem.eql(u8, line, "\r")) break;
    }
    try testing.expectEqualStrings("too many headers", try input.interface.take("too many headers".len));
    try testing.expectError(error.EndOfStream, input.interface.takeByte());
    const started = std.Io.Clock.awake.now(testing.io);
    owner.?.deinit();
    owner = null;
    try testing.expect(started.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 2000);
    try testing.expectError(error.ConnectionRefused, address(port).connect(testing.io, .{ .mode = .stream }));
    const events = try fixture.db.prepare("SELECT count(*) FROM events");
    defer events.finalize();
    try testing.expect(try events.step());
    try testing.expectEqual(@as(i64, 0), events.int(0));
}

test "run listener bounds admitted connections and disconnects stalled heads and bodies" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    const token: [tokens.token_len]u8 = @splat('x');
    const listener = try Listener.start(testing.allocator, testing.io, .{ .app = &fixture.app, .deps = .{} }, &token, &token);
    defer listener.deinit();
    const port = listener.port();
    var body_head: [512]u8 = undefined;
    const partial_body = try std.fmt.bufPrint(&body_head, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 30\r\n\r\n{{", .{ port, &token });
    const slow_body = try partialRequest(port, partial_body);
    defer slow_body.close(testing.io);
    const slow_head = try partialRequest(port, "POST /mcp HTTP/1.1\r\n");
    defer slow_head.close(testing.io);

    var group: [6]std.Io.net.Stream = undefined;
    var open: usize = 0;
    defer for (group[0..open]) |stream| stream.close(testing.io);
    for (&group) |*stream| {
        stream.* = try address(port).connect(testing.io, .{ .mode = .stream });
        open += 1;
    }
    const start = std.Io.Clock.awake.now(testing.io);
    while (listener.active.load(.monotonic) != 8) {
        try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    const excess = try address(port).connect(testing.io, .{ .mode = .stream });
    defer excess.close(testing.io);
    try expectClosed(excess);
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
    try expectClosed(slow_head);
    try expectClosed(slow_body);
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 3000);
    try expectResponse(port, .{ .path = "/mcp" }, 401, "unauthorized");
}

test "run listeners join independently while shutdowns overlap" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    const token: [tokens.token_len]u8 = @splat('x');
    const context: Context = .{ .app = &fixture.app, .deps = .{} };
    const survivor = try Listener.start(testing.allocator, testing.io, context, &token, &token);
    defer survivor.deinit();

    var first: ?*Listener = try Listener.start(testing.allocator, testing.io, context, &token, &token);
    defer if (first) |listener| listener.deinit();
    var second: ?*Listener = try Listener.start(testing.allocator, testing.io, context, &token, &token);
    defer if (second) |listener| listener.deinit();
    const first_port = first.?.port();
    const second_port = second.?.port();
    var first_head: [512]u8 = undefined;
    const pending_body = try std.fmt.bufPrint(&first_head, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Length: 30\r\n\r\n{{", .{ first_port, &token });
    const first_idle = try partialRequest(first_port, pending_body);
    defer first_idle.close(testing.io);
    const second_idle = try partialRequest(second_port, "POST /api/guard/hook HTTP/1.1\r\n");
    defer second_idle.close(testing.io);

    const now = std.Io.Clock.awake.now(testing.io);
    while (first.?.active.load(.monotonic) != 1 or second.?.active.load(.monotonic) != 1) {
        try testing.expect(now.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    var shutdowns: std.Io.Group = .init;
    defer shutdowns.cancel(testing.io);
    const begin = std.Io.Clock.awake.now(testing.io);
    try shutdowns.concurrent(testing.io, Listener.deinit, .{first.?});
    first = null;
    try shutdowns.concurrent(testing.io, Listener.deinit, .{second.?});
    second = null;
    try shutdowns.await(testing.io);
    try testing.expect(begin.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
    try expectClosed(first_idle);
    try expectClosed(second_idle);
    try testing.expectError(error.ConnectionRefused, address(first_port).connect(testing.io, .{ .mode = .stream }));
    try testing.expectError(error.ConnectionRefused, address(second_port).connect(testing.io, .{ .mode = .stream }));
    try expectResponse(survivor.port(), .{ .path = "/mcp" }, 401, "unauthorized");
}

test "run listener closes admitted connections on terminal failure and holds the port until released" {
    const Stub = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        var failure: std.Io.Event = .unset;

        fn fail(userdata: ?*anyopaque, socket: std.Io.net.Socket.Handle, options: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
            switch (calls.fetchAdd(1, .monotonic)) {
                0 => return error.ConnectionAborted,
                1 => return testing.io.vtable.netAccept(userdata, socket, options),
                else => {
                    try failure.wait(testing.io);
                    return error.SocketNotListening;
                },
            }
        }
    };
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var vtable = testing.io.vtable.*;
    vtable.netAccept = Stub.fail;
    const failing_io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const token: [tokens.token_len]u8 = @splat('x');
    var abort: std.Io.Event = .unset;
    var listener: ?*Listener = try Listener.start(testing.allocator, failing_io, .{ .app = &fixture.app, .deps = .{}, .admission_abort = &abort }, &token, &token);
    defer if (listener) |owned| owned.deinit();

    const bound = address(listener.?.port());
    const idle = try partialRequest(bound.getPort(), "POST /mcp HTTP/1.1\r\n");
    defer idle.close(testing.io);
    const start = std.Io.Clock.awake.now(testing.io);
    while (Stub.calls.load(.acquire) != 3) {
        try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    Stub.failure.set(testing.io);
    while (!listener.?.admissionFailed() or !abort.isSet() or listener.?.active.load(.monotonic) != 0) {
        try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 1000);
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try expectClosed(idle);
    try testing.expectError(error.AddressInUse, bound.listen(testing.io, .{}));
    try testing.expect(listener.?.stop());
    listener = null;
    try testing.expectError(error.ConnectionRefused, bound.connect(testing.io, .{ .mode = .stream }));
}

test "run listener keeps the MCP infrastructure error body outside JSON-RPC" {
    const App = @import("../app.zig").App;
    var app = App.init(testing.allocator, testing.io);
    defer app.deinit();
    const token: [tokens.token_len]u8 = @splat('x');
    const listener = try Listener.start(testing.allocator, testing.io, .{ .app = &app, .deps = .{} }, &token, &token);
    defer listener.deinit();
    try expectResponse(listener.port(), .{
        .path = "/mcp",
        .token = &token,
        .body = report_body,
        .expected_type = "text/plain;charset=utf-8",
        .exact_body = true,
    }, 500, "internal");
    try expectResponse(listener.port(), .{
        .path = "/api/guard/hook",
        .token = &token,
        .body = hook_body,
        .expected_type = "application/json",
        .exact_body = true,
    }, 500, "{\"error\":\"internal\"}");
}
