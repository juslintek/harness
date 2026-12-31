const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const App = @import("../app.zig").App;
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const identity = @import("identity.zig");
const peer_auth = @import("peer_auth.zig");
const transport = @import("pair_transport.zig");

const invite_ttl_ms = 15 * 60_000;

pub const Peer = struct {
    instanceId: []const u8,
    name: []const u8,
    url: []const u8,
    publicKey: []const u8,
    proof: []const u8,
};

const PairBody = struct {
    instanceId: json.Str,
    name: json.Str,
    url: json.Str,
    publicKey: json.Str,
    proof: json.Str,
    token: ?std.json.Value = null,

    fn peer(self: PairBody) error{InvalidBody}!Peer {
        if (!isIdentifier(self.instanceId.text) or
            !bounded(self.name.text, 1, 100) or !bounded(self.url.text, 0, 500) or
            peer_auth.publicKey(self.publicKey.text) == null or !bounded(self.proof.text, 1, 200))
            return error.InvalidBody;
        return .{
            .instanceId = self.instanceId.text,
            .name = self.name.text,
            .url = self.url.text,
            .publicKey = self.publicKey.text,
            .proof = self.proof.text,
        };
    }
};

fn bounded(value: []const u8, min: usize, max: usize) bool {
    const len = parity.codePoints(value) catch return false;
    return len >= min and len <= max;
}

fn isIdentifier(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

const Direction = enum { request, answer };
const Proof = struct {
    direction: Direction,
    token: []const u8,
    signer: []const u8,
    other: []const u8,
    url: []const u8,

    fn message(self: Proof, arena: std.mem.Allocator) ![]const u8 {
        return std.json.Stringify.valueAlloc(arena, [_][]const u8{
            "harness-pair/v2", @tagName(self.direction), self.token, self.signer, self.other, self.url,
        }, .{});
    }

    fn sign(self: Proof, arena: std.mem.Allocator, own: identity.Identity) ![]const u8 {
        const signature = (try own.key_pair.sign(try self.message(arena), null)).toBytes();
        const encoder = std.base64.url_safe_no_pad.Encoder;
        return encoder.encode(try arena.alloc(u8, encoder.calcSize(signature.len)), &signature);
    }

    fn valid(self: Proof, arena: std.mem.Allocator, peer: Peer) !bool {
        return peer_auth.validSignature(peer.publicKey, try self.message(arena), peer.proof);
    }
};

const Invite = struct { hash: []const u8, creator: []const u8, expires: i64 };

fn saveInvite(db: sqlite.Db, args: Invite) !void {
    try codes.execute(db, "INSERT INTO fed_invites (hash, created_by, expires_at) VALUES (?, ?, ?) ON CONFLICT(hash) DO NOTHING", &.{
        .{ .text = args.hash }, .{ .text = args.creator }, .{ .int = args.expires },
    });
}

pub fn importDeployInvite(app: *App, home: []const u8) !void {
    const io = app.io;
    var dir = try std.Io.Dir.cwd().openDir(io, home, .{});
    defer dir.close(io);
    const path = "pair-invite";
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .file) {
        std.log.warn("ignoring nonregular deploy pairing invite", .{});
        return;
    }
    var bytes: [1025]u8 = undefined;
    const token = read: {
        const file = try dir.openFile(io, path, .{ .allow_directory = false, .follow_symlinks = false });
        defer file.close(io);
        var buffer: [1024]u8 = undefined;
        var reader = file.reader(io, &buffer);
        const size = try reader.interface.readSliceShort(&bytes);
        break :read if (size == bytes.len) null else parity.jsTrim(bytes[0..size]);
    };
    const value = token orelse "";
    if (isIdentifier(value)) {
        const hash = sessions.tokenHash(value);
        try codes.run(app, Invite{ .hash = &hash, .creator = "deploy", .expires = ids.nowMs(io) + invite_ttl_ms }, saveInvite);
    } else {
        std.log.warn("discarding invalid deploy pairing invite", .{});
    }
    try dir.deleteFile(io, path);
}

pub fn invite(call: *Call) !void {
    if (!std.mem.eql(u8, call.req.url.path, "/api/federation/invites")) return headers.sendHonoNotFound(call.res);
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const now = ids.nowMs(app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const token = try sessions.newToken(app.io);
    const hash = sessions.tokenHash(&token);
    const expires = now + invite_ttl_ms;
    try codes.run(app, Invite{ .hash = &hash, .creator = actor.user_id, .expires = expires }, saveInvite);
    call.res.status = 201;
    try headers.sendJson(call.res, .{ .token = &token, .expiresAt = expires });
}

const PeerWrite = struct { peer: Peer, now: i64 };

fn savePeer(db: sqlite.Db, args: PeerWrite) !bool {
    const peer = args.peer;
    const key = peer_auth.publicKey(peer.publicKey) orelse return error.InvalidBody;
    const spki = peer_auth.spki_prefix.* ++ key.toBytes();
    const encoder = std.base64.standard.Encoder;
    var encoded: [encoder.calcSize(spki.len)]u8 = undefined;
    const canonical = encoder.encode(&encoded, &spki);
    var existing_id = false;
    {
        const active = try db.prepare("SELECT id, url, public_key FROM peers WHERE revoked_at IS NULL");
        defer active.finalize();
        while (try active.step()) {
            const id = (try active.text(0)) orelse return error.InvalidPeer;
            const url = (try active.text(1)) orelse return error.InvalidPeer;
            const stored = peer_auth.publicKey((try active.text(2)) orelse return error.InvalidPeer);
            const same_key = if (stored) |existing| std.mem.eql(u8, &key.toBytes(), &existing.toBytes()) else false;
            if (std.mem.eql(u8, peer.instanceId, id)) {
                if (!same_key or !std.mem.eql(u8, peer.url, url)) return false;
                existing_id = true;
            } else if (same_key) return false;
        }
    }
    if (existing_id) {
        return 1 == try codes.touched(db, "UPDATE peers SET name = ?, paired_at = ? WHERE id = ? RETURNING id", &.{
            .{ .text = peer.name }, .{ .int = args.now }, .{ .text = peer.instanceId },
        });
    }
    return 1 == try codes.touched(db,
        \\INSERT INTO peers (id, name, url, public_key, paired_at) VALUES (?, ?, ?, ?, ?)
        \\ON CONFLICT(id) DO NOTHING RETURNING id
    , &.{
        .{ .text = peer.instanceId }, .{ .text = peer.name }, .{ .text = peer.url },
        .{ .text = canonical },       .{ .int = args.now },
    });
}

const Acceptance = struct { write: PeerWrite, hash: []const u8 };

fn spendInvite(db: sqlite.Db, args: Acceptance) !bool {
    if (try codes.exists(db, "SELECT 1 FROM peers WHERE id = ? AND revoked_at IS NOT NULL", &.{.{ .text = args.write.peer.instanceId }}))
        return false;
    if (1 != try codes.touched(
        db,
        "UPDATE fed_invites SET used_at = ? WHERE hash = ? AND used_at IS NULL AND expires_at > ? RETURNING hash",
        &.{ .{ .int = args.write.now }, .{ .text = args.hash }, .{ .int = args.write.now } },
    )) return false;
    return savePeer(db, args.write);
}

pub fn accept(call: *Call) !void {
    if (!std.mem.eql(u8, call.req.url.path, "/federation/pair")) {
        _ = try peer_auth.authenticate(call) orelse return headers.sendError(call.res, 401, "unauthorized");
        return headers.sendHonoNotFound(call.res);
    }
    const arena = call.res.arena;
    const body = try headers.parseBody(PairBody, call.req);
    const token = switch (body.token orelse return error.InvalidBody) {
        .string => |value| value,
        else => return error.InvalidBody,
    };
    const peer = try body.peer();
    if (!isIdentifier(token)) return error.InvalidBody;
    const origin = transport.origin(arena, peer.url) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (!std.mem.eql(u8, origin, peer.url)) return error.InvalidBody;
    const request = Proof{ .direction = .request, .token = token, .signer = peer.instanceId, .other = "", .url = origin };
    if (!try request.valid(arena, peer)) return error.InvalidBody;

    const own = try identity.load(call);
    if (std.mem.eql(u8, own.instance_id, peer.instanceId)) return error.InvalidBody;
    const own_url = try transport.origin(arena, call.origin);
    const answer = Proof{ .direction = .answer, .token = token, .signer = own.instance_id, .other = peer.instanceId, .url = own_url };
    const signature = try answer.sign(arena, own);
    const app = call.services.app;
    const hash = sessions.tokenHash(token);
    if (!try codes.runTx(app, Acceptance{
        .write = .{ .peer = peer, .now = ids.nowMs(app.io) },
        .hash = &hash,
    }, spendInvite)) return headers.sendError(call.res, 403, "invite refused");
    try headers.sendJson(call.res, Peer{ .instanceId = own.instance_id, .name = own.name, .url = own_url, .publicKey = own.public_key, .proof = signature });
}

pub fn dial(call: *Call) !void {
    if (!std.mem.eql(u8, call.req.url.path, "/api/federation/peers/pair")) return headers.sendHonoNotFound(call.res);
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const now = ids.nowMs(app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const body = try headers.parseBody(struct { url: json.Str, token: json.Str }, call.req);
    if (!bounded(body.url.text, 0, 500) or !bounded(body.token.text, 1, 200)) return error.InvalidBody;
    const arena = call.res.arena;
    const target = transport.origin(arena, body.url.text) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.HttpsRequired => return headers.sendError(call.res, 400, "url must be https"),
        error.UrlCredentials => return headers.sendError(call.res, 400, "url must not carry credentials"),
        else => return headers.sendError(call.res, 400, "invalid url"),
    };
    const own_url = try transport.origin(arena, call.origin);
    const own = try identity.load(call);
    switch (try pairWith(arena, app, own, own_url, target, body.token.text, null)) {
        .paired => |peer| try headers.sendJson(call.res, .{ .id = peer.instanceId, .name = peer.name }),
        .refused => |status| try headers.sendError(call.res, 400, try std.fmt.allocPrint(arena, "peer refused pairing ({d})", .{status})),
        .failed => |message| try headers.sendError(call.res, 400, message),
    }
}

pub const PairResult = union(enum) {
    paired: Peer,
    refused: u16,
    failed: []const u8,
};

pub fn pairWith(
    arena: std.mem.Allocator,
    app: *App,
    own: identity.Identity,
    own_url: []const u8,
    target: []const u8,
    token: []const u8,
    expected_peer: ?[]const u8,
) !PairResult {
    const now = ids.nowMs(app.io);
    const request = Proof{ .direction = .request, .token = token, .signer = own.instance_id, .other = "", .url = own_url };
    const wire = try std.json.Stringify.valueAlloc(arena, .{
        .token = token,
        .instanceId = own.instance_id,
        .name = own.name,
        .url = own_url,
        .publicKey = own.public_key,
        .proof = try request.sign(arena, own),
    }, .{});
    const reply = transport.post(arena, app.io, target, wire) catch |err| switch (err) {
        error.InvalidReply => return .{ .failed = "peer answered with an invalid body" },
        error.Timeout, error.RedirectRefused, error.PairTransportFailed => return .{ .failed = "peer unreachable" },
        else => return err,
    };
    if (reply.status < 200 or reply.status >= 300) return .{ .refused = reply.status };
    const answer = std.json.parseFromSliceLeaky(PairBody, arena, reply.body, json.parse_options) catch
        return .{ .failed = "peer answered with an invalid body" };
    const peer = answer.peer() catch return .{ .failed = "peer answered with an invalid body" };
    if (peer.url.len == 0) return .{ .failed = "peer answered with an invalid body" };
    if (std.mem.eql(u8, peer.instanceId, own.instance_id)) return .{ .failed = "cannot pair with itself" };
    if (!std.mem.eql(u8, peer.url, target)) return .{ .failed = "peer answered for a different address than the one dialed" };
    if (expected_peer) |id| {
        if (!std.mem.eql(u8, peer.instanceId, id)) return .{ .failed = "peer identity differs from the health response" };
    }
    const proof = Proof{ .direction = .answer, .token = token, .signer = peer.instanceId, .other = own.instance_id, .url = target };
    if (!try proof.valid(arena, peer)) return .{ .failed = "peer could not prove it holds its key" };
    if (!try codes.runTx(app, PeerWrite{ .peer = peer, .now = now }, savePeer))
        return .{ .failed = "peer id is already paired with a different key" };
    return .{ .paired = peer };
}
