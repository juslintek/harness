const std = @import("std");
const Store = @import("../agents/keys.zig").Store;
const ids = @import("../ids.zig");
const transport = @import("web_push_transport.zig");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const Allocator = std.mem.Allocator;
pub const Authorization = transport.RelayAuthorization;
pub const Result = @import("web_push.zig").Result;
pub const Platform = enum { ios, android };

pub const Subscription = struct {
    relayUrl: []const u8,
    platform: Platform = .ios,
    appId: []const u8,
    pushToken: []const u8,
    secretName: ?[]const u8 = null,
};

pub const Payload = struct {
    kind: []const u8,
    tag: []const u8,
    url: []const u8,
};

const Link = struct {
    origin: []const u8,
    path: []const u8,

    fn fromUrl(url: []const u8) !Link {
        const colon = std.mem.find(u8, url, "://") orelse return error.InvalidNotificationUrl;
        const authority_start = colon + 3;
        const rest = url[authority_start..];
        const authority_len = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
        if (authority_len == 0) return error.InvalidNotificationUrl;
        const origin_end = authority_start + authority_len;
        return .{ .origin = url[0..origin_end], .path = url[origin_end..] };
    }
};

fn uriComponentByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-_.!~*'()", byte) != null;
}

fn deepLink(arena: Allocator, path: []const u8) ![]const u8 {
    var route = std.mem.cutPrefix(u8, path, "/") orelse path;
    if (std.mem.startsWith(u8, route, "#/")) route = route[1..];
    if (std.mem.cutPrefix(u8, route, "/approvals/")) |id| {
        if (id.len > 0) return std.fmt.allocPrint(arena, "harness://approvals/{s}", .{id});
    }
    if (std.mem.cutPrefix(u8, route, "/o/")) |chat| {
        if (std.mem.findScalar(u8, chat, '/')) |org_end| {
            if (std.mem.cutPrefix(u8, chat[org_end..], "/chat/")) |channel| {
                if (org_end > 0 and channel.len > 0) return std.fmt.allocPrint(arena, "harness://chat/{s}/{s}", .{ chat[0..org_end], channel });
            }
        }
    }
    if (std.mem.cutPrefix(u8, route, "/runs/")) |id| {
        if (id.len > 0) return std.fmt.allocPrint(arena, "harness://runs/{s}", .{id});
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("harness://open?path=");
    try std.Uri.Component.percentEncode(&out.writer, path, uriComponentByte);
    return out.written();
}

fn encode(arena: Allocator, subscription: Subscription, n: Payload, now: i64) ![]const u8 {
    const link = try Link.fromUrl(n.url);
    const urgent = std.mem.eql(u8, n.kind, "approval_requested") or std.mem.eql(u8, n.kind, "run_blocked");
    return std.json.Stringify.valueAlloc(arena, .{
        .version = @as(u8, 1),
        .platform = subscription.platform,
        .appId = subscription.appId,
        .pushToken = subscription.pushToken,
        .kind = n.kind,
        .urgency = if (urgent) @as([]const u8, "time-sensitive") else "active",
        .tag = n.tag,
        .deepLink = try deepLink(arena, link.path),
        .instanceOrigin = link.origin,
        .ts = now,
    }, .{});
}

const signature_prefix = "sha256=";
const Signature = [signature_prefix.len + 2 * HmacSha256.mac_length]u8;

fn sign(secret: []const u8, body: []const u8) Signature {
    var digest: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&digest, body, secret);
    return signature_prefix.* ++ std.fmt.bytesToHex(digest, .lower);
}

fn statusResult(arena: Allocator, status: u16) !Result {
    if (status >= 200 and status < 300) return .{ .ok = true };
    return .{
        .retry = status == 429 or status >= 500,
        .gone = status == 404 or status == 410,
        .reason = try std.fmt.allocPrint(arena, "push relay answered {d}", .{status}),
    };
}

fn transportFailure(err: anyerror) !Result {
    return switch (err) {
        error.Canceled, error.OutOfMemory => err,
        error.RelayNotAuthorized => .{ .reason = "target unavailable" },
        error.InvalidEndpoint => .{ .gone = true, .reason = "invalid relay url" },
        error.DnsLookupFailed => .{ .retry = true, .reason = "invalid relay url" },
        else => .{ .retry = true, .reason = "push relay unreachable" },
    };
}

const signing_unavailable: Result = .{ .retry = true, .reason = "push relay signing key unavailable" };

pub fn send(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    keys: *Store,
    subscription: Subscription,
    n: Payload,
    test_mode: bool,
    authorization: Authorization,
) !Result {
    const body = try encode(arena, subscription, n, ids.nowMs(io));
    var signing_arena = std.heap.ArenaAllocator.init(gpa);
    defer signing_arena.deinit();
    var signature: ?Signature = null;
    if (subscription.secretName) |alias| {
        if (!std.mem.startsWith(u8, alias, "push.")) return signing_unavailable;
        const secret = keys.getNamed(signing_arena.allocator(), alias) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return signing_unavailable,
        };
        signature = sign(secret orelse return signing_unavailable, body);
    }
    const status = transport.sendRelay(
        gpa,
        io,
        subscription.relayUrl,
        body,
        if (signature) |*value| value else null,
        test_mode,
        authorization,
    ) catch |err| return transportFailure(err);
    return statusResult(arena, status);
}

const testing = std.testing;
const fixture_subscription: Subscription = .{
    .relayUrl = "http://127.0.0.1:8000/unused",
    .platform = .android,
    .appId = "dev.harness.mobile",
    .pushToken = "synthetic-device-token",
};

test "mobile relay envelope matches Bun JSON and HMAC exactly" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const body = try encode(arena, fixture_subscription, .{
        .kind = "approval_requested",
        .tag = "approval:one",
        .url = "https://harness.example.test:8443/#/approvals/one%2Ftwo",
    }, 1700000000123);
    const expected =
        \\{"version":1,"platform":"android","appId":"dev.harness.mobile","pushToken":"synthetic-device-token","kind":"approval_requested","urgency":"time-sensitive","tag":"approval:one","deepLink":"harness://approvals/one%2Ftwo","instanceOrigin":"https://harness.example.test:8443","ts":1700000000123}
    ;
    try testing.expectEqualStrings(expected, body);
    try testing.expectEqualStrings(
        "sha256=24417f7035310200a7eb05396be18c70a297338930f00913e0ef6913f0f6991e",
        &sign("synthetic-signing-secret", body),
    );
}

test "mobile relay keeps known native links and percent encodes fallback paths" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const cases = [_][2][]const u8{
        .{ "/#/o/team%20one/chat/thread%2Ftwo", "harness://chat/team%20one/thread%2Ftwo" },
        .{ "/#/runs/run-99", "harness://runs/run-99" },
        .{ "/#/settings/💬?message=a+b", "harness://open?path=%2F%23%2Fsettings%2F%F0%9F%92%AC%3Fmessage%3Da%2Bb" },
        .{ "/#/o/team/chat/", "harness://open?path=%2F%23%2Fo%2Fteam%2Fchat%2F" },
    };
    for (cases) |item| try testing.expectEqualStrings(item[1], try deepLink(arena, item[0]));
    const chat = try encode(arena, fixture_subscription, .{
        .kind = "mention",
        .tag = "message:fixture",
        .url = "http://localhost:9000/#/o/team/chat/general",
    }, 0);
    try testing.expect(std.mem.find(u8, chat, "\"urgency\":\"active\"") != null);
    const blocked = try encode(arena, fixture_subscription, .{
        .kind = "run_blocked",
        .tag = "run:run-99",
        .url = "http://localhost:9000/#/runs/run-99",
    }, 0);
    try testing.expect(std.mem.find(u8, blocked, "\"urgency\":\"time-sensitive\"") != null);
}

test "mobile relay maps terminal and retryable delivery outcomes" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try testing.expect((try statusResult(arena, 204)).ok);
    for ([_]u16{ 404, 410 }) |status| {
        const result = try statusResult(arena, status);
        try testing.expect(result.gone and !result.retry);
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "push relay answered {d}", .{status}), result.reason.?);
    }
    for ([_]u16{ 429, 503 }) |status| {
        const result = try statusResult(arena, status);
        try testing.expect(result.retry and !result.gone);
    }
    const redirect = try statusResult(arena, 302);
    try testing.expect(!redirect.ok and !redirect.gone and !redirect.retry);
    const unsafe = try transportFailure(error.InvalidEndpoint);
    try testing.expect(unsafe.gone and !unsafe.retry);
    const dns = try transportFailure(error.DnsLookupFailed);
    try testing.expect(dns.retry and !dns.gone);
    try testing.expectEqualStrings("invalid relay url", dns.reason.?);
    try testing.expectEqualStrings("push relay unreachable", (try transportFailure(error.PushTimeout)).reason.?);
}

test "mobile relay skips sends when a configured signing alias is unavailable" {
    const runner = @import("../agents/runner.zig");
    const Fixture = struct {
        fn neverAuthorize(_: *const anyopaque) !bool {
            return error.UnexpectedSend;
        }

        fn unexpected(_: *anyopaque, _: Allocator, _: []const []const u8, _: i64, _: []const @import("../agents/specs.zig").EnvPair) runner.Error!runner.Out {
            return error.Canceled;
        }
    };
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var keys: Store = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .home = home_buf[0..try home.dir.realPath(testing.io, &home_buf)],
        .env = &env,
        .runner = .{ .ctx = &env, .run_fn = Fixture.unexpected },
    };
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var subscription = fixture_subscription;
    subscription.relayUrl = "";
    const payload: Payload = .{
        .kind = "dm",
        .tag = "message:fixture",
        .url = "http://localhost:9000/#/o/team/chat/general",
    };
    const authorization: Authorization = .{ .context = &env, .check = Fixture.neverAuthorize };
    for ([_][]const u8{ "push.stale", "email.password" }) |alias| {
        subscription.secretName = alias;
        try testing.expectEqual(signing_unavailable, try send(testing.allocator, arena, testing.io, &keys, subscription, payload, true, authorization));
    }
    try home.dir.writeFile(testing.io, .{ .sub_path = "secrets.json", .data = "[" });
    subscription.secretName = "push.stale";
    try testing.expectEqual(signing_unavailable, try send(testing.allocator, arena, testing.io, &keys, subscription, payload, true, authorization));
}
