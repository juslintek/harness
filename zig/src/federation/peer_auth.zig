const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");

const Ed25519 = std.crypto.sign.Ed25519;
pub const spki_prefix = "\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00";
const window_ms = 5 * 60_000;
const nonce_ttl_ms = 10 * 60_000;

const PeerLookup = struct {
    arena: std.mem.Allocator,
    id: []const u8,
};

fn readKey(db: sqlite.Db, args: PeerLookup) !?[]const u8 {
    const stmt = try codes.prepared(db, "SELECT public_key FROM peers WHERE id = ? AND revoked_at IS NULL", &.{.{ .text = args.id }});
    defer stmt.finalize();
    return if (try stmt.step()) try stmt.textAlloc(args.arena, 0) else null;
}

fn decodeExact(dest: []u8, encoded: []const u8) bool {
    const base64 = std.base64;
    const uses_url_alphabet = std.mem.findAny(u8, encoded, "-_") != null;
    const padded = std.mem.endsWith(u8, encoded, "=");
    const decoder = if (uses_url_alphabet)
        (if (padded) base64.url_safe.Decoder else base64.url_safe_no_pad.Decoder)
    else
        (if (padded) base64.standard.Decoder else base64.standard_no_pad.Decoder);
    if ((decoder.calcSizeForSlice(encoded) catch return false) != dest.len) return false;
    decoder.decode(dest, encoded) catch return false;
    return true;
}

pub fn publicKey(encoded: []const u8) ?Ed25519.PublicKey {
    var spki: [spki_prefix.len + Ed25519.PublicKey.encoded_length]u8 = undefined;
    var compact: [std.base64.standard.Encoder.calcSize(spki.len)]u8 = undefined;
    var len: usize = 0;
    for (encoded) |byte| {
        if (std.ascii.isWhitespace(byte)) continue;
        if (len == compact.len) return null;
        compact[len] = switch (byte) {
            '-' => '+',
            '_' => '/',
            else => byte,
        };
        len += 1;
    }
    if (!decodeExact(&spki, compact[0..len]) or !std.mem.startsWith(u8, &spki, spki_prefix)) return null;
    return Ed25519.PublicKey.fromBytes(spki[spki_prefix.len..].*) catch null;
}

pub fn validSignature(encoded_key: []const u8, message: []const u8, signature: []const u8) bool {
    const key = publicKey(encoded_key) orelse return false;
    var bytes: [Ed25519.Signature.encoded_length]u8 = undefined;
    if (!decodeExact(&bytes, signature)) return false;
    Ed25519.Signature.fromBytes(bytes).verifyStrict(message, key) catch return false;
    return true;
}

const Acceptance = struct {
    id: []const u8,
    key: []const u8,
    nonce: []const u8,
    now: i64,
};

fn accept(db: sqlite.Db, args: Acceptance) !bool {
    const active = try codes.exists(db, "SELECT 1 FROM peers WHERE id = ? AND public_key = ? AND revoked_at IS NULL", &.{
        .{ .text = args.id }, .{ .text = args.key },
    });
    if (!active) return false;
    try codes.execute(db, "DELETE FROM fed_nonces WHERE at < ?", &.{.{ .int = args.now - nonce_ttl_ms }});
    const added = try codes.touched(db, "INSERT INTO fed_nonces (nonce, at) VALUES (?, ?) ON CONFLICT(nonce) DO NOTHING RETURNING nonce", &.{
        .{ .text = args.nonce }, .{ .int = args.now },
    });
    if (added != 1) return false;
    try codes.execute(db, "UPDATE peers SET last_seen_at = ? WHERE id = ?", &.{ .{ .int = args.now }, .{ .text = args.id } });
    return true;
}

pub fn authenticate(call: *Call) !?[]const u8 {
    const arena = call.res.arena;
    const req = call.req;
    const sender = try middleware.joinedHeader(arena, req, "x-harness-instance") orelse return null;
    const timestamp = try middleware.joinedHeader(arena, req, "x-harness-timestamp") orelse return null;
    if (timestamp.len == 0 or timestamp.len > 15) return null;
    for (timestamp) |byte| if (!std.ascii.isDigit(byte)) return null;
    const signed_at = std.fmt.parseInt(i64, timestamp, 10) catch return null;
    const app = call.services.app;
    const now = ids.nowMs(app.io);
    if (signed_at < now - window_ms or signed_at > now + window_ms) return null;

    const nonce = try middleware.joinedHeader(arena, req, "x-harness-nonce") orelse return null;
    if (nonce.len == 0 or nonce.len > 100) return null;
    const signature = try middleware.joinedHeader(arena, req, "x-harness-signature") orelse return null;
    const key = try codes.run(app, PeerLookup{ .arena = arena, .id = sender }, readKey) orelse return null;

    const target = if (req.url.query.len != 0) req.url.raw else req.url.path;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(req.body() orelse "", &digest, .{});
    const body_hash = std.fmt.bytesToHex(digest, .lower);
    const message = try std.fmt.allocPrint(arena, "{s}\n{s}\n{s}\n{s}\n{s}\n{s}\n{s}", .{
        @tagName(req.method), target, timestamp, nonce, &body_hash, sender, &call.services.health.instance_id,
    });
    if (!validSignature(key, message, signature)) return null;
    if (!try codes.runTx(app, Acceptance{ .id = sender, .key = key, .nonce = nonce, .now = now }, accept)) return null;
    return sender;
}

pub fn ping(call: *Call) !void {
    _ = try authenticate(call) orelse return headers.sendError(call.res, 401, "unauthorized");
    if (!std.mem.eql(u8, call.req.url.path, "/federation/ping")) return headers.sendHonoNotFound(call.res);
    try headers.sendJson(call.res, .{ .ok = true, .instanceId = &call.services.health.instance_id });
}
