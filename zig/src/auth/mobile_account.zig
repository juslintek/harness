//! Mobile step-up and registered-device endpoints from mobile-account-routes.ts.
const std = @import("std");
const App = @import("../app.zig").App;
const State = @import("../app.zig").State;
const Call = @import("../http/routes.zig").Call;
const Actor = @import("../http/policy.zig").Actor;
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const sessions = @import("sessions.zig");
const mobile_enroll = @import("mobile_enroll.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;
const step_up_ttl_ms: i64 = 2 * 60 * 1000;

fn actorOf(call: *Call) !Actor {
    return call.actor orelse error.Unauthorized;
}

fn dbOf(state: *State) !sqlite.Db {
    return .{ .handle = state.db orelse return error.NoDatabase };
}

const Device = struct { id: []const u8, public_key_spki: []const u8 };
const DeviceArgs = struct { alloc: Allocator, session_id: []const u8, user_id: []const u8 };

fn ownDevice(db: sqlite.Db, args: DeviceArgs) !?Device {
    const stmt = try db.prepare("SELECT id, public_key_spki FROM mobile_devices WHERE session_id = ? AND user_id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, args.session_id);
    try stmt.bindText(2, args.user_id);
    if (!try stmt.step()) return null;
    return .{
        .id = try stmt.textAlloc(args.alloc, 0) orelse return error.CorruptRow,
        .public_key_spki = try stmt.textAlloc(args.alloc, 1) orelse return error.CorruptRow,
    };
}

fn ownDeviceLocked(args: *const DeviceArgs, state: *State) !?Device {
    return ownDevice(try dbOf(state), args.*);
}

fn randomNonce(io: std.Io, arena: Allocator) ![]const u8 {
    var raw: [32]u8 = undefined;
    io.randomSecure(&raw) catch return error.EntropyUnavailable;
    const text = try arena.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(raw.len));
    _ = std.base64.url_safe_no_pad.Encoder.encode(text, &raw);
    return text;
}

const InsertChallengeArgs = struct { id: [ids.uuid_len]u8, nonce: []const u8, user_id: []const u8, device_id: []const u8, now: i64 };

fn insertChallengeLocked(args: *const InsertChallengeArgs, state: *State) !void {
    const db = try dbOf(state);
    const stmt = try db.prepare("INSERT INTO mobile_challenges (id, purpose, nonce, user_id, device_id, expires_at) VALUES (?, 'step_up', ?, ?, ?, ?)");
    defer stmt.finalize();
    try stmt.bindText(1, &args.id);
    try stmt.bindText(2, args.nonce);
    try stmt.bindText(3, args.user_id);
    try stmt.bindText(4, args.device_id);
    try stmt.bindInt(5, args.now + step_up_ttl_ms);
    _ = try stmt.step();
}

pub fn stepUpOptions(call: *Call) anyerror!void {
    const actor = try actorOf(call);
    const app = call.services.app;
    const device = try app.withLock(&DeviceArgs{ .alloc = call.res.arena, .session_id = actor.session_id, .user_id = actor.user_id }, ownDeviceLocked) orelse return headers.sendError(call.res, 400, "not_mobile_session");
    const nonce = try randomNonce(app.io, call.res.arena);
    const challenge_id = ids.uuidV7(app.io);
    const at = ids.nowMs(app.io);
    try app.withLock(&InsertChallengeArgs{ .id = challenge_id, .nonce = nonce, .user_id = actor.user_id, .device_id = device.id, .now = at }, insertChallengeLocked);
    try headers.sendJson(call.res, .{ .challengeId = challenge_id[0..], .nonce = nonce, .expiresAt = at + step_up_ttl_ms });
}

const VerifyBody = struct { challenge_id: []const u8, signature: []const u8 };

fn verifyBody(arena: Allocator, call: *Call) !VerifyBody {
    const bytes = call.req.body() orelse return error.InvalidBody;
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .duplicate_field_behavior = .use_last });
    const map = switch (value) {
        .object => |obj| obj,
        else => return error.InvalidBody,
    };
    const challenge = map.get("challengeId") orelse return error.InvalidBody;
    const signature = map.get("signature") orelse return error.InvalidBody;
    const challenge_id = switch (challenge) {
        .string => |s| s,
        else => return error.InvalidBody,
    };
    const signature_text = switch (signature) {
        .string => |s| s,
        else => return error.InvalidBody,
    };
    if (challenge_id.len == 0 or challenge_id.len > 64 or signature_text.len == 0 or signature_text.len > 16384) return error.InvalidBody;
    return .{ .challenge_id = challenge_id, .signature = signature_text };
}

const Challenge = struct { id: []const u8, nonce: []const u8, device_id: []const u8, key: []const u8 };
const ChallengeArgs = struct { alloc: Allocator, challenge_id: []const u8, session_id: []const u8, user_id: []const u8, now: i64 };

fn findChallenge(db: sqlite.Db, args: ChallengeArgs) !?Challenge {
    const stmt = try db.prepare("SELECT c.id, c.nonce, d.id, d.public_key_spki FROM mobile_challenges c JOIN mobile_devices d ON d.id = c.device_id WHERE c.id = ? AND c.purpose = 'step_up' AND c.user_id = ? AND d.user_id = ? AND d.session_id = ? AND c.used_at IS NULL AND c.expires_at > ?");
    defer stmt.finalize();
    try stmt.bindText(1, args.challenge_id);
    try stmt.bindText(2, args.user_id);
    try stmt.bindText(3, args.user_id);
    try stmt.bindText(4, args.session_id);
    try stmt.bindInt(5, args.now);
    if (!try stmt.step()) return null;
    return .{
        .id = try stmt.textAlloc(args.alloc, 0) orelse return error.CorruptRow,
        .nonce = try stmt.textAlloc(args.alloc, 1) orelse return error.CorruptRow,
        .device_id = try stmt.textAlloc(args.alloc, 2) orelse return error.CorruptRow,
        .key = try stmt.textAlloc(args.alloc, 3) orelse return error.CorruptRow,
    };
}

fn findChallengeLocked(args: *const ChallengeArgs, state: *State) !?Challenge {
    return findChallenge(try dbOf(state), args.*);
}

const ConsumeArgs = struct { challenge_id: []const u8, session_id: []const u8, device_id: []const u8, user_id: []const u8, now: i64 };

fn consumeStepUp(args: ConsumeArgs, db: sqlite.Db) !bool {
    {
        const consume = try db.prepare("UPDATE mobile_challenges SET used_at = ? WHERE id = ? AND purpose = 'step_up' AND user_id = ? AND device_id = ? AND used_at IS NULL AND expires_at > ? RETURNING id");
        defer consume.finalize();
        try consume.bindInt(1, args.now);
        try consume.bindText(2, args.challenge_id);
        try consume.bindText(3, args.user_id);
        try consume.bindText(4, args.device_id);
        try consume.bindInt(5, args.now);
        if (!try consume.step()) return false;
    }
    {
        const session = try db.prepare("UPDATE sessions SET step_up_at = ? WHERE id = ? AND user_id = ? AND method = 'mobile' AND revoked_at IS NULL RETURNING id");
        defer session.finalize();
        try session.bindInt(1, args.now);
        try session.bindText(2, args.session_id);
        try session.bindText(3, args.user_id);
        if (!try session.step()) return error.SessionGone;
    }
    {
        const device = try db.prepare("UPDATE mobile_devices SET last_used_at = ? WHERE id = ? AND session_id = ? AND user_id = ?");
        defer device.finalize();
        try device.bindInt(1, args.now);
        try device.bindText(2, args.device_id);
        try device.bindText(3, args.session_id);
        try device.bindText(4, args.user_id);
        _ = try device.step();
    }
    return true;
}

fn consumeLocked(args: *const ConsumeArgs, state: *State) !bool {
    const db = try dbOf(state);
    return db.transaction(args.*, consumeStepUp);
}

pub fn stepUpVerify(call: *Call) anyerror!void {
    const parsed = verifyBody(call.res.arena, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    const actor = try actorOf(call);
    const app = call.services.app;
    const at = ids.nowMs(app.io);
    const found = try app.withLock(&ChallengeArgs{ .alloc = call.res.arena, .challenge_id = parsed.challenge_id, .session_id = actor.session_id, .user_id = actor.user_id, .now = at }, findChallengeLocked) orelse return headers.sendError(call.res, 400, "invalid_challenge");
    if (std.mem.indexOfScalar(u8, call.origin, '|') != null or std.mem.indexOfScalar(u8, actor.session_id, '|') != null or std.mem.indexOfScalar(u8, found.id, '|') != null or std.mem.indexOfScalar(u8, found.nonce, '|') != null) return headers.sendError(call.res, 400, "invalid_signature");
    const payload = try std.fmt.allocPrint(call.res.arena, "harness-mobile-stepup-v1|{s}|{s}|{s}|{s}", .{ call.origin, actor.session_id, found.id, found.nonce });
    if (!try mobile_enroll.verifySignature(call.res.arena, found.key, parsed.signature, payload)) return headers.sendError(call.res, 400, "invalid_signature");
    const consumed = try app.withLock(&ConsumeArgs{ .challenge_id = found.id, .session_id = actor.session_id, .device_id = found.device_id, .user_id = actor.user_id, .now = at }, consumeLocked);
    if (!consumed) return headers.sendError(call.res, 400, "invalid_challenge");
    try headers.sendJson(call.res, .{ .ok = true, .stepUpAt = at });
}

const ListedDevice = struct { id: []const u8, name: []const u8, platform: []const u8, createdAt: i64, lastUsedAt: i64, current: bool };
const ListArgs = struct { alloc: Allocator, user_id: []const u8, current_id: []const u8, now: i64 };

fn listDevices(db: sqlite.Db, args: ListArgs) ![]ListedDevice {
    const stmt = try db.prepare("SELECT md.id, md.name, md.platform, md.created_at, md.last_used_at, md.session_id FROM mobile_devices md JOIN sessions s ON s.id = md.session_id WHERE md.user_id = ? AND s.revoked_at IS NULL AND s.expires_at > ? ORDER BY md.created_at DESC");
    defer stmt.finalize();
    try stmt.bindText(1, args.user_id);
    try stmt.bindInt(2, args.now);
    var list: std.ArrayList(ListedDevice) = .empty;
    while (try stmt.step()) {
        const session_id = try stmt.textAlloc(args.alloc, 5) orelse return error.CorruptRow;
        try list.append(args.alloc, .{
            .id = try stmt.textAlloc(args.alloc, 0) orelse return error.CorruptRow,
            .name = try stmt.textAlloc(args.alloc, 1) orelse return error.CorruptRow,
            .platform = try stmt.textAlloc(args.alloc, 2) orelse return error.CorruptRow,
            .createdAt = stmt.int(3),
            .lastUsedAt = stmt.int(4),
            .current = std.mem.eql(u8, session_id, args.current_id),
        });
    }
    return list.items;
}

fn listLocked(args: *const ListArgs, state: *State) ![]ListedDevice {
    return listDevices(try dbOf(state), args.*);
}

pub fn deviceList(call: *Call) anyerror!void {
    const actor = try actorOf(call);
    const list = try call.services.app.withLock(&ListArgs{ .alloc = call.res.arena, .user_id = actor.user_id, .current_id = actor.session_id, .now = ids.nowMs(call.services.app.io) }, listLocked);
    try headers.sendJson(call.res, list);
}

const Target = struct { id: []const u8, session_id: []const u8 };
const TargetArgs = struct { alloc: Allocator, id: []const u8, user_id: []const u8 };

fn targetDevice(db: sqlite.Db, args: TargetArgs) !?Target {
    const stmt = try db.prepare("SELECT id, session_id FROM mobile_devices WHERE id = ? AND user_id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, args.id);
    try stmt.bindText(2, args.user_id);
    if (!try stmt.step()) return null;
    return .{ .id = try stmt.textAlloc(args.alloc, 0) orelse return error.CorruptRow, .session_id = try stmt.textAlloc(args.alloc, 1) orelse return error.CorruptRow };
}

fn targetLocked(args: *const TargetArgs, state: *State) !?Target {
    return targetDevice(try dbOf(state), args.*);
}

const DeleteArgs = struct { id: []const u8, session_id: []const u8, user_id: []const u8, now: i64 };

fn revokeAndDelete(args: DeleteArgs, db: sqlite.Db) !bool {
    {
        const revoke = try db.prepare("UPDATE sessions SET revoked_at = ? WHERE id = ? AND user_id = ? AND revoked_at IS NULL");
        defer revoke.finalize();
        try revoke.bindInt(1, args.now);
        try revoke.bindText(2, args.session_id);
        try revoke.bindText(3, args.user_id);
        _ = try revoke.step();
    }
    const delete = try db.prepare("DELETE FROM mobile_devices WHERE id = ? AND user_id = ? RETURNING id");
    defer delete.finalize();
    try delete.bindText(1, args.id);
    try delete.bindText(2, args.user_id);
    return try delete.step();
}

fn deleteLocked(args: *const DeleteArgs, state: *State) !bool {
    const db = try dbOf(state);
    return db.transaction(args.*, revokeAndDelete);
}

pub fn deviceDelete(call: *Call) anyerror!void {
    const actor = try actorOf(call);
    const raw = call.req.param("id") orelse return headers.sendError(call.res, 404, "unknown device");
    const id = try @import("middleware.zig").percentDecode(call.res.arena, raw);
    const app = call.services.app;
    const target = try app.withLock(&TargetArgs{ .alloc = call.res.arena, .id = id, .user_id = actor.user_id }, targetLocked) orelse return headers.sendError(call.res, 404, "unknown device");
    if (!std.mem.eql(u8, target.session_id, actor.session_id) and !sessions.hasFreshStepUp(actor.step_up_at, ids.nowMs(app.io))) return headers.sendError(call.res, 403, "step_up_required");
    const deleted = blk: {
        app.session_revocation.lockUncancelable(app.io);
        defer app.session_revocation.unlock(app.io);
        break :blk try app.withLock(&DeleteArgs{ .id = target.id, .session_id = target.session_id, .user_id = actor.user_id, .now = ids.nowMs(app.io) }, deleteLocked);
    };
    if (!deleted) return headers.sendError(call.res, 404, "unknown device");
    if (call.services.hub) |hub| _ = hub.registry.closeSession(target.session_id);
    try headers.sendJson(call.res, .{ .ok = true });
}
