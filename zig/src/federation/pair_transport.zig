const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const pair_path = "/federation/pair";
pub const feed_path = "/federation/changes";
pub const lease_path = "/federation/lease";
pub const lease_release_path = "/federation/lease/release";
pub const note_path = "/federation/note";
const max_origin_bytes = 270;
const max_request_bytes = 16 * 1024;
const max_note_request_bytes = 1024 * 1024;
const max_pair_reply_bytes = 16 * 1024;
const max_feed_reply_bytes = 16 * 1024 * 1024;
const max_signed_post_reply_bytes = 64 * 1024;
const WorkerExit = enum(u8) { ok, peer_failed, resource_failure, trust_store_failure, body_too_large };

pub const SignedRequest = struct {
    target: []const u8,
    instance: []const u8,
    timestamp: []const u8,
    nonce: []const u8,
    signature: []const u8,
};

pub const SignedPost = struct {
    signed: SignedRequest,
    body: []const u8,
};

const Request = union(enum) {
    pair: []const u8,
    feed: SignedRequest,
    signed_post: SignedPost,

    fn replyLimit(self: Request) usize {
        return switch (self) {
            .pair => max_pair_reply_bytes,
            .feed => max_feed_reply_bytes,
            .signed_post => max_signed_post_reply_bytes,
        };
    }

    fn oversized(self: Request) anyerror {
        return switch (self) {
            .pair => error.InvalidReply,
            .feed, .signed_post => error.BodyTooLarge,
        };
    }
};

pub const Reply = struct {
    status: u16,
    body: []const u8,
};

pub fn origin(arena: Allocator, raw: []const u8) (Allocator.Error || error{ InvalidUrl, HttpsRequired, UrlCredentials })![]const u8 {
    const input = std.mem.trim(u8, raw, " \t\r\n");
    for (input) |byte| {
        if (std.ascii.isControl(byte) or byte == '\\') return error.InvalidUrl;
    }
    const scheme_end = std.mem.findScalar(u8, input, ':') orelse return error.InvalidUrl;
    const supplied_scheme = input[0..scheme_end];
    if (supplied_scheme.len == 0 or !std.ascii.isAlphabetic(supplied_scheme[0])) return error.InvalidUrl;
    for (supplied_scheme) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') return error.InvalidUrl;
    }
    const secure = std.ascii.eqlIgnoreCase(supplied_scheme, "https");
    if (!secure and !std.ascii.eqlIgnoreCase(supplied_scheme, "http")) return error.HttpsRequired;
    const authority_prefix = input[scheme_end + 1 ..];
    if (!std.mem.startsWith(u8, authority_prefix, "//")) return error.InvalidUrl;
    const rest = authority_prefix[2..];
    const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.findScalar(u8, authority, '@') != null) return error.UrlCredentials;
    if (authority.len == 0 or authority.len > max_origin_bytes) return error.InvalidUrl;

    var host_end = std.mem.findScalar(u8, authority, ':') orelse authority.len;
    if (authority[0] == '[') {
        host_end = 1 + (std.mem.findScalar(u8, authority, ']') orelse return error.InvalidUrl);
    }
    const host = authority[0..host_end];
    const port_spec = authority[host_end..];
    var port: ?u16 = null;
    if (port_spec.len > 0) {
        if (port_spec[0] != ':') return error.InvalidUrl;
        if (port_spec.len > 1) {
            for (port_spec[1..]) |byte| {
                if (!std.ascii.isDigit(byte)) return error.InvalidUrl;
            }
            port = std.fmt.parseInt(u16, port_spec[1..], 10) catch return error.InvalidUrl;
        }
    }
    var buffer: [max_origin_bytes]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    writer.writeAll(if (secure) "https://" else "http://") catch unreachable;
    if (std.mem.startsWith(u8, host, "[")) {
        const address = Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return error.InvalidUrl;
        if (!address.interface.isNone()) return error.InvalidUrl;
        if (!secure and !std.mem.eql(u8, host, "[::1]")) return error.HttpsRequired;
        writeIpv6(&writer, address.bytes) catch unreachable;
    } else {
        Io.net.HostName.validate(host) catch return error.InvalidUrl;
        if (!secure and !std.ascii.eqlIgnoreCase(host, "localhost") and
            !std.mem.eql(u8, host, "127.0.0.1")) return error.HttpsRequired;
        const dns_or_ip = try canonicalDnsOrIpv4(host);
        for (dns_or_ip) |byte| writer.writeByte(std.ascii.toLower(byte)) catch unreachable;
    }
    if (port) |number| {
        if (number != (if (secure) @as(u16, 443) else 80)) writer.print(":{d}", .{number}) catch unreachable;
    }
    return arena.dupe(u8, writer.buffered());
}

fn canonicalDnsOrIpv4(host: []const u8) error{InvalidUrl}![]const u8 {
    const bare = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    const last_label = if (std.mem.findScalarLast(u8, bare, '.')) |dot| bare[dot + 1 ..] else bare;
    const hexadecimal = std.ascii.startsWithIgnoreCase(last_label, "0x");
    const digits = if (hexadecimal) last_label[2..] else last_label;
    for (digits) |byte| {
        if (!(if (hexadecimal) std.ascii.isHex(byte) else std.ascii.isDigit(byte))) return host;
    }
    _ = Io.net.Ip4Address.parse(bare, 0) catch return error.InvalidUrl;
    return bare;
}

fn writeIpv6(writer: *Io.Writer, bytes: [16]u8) Io.Writer.Error!void {
    var words: [8]u16 = undefined;
    var longest_start: usize = 0;
    var longest_len: usize = 0;
    var zeros: usize = 0;
    for (&words, 0..) |*word, ind| {
        word.* = std.mem.readInt(u16, bytes[ind * 2 ..][0..2], .big);
        zeros = if (word.* == 0) zeros + 1 else 0;
        if (zeros > longest_len) {
            longest_len = zeros;
            longest_start = ind + 1 - zeros;
        }
    }
    try writer.writeByte('[');
    var index: usize = 0;
    while (index < words.len) {
        if (longest_len > 1 and index == longest_start) {
            try writer.writeAll("::");
            index += longest_len;
            continue;
        }
        if (index != 0 and !(longest_len > 1 and index == longest_start + longest_len)) try writer.writeByte(':');
        try writer.print("{x}", .{words[index]});
        index += 1;
    }
    try writer.writeByte(']');
}

const WorkerEvent = union(enum) {
    deadline: Io.Cancelable!void,
    reply: anyerror!Reply,
};

pub fn post(arena: Allocator, io: Io, canonical_origin: []const u8, json_body: []const u8) !Reply {
    if (canonical_origin.len == 0 or canonical_origin.len > max_origin_bytes or
        json_body.len == 0 or json_body.len > max_request_bytes) return error.InvalidPairRequest;
    return perform(arena, io, canonical_origin, .{ .pair = json_body }, null);
}

pub fn getWithTimeout(arena: Allocator, io: Io, canonical_origin: []const u8, signed: SignedRequest, timeout: ?Io.Timeout) !Reply {
    if (!validFeedRequest(signed)) return error.InvalidFeedRequest;
    return perform(arena, io, canonical_origin, .{ .feed = signed }, timeout);
}

pub fn postSigned(arena: Allocator, io: Io, canonical_origin: []const u8, request: SignedPost) !Reply {
    if (!validSigningFields(request.signed) or request.body.len == 0 or request.body.len > postLimit(request.signed.target))
        return error.InvalidSignedPost;
    return perform(arena, io, canonical_origin, .{ .signed_post = request }, null);
}

fn perform(arena: Allocator, io: Io, canonical_origin: []const u8, request: Request, timeout: ?Io.Timeout) !Reply {
    if (canonical_origin.len == 0 or canonical_origin.len > max_origin_bytes) return error.InvalidUrl;
    const seconds: i64 = switch (request) {
        .pair => 10,
        .feed => 15,
        .signed_post => 5,
    };
    const default_timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } };
    const deadline = (timeout orelse default_timeout).toDeadline(io);
    if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    var events: [2]WorkerEvent = undefined;
    var select: Io.Select(WorkerEvent) = .init(io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.deadline, Io.Timeout.sleep, .{ deadline, io });
    try select.concurrent(.reply, runWorker, .{ scratch.allocator(), io, canonical_origin, request });
    const reply = switch (try select.await()) {
        .deadline => |result| {
            try result;
            return error.Timeout;
        },
        .reply => |result| try result,
    };
    if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
    if (reply.status == 0) return error.InvalidReply;
    if (reply.status >= 300 and reply.status <= 399) return error.RedirectRefused;
    return .{ .status = reply.status, .body = try arena.dupe(u8, reply.body) };
}

fn writeField(writer: *Io.Writer, field: []const u8) !void {
    try writer.writeInt(u16, @intCast(field.len), .big);
    try writer.writeAll(field);
}

fn readField(reader: *Io.Reader, buffer: []u8) ![]u8 {
    const length = try reader.takeInt(u16, .big);
    if (length == 0 or length > buffer.len) return error.InvalidRequest;
    try reader.readSliceAll(buffer[0..length]);
    return buffer[0..length];
}

fn writeSignedRequest(writer: *Io.Writer, canonical_origin: []const u8, signed: SignedRequest) !void {
    for ([_][]const u8{ canonical_origin, signed.target, signed.instance, signed.timestamp, signed.nonce, signed.signature }) |field| {
        try writeField(writer, field);
    }
}

fn runWorker(arena: Allocator, io: Io, canonical_origin: []const u8, request: Request) !Reply {
    const command = switch (request) {
        .pair => "__federation-pair-post",
        .feed => "__federation-feed-get",
        .signed_post => "__federation-lease-post",
    };
    var executable: [std.fs.max_path_bytes]u8 = undefined;
    const length = try std.process.executablePath(io, &executable);
    var env: std.process.Environ.Map = .init(std.heap.page_allocator);
    defer env.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ executable[0..length], command },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    var write_buffer: [512]u8 = undefined;
    var input = child.stdin.?.writerStreaming(io, &write_buffer);
    switch (request) {
        .pair => |body| {
            try input.interface.writeInt(u16, @intCast(canonical_origin.len), .big);
            try input.interface.writeInt(u16, @intCast(body.len), .big);
            try input.interface.writeAll(canonical_origin);
            try input.interface.writeAll(body);
        },
        .feed => |feed| try writeSignedRequest(&input.interface, canonical_origin, feed),
        .signed_post => |post_request| {
            try writeSignedRequest(&input.interface, canonical_origin, post_request.signed);
            try input.interface.writeInt(u32, @intCast(post_request.body.len), .big);
            try input.interface.writeAll(post_request.body);
        },
    }
    try input.interface.flush();

    var read_buffer: [512]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &read_buffer);
    var status_bytes: [2]u8 = undefined;
    const status_len = try output.interface.readSliceShort(&status_bytes);
    const body = output.interface.allocRemaining(arena, .limited(request.replyLimit())) catch |err| switch (err) {
        error.StreamTooLong => return request.oversized(),
        else => return err,
    };
    if (body.len > request.replyLimit()) return request.oversized();
    const term = try child.wait(io);
    if (term != .exited) return error.PairWorkerFailure;
    return switch (std.enums.fromInt(WorkerExit, term.exited) orelse return error.PairWorkerFailure) {
        .ok => if (status_len != status_bytes.len) error.PairTransportFailed else Reply{
            .status = std.mem.readInt(u16, &status_bytes, .big),
            .body = body,
        },
        .peer_failed => error.PairTransportFailed,
        .resource_failure => error.PairWorkerResourceFailure,
        .trust_store_failure => error.PairWorkerTrustStoreFailure,
        .body_too_large => request.oversized(),
    };
}

pub fn postCommand(init: std.process.Init) u8 {
    return workerCommand(init, .pair);
}

pub fn getCommand(init: std.process.Init) u8 {
    return workerCommand(init, .feed);
}

pub fn leaseCommand(init: std.process.Init) u8 {
    return workerCommand(init, .signed_post);
}

fn workerCommand(init: std.process.Init, kind: std.meta.Tag(Request)) u8 {
    const reply = readAndSend(init.gpa, init.io, kind) catch |err| switch (err) {
        error.InvalidReply => Reply{ .status = 0, .body = "" },
        error.BodyTooLarge => return @backingInt(WorkerExit.body_too_large),
        error.OutOfMemory, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => return @backingInt(WorkerExit.resource_failure),
        error.CertificateBundleLoadFailure => return @backingInt(WorkerExit.trust_store_failure),
        else => return @backingInt(WorkerExit.peer_failed),
    };
    defer if (reply.body.len != 0) init.gpa.free(reply.body);
    var buffer: [512]u8 = undefined;
    var output = Io.File.stdout().writerStreaming(init.io, &buffer);
    output.interface.writeInt(u16, reply.status, .big) catch return @backingInt(WorkerExit.resource_failure);
    output.interface.writeAll(reply.body) catch return @backingInt(WorkerExit.resource_failure);
    output.interface.flush() catch return @backingInt(WorkerExit.resource_failure);
    return @backingInt(WorkerExit.ok);
}

fn validToken(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

fn validFeedRequest(feed: SignedRequest) bool {
    if (!std.mem.startsWith(u8, feed.target, feed_path ++ "?since=") or feed.target.len > 64) return false;
    var query = std.mem.splitSequence(u8, feed.target[(feed_path ++ "?since=").len..], "&limit=");
    const since = query.next().?;
    const limit = query.next() orelse return false;
    if (query.next() != null or !validDigits(since) or !validDigits(limit)) return false;
    return validSigningFields(feed);
}

fn postLimit(target: []const u8) usize {
    if (std.mem.eql(u8, target, note_path)) return max_note_request_bytes;
    if (std.mem.eql(u8, target, lease_path) or std.mem.eql(u8, target, lease_release_path)) return max_request_bytes;
    return 0;
}

fn validSigningFields(signed: SignedRequest) bool {
    return signed.instance.len <= 128 and validToken(signed.instance) and
        signed.timestamp.len <= 15 and validDigits(signed.timestamp) and
        signed.nonce.len == 22 and validToken(signed.nonce) and
        signed.signature.len == 86 and validToken(signed.signature);
}

fn validDigits(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn readAndSend(gpa: Allocator, io: Io, kind: std.meta.Tag(Request)) !Reply {
    var read_buffer: [512]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &read_buffer);
    var url: [max_origin_bytes]u8 = undefined;
    switch (kind) {
        .pair => {
            const origin_len = try input.interface.takeInt(u16, .big);
            const body_len = try input.interface.takeInt(u16, .big);
            if (origin_len == 0 or origin_len > url.len or body_len == 0 or body_len > max_request_bytes) return error.InvalidPairRequest;
            var body: [max_request_bytes]u8 = undefined;
            try input.interface.readSliceAll(url[0..origin_len]);
            try input.interface.readSliceAll(body[0..body_len]);
            return send(gpa, io, url[0..origin_len], .{ .pair = body[0..body_len] });
        },
        .feed, .signed_post => {
            const canonical_origin = try readField(&input.interface, &url);
            var target: [64]u8 = undefined;
            var instance: [128]u8 = undefined;
            var timestamp: [15]u8 = undefined;
            var nonce: [22]u8 = undefined;
            var signature: [86]u8 = undefined;
            const signed: SignedRequest = .{
                .target = try readField(&input.interface, &target),
                .instance = try readField(&input.interface, &instance),
                .timestamp = try readField(&input.interface, &timestamp),
                .nonce = try readField(&input.interface, &nonce),
                .signature = try readField(&input.interface, &signature),
            };
            if (kind == .feed) {
                if (!validFeedRequest(signed)) return error.InvalidFeedRequest;
                return send(gpa, io, canonical_origin, .{ .feed = signed });
            }
            const body_len = try input.interface.takeInt(u32, .big);
            if (!validSigningFields(signed) or body_len == 0 or body_len > postLimit(signed.target))
                return error.InvalidSignedPost;
            const body = try gpa.alloc(u8, body_len);
            defer gpa.free(body);
            try input.interface.readSliceAll(body);
            return send(gpa, io, canonical_origin, .{ .signed_post = .{ .signed = signed, .body = body } });
        },
    }
}

fn send(gpa: Allocator, io: Io, canonical_origin: []const u8, outgoing: Request) !Reply {
    const normalized = try origin(gpa, canonical_origin);
    defer gpa.free(normalized);
    if (!std.mem.eql(u8, normalized, canonical_origin)) return error.InvalidUrl;

    const path = switch (outgoing) {
        .pair => pair_path,
        .feed => |feed| feed.target,
        .signed_post => |post_request| post_request.signed.target,
    };
    const target = try std.mem.concat(gpa, u8, &.{ canonical_origin, path });
    defer gpa.free(target);
    const uri = try std.Uri.parse(target);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const secure = std.mem.eql(u8, uri.scheme, "https");
    const host = uri.host.?.percent_encoded;
    const connection = if (!secure)
        try connectLoopback(&client, host, uri.port orelse 80)
    else if (host[0] == '[') blk: {
        const now = Io.Clock.real.now(io);
        client.ca_bundle.rescan(gpa, io, now) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return error.CertificateBundleLoadFailure,
        };
        client.now = now;
        break :blk try client.connectTcp(.{ .bytes = host[1 .. host.len - 1] }, uri.port orelse 443, .tls);
    } else null;
    var signed_headers: [4]std.http.Header = undefined;
    const signing = switch (outgoing) {
        .pair => null,
        .feed => |feed| feed,
        .signed_post => |post_request| post_request.signed,
    };
    if (signing) |signed| {
        signed_headers = .{
            .{ .name = "x-harness-instance", .value = signed.instance },
            .{ .name = "x-harness-timestamp", .value = signed.timestamp },
            .{ .name = "x-harness-nonce", .value = signed.nonce },
            .{ .name = "x-harness-signature", .value = signed.signature },
        };
    }
    var request = try client.request(if (outgoing == .feed) .GET else .POST, uri, .{
        .connection = connection,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .accept_encoding = .{ .override = "identity" },
            .content_type = if (outgoing == .feed) .omit else .{ .override = "application/json" },
        },
        .extra_headers = if (signing != null) &signed_headers else &.{},
    });
    defer {
        if (request.connection) |conn| conn.closing = true;
        request.deinit();
    }
    switch (outgoing) {
        .pair => |body| try request.sendBodyComplete(@constCast(body)),
        .feed => try request.sendBodiless(),
        .signed_post => |post_request| try request.sendBodyComplete(@constCast(post_request.body)),
    }

    var response = try request.receiveHead(&.{});
    const status = @backingInt(response.head.status);
    const class = response.head.status.class();
    if (class != .success and (outgoing != .signed_post or class == .redirect)) return .{ .status = status, .body = "" };
    if (response.head.content_encoding != .identity) return error.InvalidReply;
    const max_reply_bytes = outgoing.replyLimit();
    if (response.head.content_length) |length| {
        if (length > max_reply_bytes) return outgoing.oversized();
    }
    var transfer_buffer: [256]u8 = undefined;
    const bytes = response.reader(&transfer_buffer).allocRemaining(gpa, .limited(max_reply_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return outgoing.oversized(),
        error.ReadFailed => return error.InvalidReply,
        else => return err,
    };
    if (bytes.len > max_reply_bytes) {
        gpa.free(bytes);
        return outgoing.oversized();
    }
    return .{ .status = status, .body = bytes };
}

fn connectLoopback(client: *std.http.Client, host: []const u8, port: u16) !*std.http.Client.Connection {
    if (std.mem.eql(u8, host, "[::1]")) return client.connectTcp(.{ .bytes = "::1" }, port, .plain);
    return client.connectTcp(.{ .bytes = "127.0.0.1" }, port, .plain) catch |err| {
        if (!std.mem.eql(u8, host, "localhost") or err != error.ConnectionRefused) return err;
        return client.connectTcp(.{ .bytes = "::1" }, port, .plain);
    };
}

test "pairing origin normalizes schemes, hosts, ports and paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("https://peer.example", try origin(a, " HTTPS://Peer.Example:0443/pair?q=x#y "));
    try std.testing.expectEqualStrings("http://localhost", try origin(a, "http://LOCALHOST:80"));
    try std.testing.expectEqualStrings("http://127.0.0.1:1234", try origin(a, "http://127.0.0.1:1234/pair"));
    try std.testing.expectEqualStrings("http://[::1]:1234", try origin(a, "http://[::1]:1234#fragment"));
    try std.testing.expectEqualStrings("https://[2001:db8::1]", try origin(a, "https://[2001:0DB8:0:0:0:0:0:1]:443"));
    try std.testing.expectEqualStrings("https://[::ffff:c000:201]", try origin(a, "https://[::ffff:192.0.2.1]"));
    try std.testing.expectEqualStrings("https://192.0.2.1", try origin(a, "https://192.0.2.1."));
}

test "pairing origin refuses credentials and ambiguous or nonloopback plaintext URLs" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UrlCredentials, origin(a, "https://user:pass@peer.example"));
    try std.testing.expectError(error.UrlCredentials, origin(a, "http://localhost@evil.example"));
    try std.testing.expectError(error.HttpsRequired, origin(a, "http://localhost.example"));
    try std.testing.expectError(error.HttpsRequired, origin(a, "http://localhost."));
    try std.testing.expectError(error.HttpsRequired, origin(a, "http://127.1"));
    try std.testing.expectError(error.HttpsRequired, origin(a, "http://[0:0:0:0:0:0:0:1]"));
    try std.testing.expectError(error.InvalidUrl, origin(a, "https://peer.example:65536"));
    try std.testing.expectError(error.InvalidUrl, origin(a, "https://peer.example:80_80"));
    try std.testing.expectError(error.InvalidUrl, origin(a, "https://[::1]ignored:443"));
    try std.testing.expectError(error.InvalidUrl, origin(a, "https://peer.example\\@localhost"));
    try std.testing.expectError(error.InvalidUrl, origin(a, "https://0177.0.0.1"));
    try std.testing.expectError(error.InvalidUrl, origin(a, "https://peer.123"));
}
