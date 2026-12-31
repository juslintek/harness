const std = @import("std");
const Store = @import("../agents/keys.zig").Store;
const ids = @import("../ids.zig");
const endpoint = @import("safe_endpoint.zig");
const crypto = @import("web_push_crypto.zig");
const vapid = @import("vapid.zig");
const transport = @import("web_push_transport.zig");

const Allocator = std.mem.Allocator;

pub const Subscription = struct {
    endpoint: []const u8,
    p256dh: []const u8,
    auth: []const u8,
};

pub const Payload = struct {
    title: []const u8,
    body: []const u8,
    url: []const u8,
    tag: []const u8,
    urgent: bool,
};

pub const Result = struct {
    ok: bool = false,
    retry: bool = false,
    gone: bool = false,
    reason: ?[]const u8 = null,
};

const invalid: Result = .{ .gone = true, .reason = "invalid push subscription" };
const unreachable_service: Result = .{ .retry = true, .reason = "push service unreachable" };

fn subject(url: []const u8) []const u8 {
    const prefix = "https://";
    if (!std.mem.startsWith(u8, url, prefix)) return "mailto:push@localhost";
    const rest = url[prefix.len..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    return url[0 .. prefix.len + end];
}

pub fn send(gpa: Allocator, arena: Allocator, io: std.Io, keys: *Store, subscription: Subscription, n: Payload, test_mode: bool) !Result {
    var receiver: [65]u8 = undefined;
    var auth: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &auth);
    if (!crypto.decodeKey(&receiver, subscription.p256dh) or !crypto.decodeKey(&auth, subscription.auth)) return invalid;
    const audience = endpoint.deliveryOrigin(arena, subscription.endpoint, test_mode) catch |err| switch (err) {
        error.InvalidEndpoint => return invalid,
        else => return err,
    };
    const plaintext = try std.json.Stringify.valueAlloc(arena, .{
        .title = n.title,
        .body = n.body,
        .url = n.url,
        .tag = n.tag,
    }, .{});
    const ciphertext = crypto.encrypt(arena, io, plaintext, &receiver, &auth) catch |err| switch (err) {
        error.InvalidReceiverKey, error.InvalidAuthSecret => return invalid,
        error.PayloadTooLarge => return .{ .reason = "push payload too large" },
        else => return err,
    };
    const authorization = try vapid.authorization(arena, keys, audience, subject(n.url), ids.nowMs(io));
    const status = transport.send(gpa, io, subscription.endpoint, authorization, ciphertext, n.urgent, test_mode) catch |err| switch (err) {
        error.InvalidEndpoint => return invalid,
        error.DnsLookupFailed => return .{ .retry = true, .reason = "invalid push subscription" },
        error.Canceled => return err,
        else => return unreachable_service,
    };
    if (status >= 200 and status < 300) return .{ .ok = true };
    return .{
        .retry = status == 429 or status >= 500,
        .gone = status == 404 or status == 410,
        .reason = try std.fmt.allocPrint(arena, "push service answered {d}", .{status}),
    };
}
