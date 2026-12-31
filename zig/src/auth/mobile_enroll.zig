//! Mobile enrollment endpoints from code/src/server/features/auth/mobile-routes.ts.
const std = @import("std");
const httpz = @import("httpz");
const Call = @import("../http/routes.zig").Call;
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const body = @import("body.zig");
const codes = @import("codes.zig");
const sessions = @import("sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const auth_fixture = @import("fixture.zig");
const org_repo = @import("../orgs/repo.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const mobile_ttl_ms: i64 = 30 * 24 * 60 * 60 * 1000;

pub const Platform = enum { ios, android };

const EnrollOptions = struct {
    email: []const u8,
    name: []const u8,
    device_name: []const u8,
    platform: Platform,
};

const EnrollVerify = struct {
    challenge_id: []const u8,
    user_id: []const u8,
    device_name: []const u8,
    platform: Platform,
    public_key_spki: []const u8,
    signature: []const u8,
};

pub fn parseObject(arena: Allocator, req: *httpz.Request) !std.json.ObjectMap {
    const bytes = req.body() orelse return error.InvalidBody;
    const value = std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBody,
    };
    return switch (value) {
        .object => |map| map,
        else => error.InvalidBody,
    };
}

fn fieldString(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = map.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

pub fn requiredString(map: std.json.ObjectMap, name: []const u8, min: usize, max: usize) ![]const u8 {
    const text = fieldString(map, name) orelse return error.InvalidBody;
    const count = parity.codePoints(text) catch return error.InvalidBody;
    if (count < min or count > max) return error.InvalidBody;
    return text;
}

pub fn label(map: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = fieldString(map, name) orelse return error.InvalidBody;
    const text = parity.jsTrim(value);
    const count = parity.codePoints(text) catch return error.InvalidBody;
    if (count == 0 or count > 80) return error.InvalidBody;
    return text;
}

fn optionalLabel(map: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = map.get(name) orelse return "";
    const text = switch (value) {
        .string => |s| parity.jsTrim(s),
        else => return error.InvalidBody,
    };
    const count = parity.codePoints(text) catch return error.InvalidBody;
    if (count == 0 or count > 80) return error.InvalidBody;
    return text;
}

fn optionalEmail(arena: Allocator, map: std.json.ObjectMap) ![]const u8 {
    const value = map.get("email") orelse return "";
    const raw = switch (value) {
        .string => |s| s,
        else => return error.InvalidBody,
    };
    const lowered = parity.jsLowerEmail(arena, parity.jsTrim(raw)) catch |err| switch (err) {
        error.InvalidUtf8 => return error.InvalidBody,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (lowered.len > 254 or !body.emailPattern(lowered)) return error.InvalidBody;
    return lowered;
}

pub fn platform(map: std.json.ObjectMap) !Platform {
    const text = fieldString(map, "platform") orelse return error.InvalidBody;
    return std.meta.stringToEnum(Platform, text) orelse error.InvalidBody;
}

fn optionsBody(arena: Allocator, req: *httpz.Request) !EnrollOptions {
    const map = try parseObject(arena, req);
    return .{
        .email = try optionalEmail(arena, map),
        .name = try optionalLabel(map, "name"),
        .device_name = try label(map, "deviceName"),
        .platform = try platform(map),
    };
}

fn verifyBody(arena: Allocator, req: *httpz.Request) !EnrollVerify {
    const map = try parseObject(arena, req);
    const public_key = try requiredString(map, "publicKeySpki", 1, 16384);
    const signature = try requiredString(map, "signature", 1, 16384);
    return .{
        .challenge_id = try requiredString(map, "challengeId", 1, 64),
        .user_id = try requiredString(map, "userId", 1, 64),
        .device_name = try label(map, "deviceName"),
        .platform = try platform(map),
        .public_key_spki = public_key,
        .signature = signature,
    };
}

fn decodeBase64Url(arena: Allocator, encoded: []const u8, max_bytes: usize) ![]u8 {
    if (encoded.len == 0 or encoded.len > 16384) return error.InvalidBody;
    for (encoded) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.InvalidBody;
    const size = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(encoded) catch return error.InvalidBody;
    if (size > max_bytes) return error.InvalidBody;
    const decoded = try arena.alloc(u8, size);
    std.base64.url_safe_no_pad.Decoder.decode(decoded, encoded) catch return error.InvalidBody;
    return decoded;
}

const spki_prefix = [_]u8{
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
};

fn validP256Spki(arena: Allocator, encoded: []const u8) !std.crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey {
    const der = try decodeBase64Url(arena, encoded, 160);
    if (der.len != spki_prefix.len + 65 or !std.mem.eql(u8, der[0..spki_prefix.len], &spki_prefix)) return error.InvalidBody;
    return std.crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey.fromSec1(der[spki_prefix.len..]) catch error.InvalidBody;
}

pub fn verifySignature(arena: Allocator, key_text: []const u8, sig_text: []const u8, payload: []const u8) !bool {
    const key = validP256Spki(arena, key_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const raw = decodeBase64Url(arena, sig_text, 64) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (raw.len != 64) return false;
    const signature = std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature.fromBytes(raw[0..64].*);
    signature.verify(payload, key) catch return false;
    return true;
}

fn requestParam(call: *Call, name: []const u8) !?[]const u8 {
    const raw = call.req.param(name) orelse return null;
    return try @import("middleware.zig").percentDecode(call.res.arena, raw);
}

const Challenge = struct { id: []const u8, nonce: []const u8, user_id: []const u8 };
const FindChallengeArgs = struct { alloc: Allocator, id: []const u8, now: i64 };

fn findChallenge(db: sqlite.Db, args: FindChallengeArgs) !?Challenge {
    const stmt = try db.prepare("SELECT id, nonce, user_id FROM mobile_challenges WHERE id = ? AND purpose = 'enroll' AND used_at IS NULL AND expires_at > ?");
    defer stmt.finalize();
    try stmt.bindText(1, args.id);
    try stmt.bindInt(2, args.now);
    if (!try stmt.step()) return null;
    return .{
        .id = try stmt.textAlloc(args.alloc, 0) orelse return error.CorruptRow,
        .nonce = try stmt.textAlloc(args.alloc, 1) orelse return error.CorruptRow,
        .user_id = try stmt.textAlloc(args.alloc, 2) orelse return error.CorruptRow,
    };
}

fn findChallengeLocked(args: *const FindChallengeArgs, state: *@import("../app.zig").State) !?Challenge {
    return findChallenge(.{ .handle = state.db orelse return error.NoDatabase }, args.*);
}

pub fn randomBase64(io: std.Io, comptime prefix: []const u8) ![prefix.len + 43]u8 {
    var bytes: [32]u8 = undefined;
    io.randomSecure(&bytes) catch return error.EntropyUnavailable;
    var out: [prefix.len + 43]u8 = undefined;
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.url_safe_no_pad.Encoder.encode(out[prefix.len..], &bytes);
    return out;
}

fn nowOf(call: *Call) i64 {
    return ids.nowMs(call.services.app.io);
}

pub fn enrollOptions(call: *Call) anyerror!void {
    const parsed = optionsBody(call.res.arena, call.req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    const code = try requestParam(call, "code") orelse return headers.sendError(call.res, 400, "enrollment code is not valid");
    const app = call.services.app;
    const at = nowOf(call);
    const user_id = try codes.redeemEnrollment(app, call.res.arena, code, .{ .email = parsed.email, .name = parsed.name }, at) orelse return headers.sendError(call.res, 400, "enrollment code is not valid");
    var nonce_bytes: [32]u8 = undefined;
    app.io.randomSecure(&nonce_bytes) catch return error.EntropyUnavailable;
    const nonce_len = std.base64.url_safe_no_pad.Encoder.calcSize(32);
    const nonce = try call.res.arena.alloc(u8, nonce_len);
    _ = std.base64.url_safe_no_pad.Encoder.encode(nonce, &nonce_bytes);
    const challenge_id = ids.uuidV7(app.io);
    const InsertArgs = struct { id: [ids.uuid_len]u8, nonce: []const u8, user_id: []const u8, now: i64 };
    const insert = struct {
        fn run(args: *const InsertArgs, state: *@import("../app.zig").State) !void {
            const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
            const stmt = try db.prepare("INSERT INTO mobile_challenges (id, purpose, nonce, user_id, expires_at) VALUES (?, 'enroll', ?, ?, ?)");
            defer stmt.finalize();
            try stmt.bindText(1, &args.id);
            try stmt.bindText(2, args.nonce);
            try stmt.bindText(3, args.user_id);
            try stmt.bindInt(4, args.now + 5 * 60 * 1000);
            _ = try stmt.step();
        }
    }.run;
    try app.withLock(&InsertArgs{ .id = challenge_id, .nonce = nonce, .user_id = user_id, .now = at }, insert);
    try headers.sendJson(call.res, .{ .challengeId = challenge_id[0..], .nonce = nonce, .userId = user_id, .rpOrigin = call.origin });
}

pub const DeviceRegistration = struct {
    device_id: [ids.uuid_len]u8,
    session_id: [ids.uuid_len]u8,
    token_hash: [64]u8,
    device_name: []const u8,
    key_spki: []const u8,
    platform: Platform,
    user_agent: ?[]const u8,
};

const FinishArgs = struct {
    alloc: Allocator,
    io: std.Io,
    enrollment_hash: [64]u8,
    claim: i64,
    challenge_id: []const u8,
    user: codes.User,
    registration: DeviceRegistration,
    now: i64,
    recovery: *const codes.RecoveryCodes,
};

fn finishEnrollment(args: FinishArgs, db: sqlite.Db) !void {
    if (!try codes.completeClaimed(db, .{ .hash = args.enrollment_hash, .claim = args.claim }, args.now)) return error.ClaimLost;
    const consume = try db.prepare("UPDATE mobile_challenges SET used_at = ? WHERE id = ? AND purpose = 'enroll' AND used_at IS NULL AND expires_at > ? RETURNING 1");
    defer consume.finalize();
    try consume.bindInt(1, args.now);
    try consume.bindText(2, args.challenge_id);
    try consume.bindInt(3, args.now);
    if (!try consume.step()) return error.InvalidChallenge;

    try registerDevice(db, args.user.id, args.registration, args.now);
    if (codes.personal_org_hook) |hook| try hook(db, args.io, args.alloc, args.user);
    try codes.replaceRecovery(db, .{ .user_id = args.user.id, .codes = args.recovery });
}

pub fn registerDevice(db: sqlite.Db, user_id: []const u8, args: DeviceRegistration, now: i64) !void {
    const session = try db.prepare("INSERT INTO sessions (id, user_id, token_hash, method, user_agent, created_at, last_seen_at, expires_at, step_up_at) VALUES (?, ?, ?, 'mobile', ?, ?, ?, ?, ?)");
    defer session.finalize();
    try session.bindText(1, &args.session_id);
    try session.bindText(2, user_id);
    try session.bindText(3, &args.token_hash);
    if (args.user_agent) |agent| try session.bindText(4, agent) else try session.bindNull(4);
    try session.bindInt(5, now);
    try session.bindInt(6, now);
    try session.bindInt(7, now + mobile_ttl_ms);
    try session.bindInt(8, now);
    _ = try session.step();

    const device = try db.prepare("INSERT INTO mobile_devices (id, user_id, session_id, name, platform, public_key_spki, created_at, last_used_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)");
    defer device.finalize();
    try device.bindText(1, &args.device_id);
    try device.bindText(2, user_id);
    try device.bindText(3, &args.session_id);
    try device.bindText(4, args.device_name);
    try device.bindText(5, @tagName(args.platform));
    try device.bindText(6, args.key_spki);
    try device.bindInt(7, now);
    try device.bindInt(8, now);
    _ = try device.step();
}

fn finishLocked(args: *const FinishArgs, state: *@import("../app.zig").State) !void {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    return db.transaction(args.*, finishEnrollment);
}

pub fn enrollVerify(call: *Call) anyerror!void {
    const parsed = verifyBody(call.res.arena, call.req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    const app = call.services.app;
    const at = nowOf(call);
    const code = try requestParam(call, "code") orelse return headers.sendError(call.res, 400, "enrollment code is not valid");
    const expected_user = try codes.enrollmentUser(app, call.res.arena, code, at) orelse return headers.sendError(call.res, 400, "enrollment code is not valid");
    if (!std.mem.eql(u8, expected_user, parsed.user_id)) return headers.sendError(call.res, 400, "enrollment code is not valid");
    const challenge_args = FindChallengeArgs{ .alloc = call.res.arena, .id = parsed.challenge_id, .now = at };
    const challenge = try app.withLock(&challenge_args, findChallengeLocked) orelse return headers.sendError(call.res, 400, "invalid_challenge");
    if (!std.mem.eql(u8, challenge.user_id, parsed.user_id)) return headers.sendError(call.res, 400, "invalid_challenge");
    if (std.mem.indexOfScalar(u8, call.origin, '|') != null or std.mem.indexOfScalar(u8, challenge.id, '|') != null or std.mem.indexOfScalar(u8, challenge.nonce, '|') != null) return headers.sendError(call.res, 400, "invalid_signature");
    const payload = try std.fmt.allocPrint(call.res.arena, "harness-mobile-enroll-v1|{s}|{s}|{s}", .{ call.origin, challenge.id, challenge.nonce });
    if (!try verifySignature(call.res.arena, parsed.public_key_spki, parsed.signature, payload)) return headers.sendError(call.res, 400, "invalid_signature");

    const hash = try codes.enrollmentHash(call.res.arena, code) orelse return headers.sendError(call.res, 400, "enrollment code is not valid");
    const claim = try codes.claimEnrollmentToken(app, call.res.arena, code, at) orelse return headers.sendError(call.res, 409, "enrollment already in progress");
    errdefer codes.releaseByHash(app, hash, claim) catch |err| std.log.warn("mobile enrollment claim not released: {t}", .{err});
    const user = try codes.getUser(app, call.res.arena, parsed.user_id) orelse return headers.sendError(call.res, 401, "unauthorized");
    var recovery = try codes.drawRecoveryCodes(app.io);
    var token = try randomBase64(app.io, "hmob_");
    const token_hash = sessions.tokenHash(&token);
    const device_id = ids.uuidV7(app.io);
    const session_id = ids.uuidV7(app.io);
    const user_agent = call.req.header("user-agent");
    const agent = if (user_agent) |value| try @import("routes.zig").truncateUtf16(call.res.arena, value, 200) else null;
    const args = FinishArgs{
        .alloc = call.res.arena,
        .io = app.io,
        .enrollment_hash = hash,
        .claim = claim,
        .challenge_id = challenge.id,
        .user = user,
        .registration = .{
            .device_id = device_id,
            .session_id = session_id,
            .token_hash = token_hash,
            .device_name = parsed.device_name,
            .key_spki = parsed.public_key_spki,
            .platform = parsed.platform,
            .user_agent = agent,
        },
        .now = at,
        .recovery = &recovery,
    };
    app.withLock(&args, finishLocked) catch |err| switch (err) {
        error.ClaimLost => return headers.sendError(call.res, 409, "enrollment already in progress"),
        error.InvalidChallenge => return headers.sendError(call.res, 400, "invalid_challenge"),
        else => return err,
    };
    try headers.sendJson(call.res, .{
        .token = token[0..],
        .deviceId = device_id[0..],
        .user = user,
        .recoveryCodes = codes.recoverySlices(&recovery),
    });
}

test "mobile enrollment signature uses P-256 SPKI and P1363 bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Scheme = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    var secret_bytes: [32]u8 = @splat(0);
    secret_bytes[31] = 1;
    const secret = Scheme.SecretKey.fromBytes(secret_bytes) catch unreachable;
    const pair = try Scheme.KeyPair.fromSecretKey(secret);
    const point = pair.public_key.toUncompressedSec1();
    var spki: [spki_prefix.len + point.len]u8 = undefined;
    @memcpy(spki[0..spki_prefix.len], &spki_prefix);
    @memcpy(spki[spki_prefix.len..], &point);
    const encoded_key = try std.testing.allocator.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(spki.len));
    defer std.testing.allocator.free(encoded_key);
    _ = std.base64.url_safe_no_pad.Encoder.encode(encoded_key, &spki);
    const signature = try pair.sign("harness-mobile-enroll-v1|https://example.test|c|n", null);
    const raw_sig = signature.toBytes();
    const encoded_sig = try std.testing.allocator.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(raw_sig.len));
    defer std.testing.allocator.free(encoded_sig);
    _ = std.base64.url_safe_no_pad.Encoder.encode(encoded_sig, &raw_sig);
    try std.testing.expect(try verifySignature(arena, encoded_key, encoded_sig, "harness-mobile-enroll-v1|https://example.test|c|n"));
    try std.testing.expect(!try verifySignature(arena, encoded_key, encoded_sig, "harness-mobile-enroll-v1|https://other.test|c|n"));
}

fn fixedId(text: []const u8) [ids.uuid_len]u8 {
    std.debug.assert(text.len == ids.uuid_len);
    return text[0..ids.uuid_len].*;
}

fn seedFinishRows(fx: *auth_fixture.Fixture, user_id: []const u8, now: i64) !struct { hash: [64]u8, challenge_id: []const u8 } {
    const raw_code = "ABCD-EFGH-IJKL-MNOP";
    const hash = sessions.tokenHash(raw_code);
    const enroll = try fx.db.prepare("INSERT INTO enrollments (code_hash, user_id, redeemed_user_id, claimed_at, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)");
    defer enroll.finalize();
    try enroll.bindText(1, &hash);
    try enroll.bindText(2, user_id);
    try enroll.bindText(3, user_id);
    try enroll.bindInt(4, now);
    try enroll.bindInt(5, now);
    try enroll.bindInt(6, now + 60_000);
    _ = try enroll.step();
    const challenge_id = "challenge-mobile-enroll";
    const challenge = try fx.db.prepare("INSERT INTO mobile_challenges (id, purpose, nonce, user_id, expires_at) VALUES (?, 'enroll', 'nonce', ?, ?)");
    defer challenge.finalize();
    try challenge.bindText(1, challenge_id);
    try challenge.bindText(2, user_id);
    try challenge.bindInt(3, now + 60_000);
    _ = try challenge.step();
    return .{ .hash = hash, .challenge_id = challenge_id };
}

fn finishArgs(fx: *auth_fixture.Fixture, alloc: Allocator, user: codes.User, seeded: anytype, now: i64, recovery: *const codes.RecoveryCodes) FinishArgs {
    return .{
        .alloc = alloc,
        .io = fx.app.io,
        .enrollment_hash = seeded.hash,
        .claim = now,
        .challenge_id = seeded.challenge_id,
        .user = user,
        .registration = .{
            .device_id = fixedId("10000000-0000-7000-8000-000000000001"),
            .session_id = fixedId("10000000-0000-7000-8000-000000000002"),
            .token_hash = sessions.tokenHash("hmob_mobile-token"),
            .device_name = "Test phone",
            .key_spki = "spki",
            .platform = .ios,
            .user_agent = null,
        },
        .now = now,
        .recovery = recovery,
    };
}

test "mobile enrollment consumes challenge, creates device and recovery codes atomically" {
    const fx = try auth_fixture.Fixture.create(std.testing.allocator, std.testing.io);
    defer fx.destroy();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fx.addUser("user-a", true);
    const prior_hook = codes.personal_org_hook;
    codes.personal_org_hook = org_repo.personalOrgHook;
    defer codes.personal_org_hook = prior_hook;
    const now: i64 = 10_000;
    const user = (try codes.getUser(&fx.app, arena, "user-a")).?;
    const seeded = try seedFinishRows(fx, user.id, now);
    const recovery = try codes.drawRecoveryCodes(fx.app.io);
    const args = finishArgs(fx, arena, user, seeded, now, &recovery);
    try fx.db.transaction(args, finishEnrollment);

    const state = try fx.db.prepare("SELECT e.used_at, c.used_at, (SELECT count(*) FROM mobile_devices), (SELECT count(*) FROM recovery_codes), (SELECT count(*) FROM orgs o JOIN members m ON m.org_id = o.id WHERE m.user_id = ? AND o.name = 'Personal') FROM enrollments e JOIN mobile_challenges c ON c.id = ? WHERE e.code_hash = ?");
    defer state.finalize();
    try state.bindText(1, user.id);
    try state.bindText(2, seeded.challenge_id);
    try state.bindText(3, &seeded.hash);
    try std.testing.expect(try state.step());
    try std.testing.expectEqual(now, state.int(0));
    try std.testing.expectEqual(now, state.int(1));
    try std.testing.expectEqual(@as(i64, 1), state.int(2));
    try std.testing.expectEqual(@as(i64, codes.recovery_count), state.int(3));
    try std.testing.expectEqual(@as(i64, 1), state.int(4));
}

test "mobile enrollment rolls back code and challenge when session creation fails" {
    const fx = try auth_fixture.Fixture.create(std.testing.allocator, std.testing.io);
    defer fx.destroy();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fx.addUser("user-a", true);
    const now: i64 = 10_000;
    const user = (try codes.getUser(&fx.app, arena, "user-a")).?;
    const seeded = try seedFinishRows(fx, user.id, now);
    const recovery = try codes.drawRecoveryCodes(fx.app.io);
    const args = finishArgs(fx, arena, user, seeded, now, &recovery);
    const existing = try fx.db.prepare("INSERT INTO sessions (id, user_id, token_hash, method, created_at, last_seen_at, expires_at, step_up_at) VALUES (?, ?, ?, 'mobile', ?, ?, ?, ?)");
    defer existing.finalize();
    try existing.bindText(1, &args.registration.session_id);
    try existing.bindText(2, user.id);
    try existing.bindText(3, &args.registration.token_hash);
    try existing.bindInt(4, now);
    try existing.bindInt(5, now);
    try existing.bindInt(6, now + mobile_ttl_ms);
    try existing.bindInt(7, now);
    _ = try existing.step();

    try std.testing.expectError(error.Constraint, fx.db.transaction(args, finishEnrollment));
    const state = try fx.db.prepare("SELECT e.used_at, c.used_at, (SELECT count(*) FROM mobile_devices), (SELECT count(*) FROM recovery_codes) FROM enrollments e JOIN mobile_challenges c ON c.id = ? WHERE e.code_hash = ?");
    defer state.finalize();
    try state.bindText(1, seeded.challenge_id);
    try state.bindText(2, &seeded.hash);
    try std.testing.expect(try state.step());
    try std.testing.expect(state.isNull(0));
    try std.testing.expect(state.isNull(1));
    try std.testing.expectEqual(@as(i64, 0), state.int(2));
    try std.testing.expectEqual(@as(i64, 0), state.int(3));
}
