const std = @import("std");
const endpoint = @import("safe_endpoint.zig");
const crypto = @import("web_push_crypto.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Tls = std.crypto.tls.Client;
const base64 = std.base64.url_safe_no_pad;
const max_request = std.math.maxInt(u16);
const max_relay_body = 32 * 1024;
const max_head = 8192;
const timeout_s = 10;
const relay_ready: u8 = 1;

pub const RelayAuthorization = struct {
    context: *const anyopaque,
    check: *const fn (*const anyopaque) anyerror!bool,
};

const Request = struct {
    endpoint: []const u8,
    body: []const u8,
    headers: Headers,
    test_mode: bool,
};

const Headers = union(enum) {
    browser: struct { authorization: []const u8, urgent: bool },
    relay: struct { signature: ?[]const u8 },

    fn bodyLimit(headers: Headers) usize {
        return switch (headers) {
            .browser => crypto.max_body,
            .relay => max_relay_body,
        };
    }

    fn valid(headers: Headers) bool {
        const value = switch (headers) {
            .browser => |browser| browser.authorization,
            .relay => |relay| relay.signature orelse return true,
        };
        for (value) |ch| if (ch < 32 or ch > 126) return false;
        return value.len != 0;
    }
};

const WorkerResult = struct {
    status: u16 = 0,
    invalid_endpoint: bool = false,
    dns_lookup_failed: bool = false,
};

const Event = union(enum) {
    reply: anyerror!WorkerResult,
    timeout: Io.Cancelable!void,
};

pub fn send(
    gpa: Allocator,
    io: Io,
    url: []const u8,
    authorization: []const u8,
    ciphertext: []const u8,
    urgent: bool,
    test_mode: bool,
) !u16 {
    return submit(gpa, io, url, ciphertext, .{ .browser = .{ .authorization = authorization, .urgent = urgent } }, test_mode, null);
}

pub fn sendRelay(gpa: Allocator, io: Io, url: []const u8, body: []const u8, signature: ?[]const u8, test_mode: bool, authorization: RelayAuthorization) !u16 {
    return submit(gpa, io, url, body, .{ .relay = .{ .signature = signature } }, test_mode, authorization);
}

fn submit(gpa: Allocator, io: Io, url: []const u8, body: []const u8, headers: Headers, test_mode: bool, authorization: ?RelayAuthorization) !u16 {
    if (body.len == 0 or body.len > headers.bodyLimit()) return error.RequestTooLarge;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const encoded = try arena.alloc(u8, base64.Encoder.calcSize(body.len));
    const request = try std.json.Stringify.valueAlloc(arena, Request{
        .endpoint = url,
        .body = base64.Encoder.encode(encoded, body),
        .headers = headers,
        .test_mode = test_mode,
    }, .{});
    if (request.len > max_request) return error.RequestTooLarge;

    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    var events: [2]Event = undefined;
    var pending: Io.Select(Event) = .init(io, &events);
    defer pending.cancelDiscard();
    try pending.concurrent(.timeout, Io.Timeout.sleep, .{ deadline, io });
    try pending.concurrent(.reply, sendWorker, .{ arena, io, request, authorization });
    const result = switch (try pending.await()) {
        .reply => |reply| try reply,
        .timeout => |elapsed| {
            try elapsed;
            return error.PushTimeout;
        },
    };
    if (result.invalid_endpoint) return error.InvalidEndpoint;
    if (result.dns_lookup_failed) return error.DnsLookupFailed;
    if (result.status == 0) return error.PushUnavailable;
    return result.status;
}

fn sendWorker(arena: Allocator, io: Io, request: []const u8, authorization: ?RelayAuthorization) !WorkerResult {
    const binary = try std.process.executablePathAlloc(io, arena);
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ binary, "__web-push-send" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    var input_buffer: [512]u8 = undefined;
    var input = child.stdin.?.writerStreaming(io, &input_buffer);
    try input.interface.writeInt(u16, @intCast(request.len), .big);
    try input.interface.writeAll(request);
    try input.interface.flush();

    var output_buffer: [128]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &output_buffer);
    if (authorization) |auth| {
        if (try output.interface.peekByte() == relay_ready) {
            _ = try output.interface.takeByte();
            if (!try auth.check(auth.context)) return error.RelayNotAuthorized;
            try input.interface.writeByte(relay_ready);
            try input.interface.flush();
        }
    }
    const bytes = try output.interface.allocRemaining(arena, .limited(128));
    const exit = try child.wait(io);
    if (exit != .exited or exit.exited != 0) return error.PushWorkerFailed;
    return std.json.parseFromSliceLeaky(WorkerResult, arena, bytes, .{});
}

fn readRequest(arena: Allocator, input: *Io.Reader) !Request {
    const length = try input.takeInt(u16, .big);
    if (length == 0) return error.InvalidRequest;
    const bytes = try arena.alloc(u8, length);
    try input.readSliceAll(bytes);
    return std.json.parseFromSliceLeaky(Request, arena, bytes, .{});
}

pub fn sendCommand(init: std.process.Init) u8 {
    _ = std.c.alarm(timeout_s + 2);
    const arena = init.arena.allocator();
    var buffer: [512]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(init.io, &buffer);
    const request = readRequest(arena, &input.interface) catch return 1;
    const result = deliver(arena, init.io, request, &input.interface);
    const bytes = std.json.Stringify.valueAlloc(arena, result, .{}) catch return 1;
    Io.File.stdout().writeStreamingAll(init.io, bytes) catch return 1;
    return 0;
}

fn deliver(arena: Allocator, io: Io, request: Request, input: *Io.Reader) WorkerResult {
    if (!request.headers.valid()) return .{};
    const size = base64.Decoder.calcSizeForSlice(request.body) catch return .{};
    if (size == 0 or size > request.headers.bodyLimit()) return .{};
    const body = arena.alloc(u8, size) catch return .{};
    base64.Decoder.decode(body, request.body) catch return .{};
    const destination = endpoint.resolveDelivery(arena, request.endpoint, request.test_mode) catch |err| switch (err) {
        error.InvalidEndpoint => return .{ .invalid_endpoint = true },
        error.DnsLookupFailed => return .{ .dns_lookup_failed = true },
        else => return .{},
    };
    const status = post(arena, io, destination, body, request.headers, input) catch return .{};
    return .{ .status = status };
}

fn post(
    arena: Allocator,
    io: Io,
    destination: endpoint.DeliveryEndpoint,
    body: []const u8,
    headers: Headers,
    authorization: *Io.Reader,
) !u16 {
    const stream = try destination.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(io);
    var input: [Tls.min_buffer_len]u8 = undefined;
    var output: [Tls.min_buffer_len]u8 = undefined;
    var network_reader = stream.reader(io, &input);
    var network_writer = stream.writer(io, &output);
    if (!destination.secure) {
        try awaitRelayAuthorization(io, authorization, headers);
        try writeRequest(&network_writer.interface, destination, body, headers);
        try network_writer.interface.flush();
        return readStatus(&network_reader.interface);
    }

    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(arena);
    const now = Io.Clock.real.now(io);
    try bundle.rescan(arena, io, now);
    var trust_lock: Io.RwLock = .init;
    var entropy: [Tls.Options.entropy_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &entropy);
    try io.randomSecure(&entropy);
    var tls_in: [Tls.min_buffer_len]u8 = undefined;
    var tls_out: [Tls.min_buffer_len]u8 = undefined;
    var tls = try Tls.init(&network_reader.interface, &network_writer.interface, .{
        .host = .{ .explicit = destination.tls_host },
        .ca = .{ .bundle = .{ .gpa = arena, .io = io, .lock = &trust_lock, .bundle = &bundle } },
        .read_buffer = &tls_in,
        .write_buffer = &tls_out,
        .entropy = &entropy,
        .realtime_now = now,
    });
    try awaitRelayAuthorization(io, authorization, headers);
    try writeRequest(&tls.writer, destination, body, headers);
    try tls.writer.flush();
    try network_writer.interface.flush();
    return readStatus(&tls.reader);
}

fn awaitRelayAuthorization(io: Io, input: *Io.Reader, headers: Headers) !void {
    if (headers != .relay) return;
    try Io.File.stdout().writeStreamingAll(io, &.{relay_ready});
    if (try input.takeByte() != relay_ready) return error.RelayNotAuthorized;
}

fn writeRequest(writer: *Io.Writer, destination: endpoint.DeliveryEndpoint, body: []const u8, headers: Headers) !void {
    const scheme = if (destination.secure) "https://" else "http://";
    try writer.print("POST {s} HTTP/1.1\r\nHost: {s}\r\n", .{ destination.target, destination.origin[scheme.len..] });
    switch (headers) {
        .browser => |browser| try writer.print(
            "Authorization: {s}\r\nContent-Encoding: aes128gcm\r\nContent-Type: application/octet-stream\r\n" ++
                "TTL: 86400\r\nUrgency: {s}\r\n",
            .{ browser.authorization, if (browser.urgent) "high" else "normal" },
        ),
        .relay => |relay| {
            try writer.writeAll("Content-Type: application/json\r\nUser-Agent: harness-push-relay\r\n");
            if (relay.signature) |signature| try writer.print("X-Harness-Push-Signature: {s}\r\n", .{signature});
        },
    }
    try writer.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len});
    try writer.writeAll(body);
}

fn readStatus(input: *Io.Reader) !u16 {
    var reader: std.http.Reader = .{ .in = input, .interface = undefined, .state = .ready, .max_head_len = max_head };
    for (0..5) |_| {
        const head = try reader.receiveHead();
        if (head.len > max_head) return error.HttpHeadersOversize;
        const response = try std.http.Client.Response.Head.parse(head);
        const status = @backingInt(response.status);
        if (status >= 200) return status;
        if (status == 101) return error.InvalidPushResponse;
        reader.state = .ready;
    }
    return error.InvalidPushResponse;
}

test "web push transport reads final status without following redirects or consuming the body" {
    var response: Io.Reader = .fixed("HTTP/1.1 103 Early Hints\r\nLink: </fixture>\r\n\r\n" ++
        "HTTP/1.1 307 Temporary Redirect\r\nLocation: /redirect\r\nContent-Length: 4\r\n\r\nbody");
    try std.testing.expectEqual(@as(u16, 307), try readStatus(&response));
    try std.testing.expectEqualStrings("body", response.buffered());
}
