//! Push target registration and sanitized target listing.
const std = @import("std");
const httpz = @import("httpz");
const Call = @import("../http/routes.zig").Call;
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const sqlite = @import("../db/sqlite.zig");
const query = @import("../http/query.zig");
const safe_endpoint = @import("safe_endpoint.zig");
const Fixture = @import("../auth/fixture.zig").Fixture;
const org_repo = @import("../orgs/repo.zig");
const AgentCtx = @import("../agents/routes.zig").Ctx;
const KeyStore = @import("../agents/keys.zig").Store;

const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Platform = enum { ios, android };

const MobileBody = struct {
    relay_url: []const u8,
    platform: Platform,
    app_id: []const u8,
    push_token: []const u8,
    relay_secret: ?[]const u8,
};

fn fieldString(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn validLength(text: []const u8, min: usize, max: usize) bool {
    const len = parity.codePoints(text) catch return false;
    return len >= min and len <= max;
}

fn parseBody(arena: Allocator, req: *httpz.Request) !MobileBody {
    const bytes = req.body() orelse return error.InvalidBody;
    const value = std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .duplicate_field_behavior = .use_last }) catch return error.InvalidBody;
    const object = switch (value) {
        .object => |obj| obj,
        else => return error.InvalidBody,
    };
    const relay_url = fieldString(object, "relayUrl") orelse return error.InvalidBody;
    const app_id = fieldString(object, "appId") orelse return error.InvalidBody;
    const push_token = fieldString(object, "pushToken") orelse return error.InvalidBody;
    const platform_text = fieldString(object, "platform") orelse return error.InvalidBody;
    const platform = std.meta.stringToEnum(Platform, platform_text) orelse return error.InvalidBody;
    const relay_secret = if (object.get("relaySecret")) |secret_value| switch (secret_value) {
        .string => |secret| secret,
        else => return error.InvalidBody,
    } else null;
    if (!validLength(relay_url, 0, 2048) or !validLength(app_id, 1, 120) or
        !validLength(push_token, 16, 4096) or
        (relay_secret != null and !validLength(relay_secret.?, 16, 256))) return error.InvalidBody;
    return .{ .relay_url = relay_url, .platform = platform, .app_id = app_id, .push_token = push_token, .relay_secret = relay_secret };
}

const Existing = struct { id: []const u8, secret_name: ?[]const u8 };
const FindArgs = struct { arena: Allocator, member_id: []const u8, push_token: []const u8 };

fn findExisting(db: sqlite.Db, args: FindArgs) !?Existing {
    const stmt = try db.prepare("SELECT id, value FROM notify_targets WHERE member_id = ? AND channel = 'push' ORDER BY created_at, id");
    defer stmt.finalize();
    try stmt.bindText(1, args.member_id);
    while (try stmt.step()) {
        const id = try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow;
        const raw = try stmt.textAlloc(args.arena, 1) orelse return error.CorruptRow;
        const parsed = try std.json.parseFromSliceLeaky(Value, args.arena, raw, .{ .duplicate_field_behavior = .use_last });
        const value = switch (parsed) {
            .object => |object| object,
            else => return error.CorruptRow,
        };
        if (!std.mem.eql(u8, fieldString(value, "kind") orelse "", "mobile_relay") or
            !std.mem.eql(u8, fieldString(value, "pushToken") orelse "", args.push_token)) continue;
        return .{ .id = id, .secret_name = fieldString(value, "secretName") };
    }
    return null;
}

fn findExistingLocked(args: *const FindArgs, state: *@import("../app.zig").State) !?Existing {
    return findExisting(.{ .handle = state.db orelse return error.NoDatabase }, args.*);
}

pub const CallerArgs = struct { arena: Allocator, user_id: []const u8, org_slug: ?[]const u8 };

pub fn callerMemberId(db: sqlite.Db, args: CallerArgs) !?[]const u8 {
    const slug = args.org_slug orelse "";
    const stmt = if (slug.len != 0)
        try db.prepare("SELECT m.id FROM orgs o JOIN members m ON m.org_id = o.id WHERE m.user_id = ? AND o.slug = ? LIMIT 1")
    else
        try db.prepare("SELECT m.id FROM orgs o JOIN members m ON m.org_id = o.id WHERE m.user_id = ? ORDER BY o.created_at, o.id LIMIT 1");
    defer stmt.finalize();
    try stmt.bindText(1, args.user_id);
    if (slug.len != 0) try stmt.bindText(2, slug);
    if (!try stmt.step()) return null;
    return try stmt.textAlloc(args.arena, 0) orelse error.CorruptRow;
}

fn callerMemberLocked(args: *const CallerArgs, state: *@import("../app.zig").State) !?[]const u8 {
    return callerMemberId(.{ .handle = state.db orelse return error.NoDatabase }, args.*);
}

pub fn orgSlug(call: *Call) !?[]const u8 {
    return query.first(call.res.arena, call.req.url.query, "org");
}

const UpsertArgs = struct {
    id: []const u8,
    member_id: []const u8,
    value: []const u8,
    now: i64,
};

fn upsert(db: sqlite.Db, args: UpsertArgs) !void {
    const stmt = try db.prepare("INSERT INTO notify_targets (id, member_id, channel, value, created_at) VALUES (?, ?, 'push', ?, ?) ON CONFLICT(id) DO UPDATE SET value = excluded.value, created_at = excluded.created_at");
    defer stmt.finalize();
    try stmt.bindText(1, args.id);
    try stmt.bindText(2, args.member_id);
    try stmt.bindText(3, args.value);
    try stmt.bindInt(4, args.now);
    _ = try stmt.step();
}

fn upsertLocked(args: *const UpsertArgs, state: *@import("../app.zig").State) !void {
    try upsert(.{ .handle = state.db orelse return error.NoDatabase }, args.*);
}

fn targetValue(arena: Allocator, body: MobileBody, session_id: []const u8, secret_name: ?[]const u8) ![]const u8 {
    var value = std.json.ObjectMap.empty;
    try value.put(arena, "kind", .{ .string = "mobile_relay" });
    try value.put(arena, "relayUrl", .{ .string = body.relay_url });
    try value.put(arena, "platform", .{ .string = @tagName(body.platform) });
    try value.put(arena, "appId", .{ .string = body.app_id });
    try value.put(arena, "pushToken", .{ .string = body.push_token });
    try value.put(arena, "sessionId", .{ .string = session_id });
    if (secret_name) |name| try value.put(arena, "secretName", .{ .string = name });
    return std.json.Stringify.valueAlloc(arena, Value{ .object = value }, .{});
}

const active_relay_session =
    \\ s.revoked_at IS NULL AND s.expires_at > ?
    \\ AND (s.method != 'mobile' OR EXISTS (
    \\     SELECT 1 FROM mobile_devices d WHERE d.session_id = s.id AND d.user_id = s.user_id
    \\ ))
;

pub fn relaySessionActive(db: sqlite.Db, member_id: []const u8, session_id: []const u8, now: i64) sqlite.Error!bool {
    const stmt = try db.prepare(
        "SELECT 1 FROM sessions s JOIN members m ON m.user_id = s.user_id " ++
            "WHERE s.id = ? AND m.id = ? AND" ++ active_relay_session,
    );
    defer stmt.finalize();
    try stmt.bindText(1, session_id);
    try stmt.bindText(2, member_id);
    try stmt.bindInt(3, now);
    return stmt.step();
}

const Registration = struct {
    arena: Allocator,
    actor: @import("../http/policy.zig").Actor,
    member_id: []const u8,
    org_slug: ?[]const u8,
    body: MobileBody,
    io: std.Io,

    fn authorize(registration: Registration, db: sqlite.Db) !void {
        const stmt = try db.prepare(
            "SELECT 1 FROM sessions s WHERE s.id = ? AND s.user_id = ? AND s.method = ? AND" ++ active_relay_session,
        );
        defer stmt.finalize();
        try stmt.bindText(1, registration.actor.session_id);
        try stmt.bindText(2, registration.actor.user_id);
        try stmt.bindText(3, registration.actor.method);
        try stmt.bindInt(4, ids.nowMs(registration.io));
        if (!try stmt.step()) return error.Unauthorized;
        const current = try callerMemberId(db, .{
            .arena = registration.arena,
            .user_id = registration.actor.user_id,
            .org_slug = registration.org_slug,
        }) orelse return error.NotFound;
        if (!std.mem.eql(u8, current, registration.member_id)) return error.NotFound;
    }

    fn existing(registration: Registration, state: *@import("../app.zig").State) !?Existing {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        try registration.authorize(db);
        return findExisting(db, .{
            .arena = registration.arena,
            .member_id = registration.member_id,
            .push_token = registration.body.push_token,
        });
    }
};

pub fn findExistingAlias(name: []const u8, state: *@import("../app.zig").State) !bool {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    const stmt = try db.prepare(
        "SELECT 1 FROM notify_targets WHERE json_valid(value) AND " ++
            "(json_extract(value, '$.secretName') = ?1 OR " ++
            "(channel = 'webhook' AND json_extract(value, '$.secretName') IS NULL AND 'webhook.' || id = ?1)) LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bindText(1, name);
    return try stmt.step();
}

pub fn discardAlias(app: *@import("../app.zig").App, arena: Allocator, store: *KeyStore, name: []const u8) void {
    const referenced = app.withLock(name, findExistingAlias) catch |err| {
        std.log.warn("could not check an unused push secret alias: {t}", .{err});
        return;
    };
    if (!referenced) store.removePushSecret(arena, name) catch |err|
        std.log.warn("could not remove an unused push secret alias: {t}", .{err});
}

const Change = struct {
    registration: Registration,
    id: []const u8,
    stored: []const u8,
    rotate: bool,
    committed: *bool,

    fn apply(change: Change, state: *@import("../app.zig").State) !void {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        if (!change.rotate) return db.transaction(change, write);
        const previous = try synchronousMode(db);
        const restore_sql: [:0]const u8 = switch (previous) {
            0 => "PRAGMA main.synchronous = OFF",
            1 => "PRAGMA main.synchronous = NORMAL",
            2, 3 => return db.transaction(change, write),
            else => return error.NoSynchronousMode,
        };
        try db.exec("PRAGMA main.synchronous = FULL");
        db.transaction(change, write) catch |err| {
            restoreSynchronous(db, restore_sql) catch |restore_err|
                std.log.warn("could not restore SQLite synchronous mode after failed notification write: {t}", .{restore_err});
            return err;
        };
        change.committed.* = true;
        restoreAfterCommit(db, restore_sql);
    }

    fn write(change: Change, db: sqlite.Db) !void {
        try change.registration.authorize(db);
        const stmt = try db.prepare(
            "INSERT INTO notify_targets (id, member_id, channel, value, created_at) VALUES (?, ?, 'push', ?, ?) " ++
                "ON CONFLICT(id) DO UPDATE SET value = excluded.value, created_at = excluded.created_at " ++
                "WHERE notify_targets.member_id = excluded.member_id AND notify_targets.channel = 'push' RETURNING id",
        );
        defer stmt.finalize();
        try stmt.bindText(1, change.id);
        try stmt.bindText(2, change.registration.member_id);
        try stmt.bindText(3, change.stored);
        try stmt.bindInt(4, ids.nowMs(change.registration.io));
        if (!try stmt.step()) return error.NotFound;
        _ = try stmt.step();
    }
};

fn restoreSynchronous(db: sqlite.Db, sql: [:0]const u8) !void {
    try db.exec(sql);
}

fn restoreAfterCommit(db: sqlite.Db, sql: [:0]const u8) void {
    restoreSynchronous(db, sql) catch |err|
        std.log.warn("notification target committed but SQLite synchronous mode was not restored: {t}", .{err});
}

fn synchronousMode(db: sqlite.Db) !i64 {
    const stmt = try db.prepare("PRAGMA main.synchronous");
    defer stmt.finalize();
    if (!try stmt.step()) return error.NoSynchronousMode;
    return stmt.int(0);
}

pub var registration_mutex: std.Io.Mutex = .init;

fn register(app: *@import("../app.zig").App, registration: Registration, store: *KeyStore) ![]const u8 {
    registration_mutex.lockUncancelable(app.io);
    defer registration_mutex.unlock(app.io);
    const existing = try app.withLock(registration, Registration.existing);
    const new_id = ids.uuidV7(app.io);
    const id = if (existing) |row| row.id else try registration.arena.dupe(u8, &new_id);
    const previous_alias = if (existing) |row| row.secret_name else null;
    const secret_name = if (registration.body.relay_secret != null)
        try std.fmt.allocPrint(registration.arena, "push.{s}", .{if (existing != null) &ids.uuidV7(app.io) else id})
    else
        previous_alias;
    const stored = try targetValue(registration.arena, registration.body, registration.actor.session_id, secret_name);
    if (registration.body.relay_secret) |secret| try store.stagePushSecret(registration.arena, secret_name.?, secret);
    var committed = false;
    const change: Change = .{
        .registration = registration,
        .id = id,
        .stored = stored,
        .rotate = registration.body.relay_secret != null and previous_alias != null,
        .committed = &committed,
    };
    app.withLock(change, Change.apply) catch |err| {
        if (registration.body.relay_secret != null and !committed) discardAlias(app, registration.arena, store, secret_name.?);
        return err;
    };
    if (change.rotate) discardAlias(app, registration.arena, store, previous_alias.?);
    return id;
}

pub fn registerMobile(call: *Call) anyerror!void {
    const actor = call.actor orelse return error.Unauthorized;
    const slug = try orgSlug(call);
    const agents = call.services.agents orelse return headers.sendError(call.res, 501, "not_implemented");
    const member_id = try call.services.app.withLock(&CallerArgs{
        .arena = call.res.arena,
        .user_id = actor.user_id,
        .org_slug = slug,
    }, callerMemberLocked) orelse return headers.sendError(call.res, 404, "not_found");
    const body = parseBody(call.res.arena, call.req) catch return headers.sendError(call.res, 400, "invalid body");
    const test_mode = agents.env.get("HARNESS_TEST") != null and std.mem.eql(u8, agents.env.get("HARNESS_TEST").?, "1");
    safe_endpoint.check(call.services.app.io, body.relay_url, test_mode) catch return headers.sendError(call.res, 400, "invalid relay url");

    const registration = Registration{
        .arena = call.res.arena,
        .actor = actor,
        .member_id = member_id,
        .org_slug = slug,
        .body = body,
        .io = call.services.app.io,
    };
    const id = try register(call.services.app, registration, &agents.keys);
    call.res.status = 201;
    try headers.sendJson(call.res, .{ .id = id });
}

const TargetView = struct { id: []const u8, channel: []const u8, label: []const u8 };
const ListArgs = struct { arena: Allocator, member_id: []const u8 };

fn targetLabel(arena: Allocator, channel: []const u8, raw: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, raw, .{ .duplicate_field_behavior = .use_last }) catch return error.CorruptRow;
    const value = switch (parsed) {
        .object => |object| object,
        else => return error.CorruptRow,
    };
    if (std.mem.eql(u8, channel, "push")) {
        if (std.mem.eql(u8, fieldString(value, "kind") orelse "", "mobile_relay")) {
            if (fieldString(value, "platform")) |platform| if (fieldString(value, "appId")) |app_id|
                return std.fmt.allocPrint(arena, "{s}:{s}", .{ platform, app_id });
        }
        const endpoint = fieldString(value, "endpoint") orelse fieldString(value, "relayUrl") orelse return "browser";
        return safe_endpoint.label(arena, endpoint);
    }
    const key: []const u8 = if (std.mem.eql(u8, channel, "email")) "address" else if (std.mem.eql(u8, channel, "slack")) "userId" else if (std.mem.eql(u8, channel, "telegram")) "chatId" else if (std.mem.eql(u8, channel, "webhook")) "url" else return "";
    return fieldString(value, key) orelse "";
}

fn listTargets(db: sqlite.Db, args: ListArgs) ![]TargetView {
    const stmt = try db.prepare("SELECT id, channel, value FROM notify_targets WHERE member_id = ? ORDER BY created_at, id");
    defer stmt.finalize();
    try stmt.bindText(1, args.member_id);
    var rows: std.ArrayList(TargetView) = .empty;
    while (try stmt.step()) {
        const id = try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow;
        const channel = try stmt.textAlloc(args.arena, 1) orelse return error.CorruptRow;
        const raw = try stmt.textAlloc(args.arena, 2) orelse return error.CorruptRow;
        try rows.append(args.arena, .{ .id = id, .channel = channel, .label = try targetLabel(args.arena, channel, raw) });
    }
    return rows.items;
}

fn listTargetsLocked(args: *const ListArgs, state: *@import("../app.zig").State) ![]TargetView {
    return listTargets(.{ .handle = state.db orelse return error.NoDatabase }, args.*);
}

pub fn targets(call: *Call) anyerror!void {
    const actor = call.actor orelse return error.Unauthorized;
    const member_id = try call.services.app.withLock(&CallerArgs{ .arena = call.res.arena, .user_id = actor.user_id, .org_slug = try orgSlug(call) }, callerMemberLocked) orelse return headers.sendError(call.res, 404, "not_found");
    const rows = try call.services.app.withLock(&ListArgs{ .arena = call.res.arena, .member_id = member_id }, listTargetsLocked);
    try headers.sendJson(call.res, rows);
}

test "notification target labels do not include relay secrets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const target = try std.json.Stringify.valueAlloc(arena_state.allocator(), .{ .kind = "mobile_relay", .platform = "ios", .appId = "com.example", .pushToken = "secret-token", .secretName = "push.some-id" }, .{});
    try std.testing.expectEqualStrings("ios:com.example", try targetLabel(arena_state.allocator(), "push", target));
}

test "notification target JSON stores the session and secret reference privately" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const encoded = try targetValue(arena, .{
        .relay_url = "https://relay.example.test/push",
        .platform = .ios,
        .app_id = "com.example",
        .push_token = "0123456789abcdef",
        .relay_secret = "sensitive-relay-secret",
    }, "registered-session", "push.device-id");
    try std.testing.expectEqualStrings(
        \\{"kind":"mobile_relay","relayUrl":"https://relay.example.test/push","platform":"ios","appId":"com.example","pushToken":"0123456789abcdef","sessionId":"registered-session","secretName":"push.device-id"}
    , encoded);
}

test "notification caller uses the first org or the requested org member id" {
    const fx = try Fixture.create(std.testing.allocator, std.testing.io);
    defer fx.destroy();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fx.addUser("alice", false);
    const first = try org_repo.createOrg(fx.db, std.testing.io, arena, .{ .name = "First", .slug = "first", .owner_user_id = "alice", .owner_name = "Alice", .owner_handle = "alice" });
    const second = try org_repo.createOrg(fx.db, std.testing.io, arena, .{ .name = "Second", .slug = "second", .owner_user_id = "alice", .owner_name = "Alice", .owner_handle = "alice" });
    const first_member = (try org_repo.memberForUser(fx.db, arena, first.id, "alice")).?;
    const second_member = (try org_repo.memberForUser(fx.db, arena, second.id, "alice")).?;
    try std.testing.expectEqualStrings(first_member.id, (try callerMemberId(fx.db, .{ .arena = arena, .user_id = "alice", .org_slug = null })).?);
    try std.testing.expectEqualStrings(second_member.id, (try callerMemberId(fx.db, .{ .arena = arena, .user_id = "alice", .org_slug = "second" })).?);
    try std.testing.expect((try callerMemberId(fx.db, .{ .arena = arena, .user_id = "alice", .org_slug = "missing" })) == null);
}

const TestSecretWriter = struct {
    const TestFixture = @import("../auth/fixture.zig").Fixture;
    const RunError = @import("../agents/runner.zig").Error;
    const Out = @import("../agents/runner.zig").Out;
    const EnvPair = @import("../agents/specs.zig").EnvPair;

    fixture: *TestFixture,
    fault: enum { none, unlink_device, revoke_session, change_membership } = .none,

    fn run(opaque_self: *anyopaque, _: Allocator, argv: []const []const u8, _: i64, _: []const EnvPair) RunError!Out {
        const self: *TestSecretWriter = @ptrCast(@alignCast(opaque_self));
        std.debug.assert(std.mem.eql(u8, "tmutil", argv[0]));
        const sql = switch (self.fault) {
            .none => return .{ .code = 0, .stdout = "", .stderr = "" },
            .unlink_device => "DELETE FROM mobile_devices WHERE id = 'device'",
            .revoke_session => "UPDATE sessions SET revoked_at = 1 WHERE id = 'session'",
            .change_membership => "UPDATE orgs SET slug = 'gamma' WHERE id = 'one'",
        };
        self.fault = .none;
        self.fixture.db.exec(sql) catch @panic("could not update the notification fixture");
        return .{ .code = 0, .stdout = "", .stderr = "" };
    }
};

test "notify mobile registration rechecks session and membership and preserves relay secrets on failure" {
    const testing = std.testing;
    const TestFixture = @import("../auth/fixture.zig").Fixture;
    const codes = @import("../auth/codes.zig");
    const Actor = @import("../http/policy.zig").Actor;
    const keys = @import("../agents/keys.zig");
    const fx = try TestFixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(testing.io, &path)];
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var backup = TestSecretWriter{ .fixture = fx };
    var store: keys.Store = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .home = home,
        .env = &env,
        .runner = .{ .ctx = &backup, .run_fn = TestSecretWriter.run },
    };
    var diag: keys.Diag = .{};
    try store.put(arena, &diag, .anthropic, "fixture-unrelated");
    try fx.addUser("alice", false);
    try fx.addUser("bob", false);
    try fx.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('one', 'alpha', 'Alpha', 1), ('two', 'beta', 'Beta', 2);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('alice-one', 'one', 'human', 'alice', 'alice', 'Alice', 'owner', 1),
        \\       ('bob-two', 'two', 'human', 'bob', 'bob', 'Bob', 'owner', 2);
        \\INSERT INTO notify_targets VALUES ('web', 'alice-one', 'push', '{"endpoint":"https://EXAMPLE.test:8443/web"}', 1),
        \\                                  ('email', 'bob-two', 'email', '{"address":"bob@example.test"}', 2);
        \\INSERT INTO sessions (id, user_id, token_hash, method, created_at, last_seen_at, expires_at)
        \\VALUES ('session', 'alice', 'fixture-hash', 'mobile', 0, 0, 9223372036854775807);
        \\INSERT INTO mobile_devices VALUES ('device', 'alice', 'session', 'Fixture', 'ios', 'fixture-public', 0, 0);
    );
    const actor: Actor = .{ .user_id = "alice", .session_id = "session", .method = "mobile" };
    const registration: Registration = .{
        .arena = arena,
        .actor = actor,
        .member_id = "alice-one",
        .org_slug = "alpha",
        .body = .{
            .relay_url = "http://localhost:9/relay",
            .platform = .ios,
            .app_id = "dev.harness",
            .push_token = "fixture-target-token",
            .relay_secret = "fixture-original-secret",
        },
        .io = testing.io,
    };
    try fx.run("CREATE TRIGGER reject_insert BEFORE INSERT ON notify_targets BEGIN SELECT RAISE(ABORT, 'fixture insert failed'); END;");
    const before = try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096));
    try testing.expectError(error.Constraint, register(&fx.app, registration, &store));
    try testing.expectEqualStrings(before, try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096)));
    try fx.run("DROP TRIGGER reject_insert");
    const id = try register(&fx.app, registration, &store);
    const binding = "SELECT 1 FROM notify_targets WHERE id = ? AND json_extract(value, '$.sessionId') = ?";
    try testing.expect(try codes.exists(fx.db, binding, &.{ .{ .text = id }, .{ .text = "session" } }));
    try testing.expect(try relaySessionActive(fx.db, "alice-one", "session", 1));
    try testing.expect(!try relaySessionActive(fx.db, "bob-two", "session", 1));
    try testing.expect(!try relaySessionActive(fx.db, "alice-one", "session", std.math.maxInt(i64)));
    const original = try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096));
    const original_alias = try std.fmt.allocPrint(arena, "push.{s}", .{id});
    var rotating = registration;
    rotating.body.platform = .android;
    rotating.body.relay_secret = "fixture-replacement-secret";
    store.test_fail_after_rename = true;
    try testing.expectError(error.PostRenameSyncFailure, register(&fx.app, rotating, &store));
    try testing.expectEqualStrings(original, try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096)));
    const after_store_failure = try fx.app.withLock(&FindArgs{ .arena = arena, .member_id = "alice-one", .push_token = registration.body.push_token }, findExistingLocked);
    try testing.expectEqualStrings(id, after_store_failure.?.id);
    try testing.expectEqualStrings(original_alias, after_store_failure.?.secret_name.?);
    try fx.run("CREATE TRIGGER reject_update BEFORE UPDATE ON notify_targets BEGIN SELECT RAISE(ABORT, 'fixture update failed'); END;");
    try testing.expectError(error.Constraint, register(&fx.app, rotating, &store));
    try testing.expectEqual(@as(i64, 1), try synchronousMode(fx.db));
    try testing.expectEqualStrings(original, try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096)));
    try fx.run("DROP TRIGGER reject_update");

    backup.fault = .change_membership;
    try testing.expectError(error.NotFound, register(&fx.app, rotating, &store));
    try testing.expectEqualStrings(original, try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096)));
    try fx.run("UPDATE orgs SET slug = 'alpha' WHERE id = 'one'");
    backup.fault = .unlink_device;
    try testing.expectError(error.Unauthorized, register(&fx.app, rotating, &store));
    try testing.expectEqualStrings(original, try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096)));
    try testing.expect(!try relaySessionActive(fx.db, "alice-one", "session", 1));
    try fx.run("INSERT INTO mobile_devices VALUES ('device', 'alice', 'session', 'Fixture', 'ios', 'fixture-public', 0, 0)");
    backup.fault = .revoke_session;
    try testing.expectError(error.Unauthorized, register(&fx.app, rotating, &store));
    try testing.expectEqualStrings(original, try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096)));
    try testing.expect(!try relaySessionActive(fx.db, "alice-one", "session", 1));
    try testing.expect(try codes.exists(fx.db, binding, &.{ .{ .text = id }, .{ .text = "session" } }));

    try fx.run(
        \\INSERT INTO sessions (id, user_id, token_hash, method, created_at, last_seen_at, expires_at)
        \\VALUES ('browser', 'alice', 'fixture-browser-hash', 'email', 0, 0, 9223372036854775807);
        \\PRAGMA synchronous = OFF;
        \\CREATE TRIGGER require_durability BEFORE UPDATE ON notify_targets
        \\WHEN (SELECT synchronous FROM pragma_synchronous) != 2
        \\BEGIN SELECT RAISE(ABORT, 'fixture rotation requires FULL'); END;
    );
    rotating.actor = .{ .user_id = "alice", .session_id = "browser", .method = "email" };
    try testing.expectEqualStrings(id, try register(&fx.app, rotating, &store));
    try testing.expect(try codes.exists(fx.db, binding, &.{ .{ .text = id }, .{ .text = "browser" } }));
    try testing.expect(try relaySessionActive(fx.db, "alice-one", "browser", 1));
    try testing.expectEqual(@as(i64, 0), try synchronousMode(fx.db));
    const replacement = try fx.app.withLock(&FindArgs{ .arena = arena, .member_id = "alice-one", .push_token = registration.body.push_token }, findExistingLocked);
    try testing.expect(!std.mem.eql(u8, original_alias, replacement.?.secret_name.?));
    const updated = try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096));
    const entries = try std.json.parseFromSliceLeaky(Value, arena, updated, .{});
    try testing.expectEqual(@as(usize, 2), entries.object.count());
    try testing.expectEqualStrings("fixture-unrelated", entries.object.get("anthropic").?.string);
    try testing.expectEqualStrings("fixture-replacement-secret", entries.object.get(replacement.?.secret_name.?).?.string);
    const targets_now = try fx.app.withLock(&ListArgs{ .arena = arena, .member_id = "alice-one" }, listTargetsLocked);
    try testing.expectEqual(@as(usize, 2), targets_now.len);
    try testing.expectEqualStrings("example.test:8443", targets_now[0].label);
    try testing.expectEqualStrings(id, targets_now[1].id);
    try testing.expectEqualStrings("android:dev.harness", targets_now[1].label);
}

test "notify: synchronous restoration failure leaves committed database writes intact" {
    const TestFixture = @import("../auth/fixture.zig").Fixture;
    const testing = std.testing;
    const fx = try TestFixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    try fx.run("CREATE TABLE durable_marker (id TEXT PRIMARY KEY); INSERT INTO durable_marker VALUES ('committed');");
    restoreAfterCommit(fx.db, "NOT A PRAGMA");
    const stmt = try fx.db.prepare("SELECT id FROM durable_marker");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("committed", (try stmt.text(0)).?);
}
