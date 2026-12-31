const std = @import("std");
const origins = @import("../federation/pair_transport.zig");
const json = @import("../json.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const max_body = 1_000_000;
const max_input = 16 * 1024;
const timeout_s = 5;

const Discovery = struct {
    issuer: json.Str,
    authorization_endpoint: json.Str,
    token_endpoint: json.Str,
    jwks_uri: json.Str,
};

pub const Endpoints = struct {
    authorization: std.Uri,
    token: std.Uri,
    jwks: std.Uri,
};

pub fn endpoint(arena: Allocator, raw: []const u8) !std.Uri {
    for (raw) |byte| if (std.ascii.isWhitespace(byte)) return error.InvalidUrl;
    if (std.mem.findScalar(u8, raw, '#') != null) return error.InvalidUrl;
    const origin = try origins.origin(arena, raw);
    const authority = (std.mem.find(u8, raw, "://") orelse return error.InvalidUrl) + 3;
    const end = std.mem.findAnyPos(u8, raw, authority, "/?") orelse raw.len;
    const uri = try std.Uri.parse(try std.mem.concat(arena, u8, &.{ origin, raw[end..] }));
    if (uri.host == null or uri.user != null or uri.password != null) return error.InvalidUrl;
    return uri;
}

pub fn discover(gpa: Allocator, arena: Allocator, io: Io, issuer: []const u8) !Endpoints {
    const base = if (std.mem.endsWith(u8, issuer, "/")) issuer[0 .. issuer.len - 1] else issuer;
    const url = try std.fmt.allocPrint(arena, "{s}/.well-known/openid-configuration", .{base});
    const doc = try request(Discovery, gpa, arena, io, try endpoint(arena, url), null);
    if (!std.mem.eql(u8, doc.issuer.text, issuer)) return error.InvalidDiscovery;
    return .{
        .authorization = try endpoint(arena, doc.authorization_endpoint.text),
        .token = try endpoint(arena, doc.token_endpoint.text),
        .jwks = try endpoint(arena, doc.jwks_uri.text),
    };
}

pub const Field = struct { []const u8, []const u8 };

fn isFormByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "*-._", byte) != null;
}

fn fieldValue(writer: *Io.Writer, value: []const u8) !void {
    var words = std.mem.splitScalar(u8, value, ' ');
    try std.Uri.Component.percentEncode(writer, words.first(), isFormByte);
    while (words.next()) |word| {
        try writer.writeByte('+');
        try std.Uri.Component.percentEncode(writer, word, isFormByte);
    }
}

fn appendFields(writer: *Io.Writer, fields: []const Field, existing: bool) !void {
    for (fields, 0..) |field, index| {
        if (existing or index != 0) try writer.writeByte('&');
        try writer.print("{s}=", .{field[0]});
        try fieldValue(writer, field[1]);
    }
}

pub fn form(arena: Allocator, fields: []const Field) ![]const u8 {
    var output: Io.Writer.Allocating = .init(arena);
    defer output.deinit();
    try appendFields(&output.writer, fields, false);
    return try output.toOwnedSlice();
}

fn replaces(arena: Allocator, pair: []const u8, fields: []const Field) !bool {
    const end = std.mem.findScalar(u8, pair, '=') orelse pair.len;
    const key: std.Uri.Component = .{ .percent_encoded = pair[0..end] };
    const decoded = try key.toRawMaybeAlloc(arena);
    for (fields) |field| {
        if (std.mem.eql(u8, decoded, field[0])) return true;
    }
    return false;
}

pub fn authorizationUrl(arena: Allocator, uri: std.Uri, fields: []const Field) ![]const u8 {
    var output: Io.Writer.Allocating = .init(arena);
    defer output.deinit();
    var kept = false;
    if (uri.query) |query| {
        var pairs = std.mem.splitScalar(u8, query.percent_encoded, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0 or try replaces(arena, pair, fields)) continue;
            if (kept) try output.writer.writeByte('&');
            try output.writer.writeAll(pair);
            kept = true;
        }
    }
    try appendFields(&output.writer, fields, kept);
    var target = uri;
    target.query = .{ .percent_encoded = output.written() };
    return std.fmt.allocPrint(arena, "{f}", .{target});
}

const Event = union(enum) { reply: anyerror![]const u8, timeout: Io.Cancelable!void };

pub fn request(comptime T: type, gpa: Allocator, arena: Allocator, io: Io, uri: std.Uri, body: ?[]const u8) !T {
    const url = try std.fmt.allocPrint(arena, "{f}", .{uri});
    const payload: []const u8 = body orelse "";
    if (url.len > max_input or payload.len > max_input) return error.ProviderRequestTooLarge;
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var events: [2]Event = undefined;
    var pending: Io.Select(Event) = .init(io, &events);
    defer pending.cancelDiscard();
    try pending.concurrent(.timeout, Io.Timeout.sleep, .{ deadline, io });
    try pending.concurrent(.reply, fetchWorker, .{ scratch.allocator(), io, url, payload });
    const bytes = switch (try pending.await()) {
        .reply => |result| try result,
        .timeout => return error.ProviderTimeout,
    };
    if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.ProviderTimeout;
    var options = json.parse_options;
    options.allocate = .alloc_always;
    return std.json.parseFromSliceLeaky(T, arena, bytes, options);
}

fn fetchWorker(alloc: Allocator, io: Io, url: []const u8, body: []const u8) ![]const u8 {
    const binary = try std.process.executablePathAlloc(io, alloc);
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ binary, "__oidc-fetch" },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    var input_buffer: [512]u8 = undefined;
    var input = child.stdin.?.writerStreaming(io, &input_buffer);
    try input.interface.writeInt(u16, @intCast(url.len), .big);
    try input.interface.writeInt(u16, @intCast(body.len), .big);
    try input.interface.writeAll(url);
    try input.interface.writeAll(body);
    try input.interface.flush();
    var output_buffer: [512]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &output_buffer);
    const bytes = try output.interface.allocRemaining(alloc, .limited(max_body));
    const result = try child.wait(io);
    if (result != .exited or result.exited != 0) return error.ProviderResponse;
    return bytes;
}

fn readRequest(alloc: Allocator, io: Io) ![]const u8 {
    var input_buffer: [512]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &input_buffer);
    const url_len = try input.interface.takeInt(u16, .big);
    const body_len = try input.interface.takeInt(u16, .big);
    if (url_len == 0 or url_len > max_input or body_len > max_input) return error.ProviderRequestTooLarge;
    const url = try alloc.alloc(u8, url_len);
    const body = try alloc.alloc(u8, body_len);
    try input.interface.readSliceAll(url);
    try input.interface.readSliceAll(body);
    return fetch(alloc, io, try endpoint(alloc, url), if (body.len == 0) null else body);
}

pub fn fetchCommand(init: std.process.Init) u8 {
    _ = std.c.alarm(timeout_s);
    const bytes = readRequest(init.arena.allocator(), init.io) catch return 1;
    Io.File.stdout().writeStreamingAll(init.io, bytes) catch return 1;
    return 0;
}

fn connectionFor(client: *std.http.Client, uri: std.Uri) !?*std.http.Client.Connection {
    const host = uri.host.?.percent_encoded;
    if (std.mem.eql(u8, uri.scheme, "http")) {
        if (std.mem.eql(u8, host, "[::1]")) {
            return try client.connectTcp(.{ .bytes = "::1" }, uri.port orelse 80, .plain);
        }
        return client.connectTcp(.{ .bytes = "127.0.0.1" }, uri.port orelse 80, .plain) catch |err| {
            if (!std.mem.eql(u8, host, "localhost") or err != error.ConnectionRefused) return err;
            return try client.connectTcp(.{ .bytes = "::1" }, uri.port orelse 80, .plain);
        };
    }
    if (host[0] != '[') return null;
    const now = Io.Clock.real.now(client.io);
    try client.ca_bundle.rescan(client.allocator, client.io, now);
    client.now = now;
    return try client.connectTcp(.{ .bytes = host[1 .. host.len - 1] }, uri.port orelse 443, .tls);
}

fn fetch(alloc: Allocator, io: Io, uri: std.Uri, body: ?[]const u8) ![]const u8 {
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    var req = try client.request(if (body == null) .GET else .POST, uri, .{
        .connection = try connectionFor(&client, uri),
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .accept_encoding = .{ .override = "identity" },
            .content_type = if (body == null) .omit else .{ .override = "application/x-www-form-urlencoded" },
        },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json" }},
    });
    defer {
        if (req.connection) |conn| conn.closing = true;
        req.deinit();
    }
    if (body) |value| try req.sendBodyComplete(@constCast(value)) else try req.sendBodiless();
    var res = try req.receiveHead(&.{});
    if (res.head.status.class() != .success or res.head.content_encoding != .identity) return error.ProviderResponse;
    if (res.head.content_length) |length| if (length > max_body) return error.StreamTooLong;
    var buffer: [256]u8 = undefined;
    return res.reader(&buffer).allocRemaining(alloc, .limited(max_body));
}

test "oidc endpoint keeps provider query fields and replaces authorization fields" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const uri = try endpoint(arena, "https://provider.test/login?tenant=x&st%61te=old");
    const target = try authorizationUrl(arena, uri, &.{ .{ "state", "new" }, .{ "scope", "openid email" } });
    try std.testing.expectEqualStrings("https://provider.test/login?tenant=x&state=new&scope=openid+email", target);
    try std.testing.expectError(error.HttpsRequired, endpoint(arena, "http://provider.test/login"));
    try std.testing.expectError(error.InvalidUrl, endpoint(arena, "https://provider.test/login#fragment"));
}
