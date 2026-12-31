const std = @import("std");
const State = @import("../app.zig").State;
const Call = @import("../http/routes.zig").Call;
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const sqlite = @import("../db/sqlite.zig");
const codes = @import("codes.zig");
const middleware = @import("middleware.zig");
const mobile = @import("mobile_enroll.zig");
const sessions = @import("sessions.zig");

const Allocator = std.mem.Allocator;
const ttl_ms = 5 * 60 * 1000;

fn dbOf(state: *State) !sqlite.Db {
    return .{ .handle = state.db orelse return error.NoDatabase };
}

fn isUriComponentByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-_.!~*'()", byte) != null;
}

const NewCode = struct {
    io: std.Io,
    hash: [64]u8,
    user_id: []const u8,
};

fn insertCode(args: *const NewCode, state: *State) !i64 {
    const now = ids.nowMs(args.io);
    const expires_at = now + ttl_ms;
    try codes.execute(try dbOf(state), "INSERT INTO mobile_pair_codes (code_hash, user_id, created_at, expires_at) VALUES (?, ?, ?, ?)", &.{
        .{ .text = &args.hash }, .{ .text = args.user_id }, .{ .int = now }, .{ .int = expires_at },
    });
    return expires_at;
}

pub fn start(call: *Call) anyerror!void {
    const app = call.services.app;
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(app.io))) return;

    const pair = try create(call, actor.user_id, call.origin);
    call.res.status = 201;
    try headers.sendJson(call.res, pair);
}

const Pair = struct { code: []const u8, expiresAt: i64, uri: []const u8 };

pub fn create(call: *Call, user_id: []const u8, origin: []const u8) !Pair {
    const app = call.services.app;
    const code = try mobile.randomBase64(app.io, "");
    var uri: std.Io.Writer.Allocating = .init(call.res.arena);
    try uri.writer.writeAll("harness://pair?origin=");
    try std.Uri.Component.percentEncode(&uri.writer, origin, isUriComponentByte);
    try uri.writer.print("&code={s}", .{&code});

    const pairing_code = try call.res.arena.dupe(u8, &code);
    const expires_at = try app.withLock(&NewCode{
        .io = app.io,
        .hash = sessions.tokenHash(&code),
        .user_id = user_id,
    }, insertCode);
    return .{ .code = pairing_code, .expiresAt = expires_at, .uri = uri.written() };
}

fn codeHash(map: std.json.ObjectMap) ![64]u8 {
    const value = map.get("code") orelse return error.InvalidBody;
    const text = switch (value) {
        .string => |raw| parity.jsTrim(raw),
        else => return error.InvalidBody,
    };
    const len = parity.codePoints(text) catch return error.InvalidBody;
    if (len == 0 or len > 64) return error.InvalidBody;
    return sessions.tokenHash(text);
}

const NewChallenge = struct {
    io: std.Io,
    id: [ids.uuid_len]u8,
    nonce: [43]u8,
    hash: [64]u8,
};

fn insertChallenge(args: *const NewChallenge, state: *State) !bool {
    const now = ids.nowMs(args.io);
    return 1 == try codes.touched(try dbOf(state),
        \\INSERT INTO mobile_challenges (id, purpose, nonce, user_id, code_hash, expires_at)
        \\SELECT ?, 'pair', ?, user_id, code_hash, ? FROM mobile_pair_codes
        \\WHERE code_hash = ? AND used_at IS NULL AND expires_at > ? RETURNING 1
    , &.{
        .{ .text = &args.id },   .{ .text = &args.nonce }, .{ .int = now + ttl_ms },
        .{ .text = &args.hash }, .{ .int = now },
    });
}

fn optionsHash(call: *Call) ![64]u8 {
    const map = try mobile.parseObject(call.res.arena, call.req);
    _ = try mobile.label(map, "deviceName");
    _ = try mobile.platform(map);
    return codeHash(map);
}

pub fn options(call: *Call) anyerror!void {
    const hash = optionsHash(call) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    const app = call.services.app;
    const args = NewChallenge{
        .io = app.io,
        .id = ids.uuidV7(app.io),
        .nonce = try mobile.randomBase64(app.io, ""),
        .hash = hash,
    };
    if (!try app.withLock(&args, insertChallenge)) return headers.sendError(call.res, 400, "invalid_code");
    try headers.sendJson(call.res, .{ .challengeId = args.id[0..], .nonce = args.nonce[0..], .rpOrigin = call.origin });
}

pub fn cloudflareChallenge(call: *Call, user_id: []const u8) !void {
    const app = call.services.app;
    const id = ids.uuidV7(app.io);
    const nonce = try mobile.randomBase64(app.io, "");
    const params = [_]codes.Param{ .{ .text = &id }, .{ .text = &nonce }, .{ .text = user_id }, .{ .int = ids.nowMs(app.io) + ttl_ms } };
    try codes.run(app, &params, struct {
        fn insert(db: sqlite.Db, args: *const [4]codes.Param) !void {
            try codes.execute(db, "INSERT INTO mobile_challenges (id, purpose, nonce, user_id, expires_at) VALUES (?, 'pair', ?, ?, ?)", args);
        }
    }.insert);
    try headers.sendJson(call.res, .{ .challengeId = id[0..], .nonce = nonce[0..], .rpOrigin = call.origin });
}

const VerifyBody = struct {
    hash: ?[64]u8,
    challenge_id: []const u8,
    device_name: []const u8,
    platform: mobile.Platform,
    key_spki: []const u8,
    signature: []const u8,
};

fn verifyBody(call: *Call, mode: Mode) !VerifyBody {
    const map = try mobile.parseObject(call.res.arena, call.req);
    return .{
        .hash = if (mode == .code) try codeHash(map) else null,
        .challenge_id = try mobile.requiredString(map, "challengeId", 1, 64),
        .device_name = try mobile.label(map, "deviceName"),
        .platform = try mobile.platform(map),
        .key_spki = try mobile.requiredString(map, "publicKeySpki", 1, 16384),
        .signature = try mobile.requiredString(map, "signature", 1, 16384),
    };
}

const Challenge = struct { user_id: []const u8, nonce: []const u8 };
const Validate = struct { arena: Allocator, io: std.Io, body: *const VerifyBody };

fn validate(args: *const Validate, state: *State) !Challenge {
    const now = ids.nowMs(args.io);
    const db = try dbOf(state);
    const stmt = if (args.body.hash) |*hash| try codes.prepared(db,
        \\SELECT code.user_id, challenge.nonce
        \\FROM mobile_pair_codes AS code
        \\LEFT JOIN mobile_challenges AS challenge ON challenge.id = ? AND challenge.purpose = 'pair'
        \\ AND challenge.code_hash = code.code_hash AND challenge.user_id = code.user_id
        \\ AND challenge.used_at IS NULL AND challenge.expires_at > ?
        \\WHERE code.code_hash = ? AND code.used_at IS NULL AND code.expires_at > ?
    , &.{
        .{ .text = args.body.challenge_id }, .{ .int = now }, .{ .text = hash }, .{ .int = now },
    }) else try codes.prepared(db, "SELECT user_id, nonce FROM mobile_challenges WHERE id = ? AND purpose = 'pair' AND code_hash IS NULL AND user_id IS NOT NULL AND used_at IS NULL AND expires_at > ?", &.{ .{ .text = args.body.challenge_id }, .{ .int = now } });
    defer stmt.finalize();
    if (!try stmt.step()) return if (args.body.hash == null) error.InvalidChallenge else error.InvalidCode;
    if (stmt.isNull(1)) return error.InvalidChallenge;
    return .{
        .user_id = try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow,
        .nonce = try stmt.textAlloc(args.arena, 1) orelse return error.CorruptRow,
    };
}

const Finish = struct {
    arena: Allocator,
    io: std.Io,
    hash: ?[64]u8,
    challenge_id: []const u8,
    challenge: Challenge,
    registration: mobile.DeviceRegistration,
};

fn complete(args: Finish, db: sqlite.Db) !codes.User {
    const now = ids.nowMs(args.io);
    if (args.hash) |*hash| {
        if (1 != try codes.touched(db,
            \\UPDATE mobile_pair_codes SET used_at = ?
            \\WHERE code_hash = ? AND user_id = ? AND used_at IS NULL AND expires_at > ? RETURNING 1
        , &.{
            .{ .int = now }, .{ .text = hash }, .{ .text = args.challenge.user_id }, .{ .int = now },
        })) return error.InvalidCode;
    }
    if (1 != try codes.touched(db,
        \\UPDATE mobile_challenges SET used_at = ?
        \\WHERE id = ? AND purpose = 'pair' AND code_hash IS ? AND user_id = ?
        \\ AND nonce = ? AND used_at IS NULL AND expires_at > ? RETURNING 1
    , &.{
        .{ .int = now },                     .{ .text = args.challenge_id },    codes.Param.opt(if (args.hash) |*hash| hash else null),
        .{ .text = args.challenge.user_id }, .{ .text = args.challenge.nonce }, .{ .int = now },
    })) return error.InvalidChallenge;

    const user = try codes.userById(db, args.arena, args.challenge.user_id) orelse return error.UnknownUser;
    try mobile.registerDevice(db, user.id, args.registration, now);
    if (codes.personal_org_hook) |hook| try hook(db, args.io, args.arena, user);
    return user;
}

fn finishLocked(args: *const Finish, state: *State) !codes.User {
    return (try dbOf(state)).transaction(args.*, complete);
}

pub fn verify(call: *Call) anyerror!void {
    return verifyPair(call, .code);
}

pub fn verifyCloudflare(call: *Call) anyerror!void {
    return verifyPair(call, .cloudflare);
}

const Mode = enum { code, cloudflare };

fn verifyPair(call: *Call, mode: Mode) !void {
    const input = verifyBody(call, mode) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    const app = call.services.app;
    const arena = call.res.arena;
    const challenge = app.withLock(&Validate{ .arena = arena, .io = app.io, .body = &input }, validate) catch |err| switch (err) {
        error.InvalidCode => return headers.sendError(call.res, 400, "invalid_code"),
        error.InvalidChallenge => return headers.sendError(call.res, 400, "invalid_challenge"),
        else => return err,
    };

    for ([_][]const u8{ call.origin, input.challenge_id, challenge.nonce }) |part| {
        if (std.mem.findScalar(u8, part, '|') != null) return headers.sendError(call.res, 400, "invalid_signature");
    }
    const payload = try std.fmt.allocPrint(arena, "harness-mobile-pair-v1|{s}|{s}|{s}", .{ call.origin, input.challenge_id, challenge.nonce });
    if (!try mobile.verifySignature(arena, input.key_spki, input.signature, payload)) return headers.sendError(call.res, 400, "invalid_signature");

    const token = try mobile.randomBase64(app.io, "hmob_");
    const agent = if (call.req.header("user-agent")) |value| try @import("routes.zig").truncateUtf16(arena, value, 200) else null;
    const args = Finish{
        .arena = arena,
        .io = app.io,
        .hash = input.hash,
        .challenge_id = input.challenge_id,
        .challenge = challenge,
        .registration = .{
            .device_id = ids.uuidV7(app.io),
            .session_id = ids.uuidV7(app.io),
            .token_hash = sessions.tokenHash(&token),
            .device_name = input.device_name,
            .key_spki = input.key_spki,
            .platform = input.platform,
            .user_agent = agent,
        },
    };
    const user = app.withLock(&args, finishLocked) catch |err| switch (err) {
        error.InvalidCode => return headers.sendError(call.res, 400, "invalid_code"),
        error.InvalidChallenge => return headers.sendError(call.res, 400, "invalid_challenge"),
        error.UnknownUser => return headers.sendError(call.res, 401, "unauthorized"),
        else => {
            std.log.warn("mobile pairing transaction failed: {t}", .{err});
            return headers.sendError(call.res, 400, "invalid_code");
        },
    };
    try headers.sendJson(call.res, .{ .token = token[0..], .deviceId = args.registration.device_id[0..], .user = user });
}
