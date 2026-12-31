const std = @import("std");
const State = @import("../app.zig").State;
const sqlite = @import("../db/sqlite.zig");
const sessions = @import("../auth/sessions.zig");
const headers = @import("../http/headers.zig");
const Actor = @import("../http/policy.zig").Actor;
const query = @import("../http/query.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");

const Allocator = std.mem.Allocator;
const Channel = enum { push, email, slack, telegram, webhook };
const Kind = enum { approval_requested, approval_resolved, mention, dm, run_blocked, pool_exhausted };
const Pref = struct { channel: Channel, kind: Kind, enabled: bool };
const channels = std.enums.values(Channel);
const kinds = std.enums.values(Kind);
const PrefGrid = [channels.len * kinds.len]Pref;
const ParseError = error{ InvalidBody, OutOfMemory };

const Request = struct {
    arena: Allocator,
    io: std.Io,
    actor: Actor,
    slug: ?[]const u8,
    pref: ParseError!Pref = error.InvalidBody,

    fn fromCall(call: *Call) !Request {
        const actor = call.actor orelse return error.Unauthorized;
        return .{
            .arena = call.res.arena,
            .io = call.services.app.io,
            .actor = actor,
            .slug = try query.first(call.res.arena, call.req.url.query, "org"),
        };
    }

    fn memberId(request: Request, db: sqlite.Db) ![]const u8 {
        _ = try sessions.currentInstanceAdmin(db, request.actor, ids.nowMs(request.io)) orelse return error.Unauthorized;
        const slug = request.slug orelse "";
        const stmt = if (slug.len == 0)
            try db.prepare("SELECT m.id FROM orgs o JOIN members m ON m.org_id = o.id WHERE m.user_id = ? ORDER BY o.created_at, o.id LIMIT 1")
        else
            try db.prepare("SELECT m.id FROM orgs o JOIN members m ON m.org_id = o.id WHERE m.user_id = ? AND o.slug = ? LIMIT 1");
        defer stmt.finalize();
        try stmt.bindText(1, request.actor.user_id);
        if (slug.len != 0) try stmt.bindText(2, slug);
        if (!try stmt.step()) return error.NotFound;
        return (try stmt.textAlloc(request.arena, 0)) orelse error.CorruptRow;
    }

    fn read(request: Request, state: *State) !PrefGrid {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        return effectivePrefs(db, try request.memberId(db));
    }

    fn update(request: Request, state: *State) !PrefGrid {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        return db.transaction(request, write);
    }

    fn write(request: Request, db: sqlite.Db) !PrefGrid {
        const member_id = try request.memberId(db);
        try setPref(db, member_id, try request.pref);
        return effectivePrefs(db, member_id);
    }
};

pub fn getPrefs(call: *Call) anyerror!void {
    const prefs = try call.services.app.withLock(try Request.fromCall(call), Request.read);
    try headers.sendJson(call.res, prefs);
}

pub fn putPrefs(call: *Call) anyerror!void {
    var request = try Request.fromCall(call);
    if (call.req.body()) |body| request.pref = parsePref(request.arena, body);
    const prefs = try call.services.app.withLock(request, Request.update);
    try headers.sendJson(call.res, prefs);
}

fn parsePref(arena: Allocator, raw: []const u8) ParseError!Pref {
    const bytes = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const normalized = try parity.normalizeJsonSurrogates(arena, bytes);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBody,
    };
    if (value != .object) return error.InvalidBody;
    const channel = value.object.get("channel") orelse return error.InvalidBody;
    const kind = value.object.get("kind") orelse return error.InvalidBody;
    const enabled = value.object.get("enabled") orelse return error.InvalidBody;
    if (channel != .string or kind != .string or enabled != .bool) return error.InvalidBody;
    return .{
        .channel = std.meta.stringToEnum(Channel, channel.string) orelse return error.InvalidBody,
        .kind = std.meta.stringToEnum(Kind, kind.string) orelse return error.InvalidBody,
        .enabled = enabled.bool,
    };
}

fn index(channel: Channel, kind: Kind) usize {
    return @as(usize, @backingInt(channel)) * kinds.len + @backingInt(kind);
}

fn effectivePrefs(db: sqlite.Db, member_id: []const u8) !PrefGrid {
    var prefs: PrefGrid = undefined;
    for (channels) |channel| {
        for (kinds) |kind| {
            const enabled = switch (channel) {
                .push => kind == .approval_requested or kind == .mention or kind == .dm,
                .email => kind == .approval_requested,
                else => false,
            };
            prefs[index(channel, kind)] = .{ .channel = channel, .kind = kind, .enabled = enabled };
        }
    }

    const stmt = try db.prepare("SELECT channel, kind, enabled FROM notify_prefs WHERE member_id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, member_id);
    while (try stmt.step()) {
        const channel = std.meta.stringToEnum(Channel, (try stmt.text(0)) orelse return error.CorruptRow) orelse continue;
        const kind = std.meta.stringToEnum(Kind, (try stmt.text(1)) orelse return error.CorruptRow) orelse continue;
        prefs[index(channel, kind)].enabled = stmt.int(2) == 1;
    }
    return prefs;
}

fn setPref(db: sqlite.Db, member_id: []const u8, pref: Pref) !void {
    const stmt = try db.prepare(
        "INSERT INTO notify_prefs (member_id, channel, kind, enabled) VALUES (?, ?, ?, ?) " ++
            "ON CONFLICT (member_id, channel, kind) DO UPDATE SET enabled = excluded.enabled",
    );
    defer stmt.finalize();
    try stmt.bindText(1, member_id);
    try stmt.bindText(2, @tagName(pref.channel));
    try stmt.bindText(3, @tagName(pref.kind));
    try stmt.bindInt(4, @intFromBool(pref.enabled));
    _ = try stmt.step();
}

const Fixture = @import("../auth/fixture.zig").Fixture;
const testing = std.testing;

fn setup() !*Fixture {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    errdefer fixture.destroy();
    try fixture.addUser("ada", false);
    try fixture.addUser("bob", false);
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES
        \\  ('b', 'second', 'Second', 2), ('a', 'first', 'First', 2), ('c', 'stranger', 'Stranger', 1);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES
        \\  ('a-ada', 'a', 'human', 'ada', 'ada', 'Ada', 'member', 2),
        \\  ('b-ada', 'b', 'human', 'ada', 'ada', 'Ada', 'viewer', 2),
        \\  ('c-bob', 'c', 'human', 'bob', 'bob', 'Bob', 'owner', 1);
        \\INSERT INTO sessions (id, user_id, token_hash, method, created_at, last_seen_at, expires_at) VALUES
        \\  ('ada-passkey', 'ada', 'passkey-hash', 'passkey', 1, 1, 9223372036854775807),
        \\  ('ada-mobile', 'ada', 'mobile-hash', 'mobile', 1, 1, 9223372036854775807),
        \\  ('bob-passkey', 'bob', 'bob-hash', 'passkey', 1, 1, 9223372036854775807);
        \\INSERT INTO mobile_devices (id, user_id, session_id, name, platform, public_key_spki, created_at, last_used_at)
        \\VALUES ('ada-device', 'ada', 'ada-mobile', 'Ada mobile', 'ios', 'key', 1, 1);
    );
    return fixture;
}

test "notify prefs: exact channel-major ordering and default mask" {
    const fixture = try setup();
    defer fixture.destroy();
    const prefs = try effectivePrefs(fixture.db, "a-ada");
    const channel_names = [_][]const u8{ "push", "email", "slack", "telegram", "webhook" };
    const kind_names = [_][]const u8{ "approval_requested", "approval_resolved", "mention", "dm", "run_blocked", "pool_exhausted" };
    try testing.expectEqual(@as(usize, 30), prefs.len);
    for (prefs, 0..) |pref, i| {
        try testing.expectEqualStrings(channel_names[i / kind_names.len], @tagName(pref.channel));
        try testing.expectEqualStrings(kind_names[i % kind_names.len], @tagName(pref.kind));
        try testing.expectEqual(i == 0 or i == 2 or i == 3 or i == 6, pref.enabled);
    }
}

test "notify prefs: strict fields, ignored extras and last duplicate wins" {
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const pref = try parsePref(arena, "\xef\xbb\xbf{\"kind\":0,\"kind\":\"dm\",\"channel\":\"push\",\"enabled\":false,\"extra\":\"\\ud800\"}");
    try testing.expectEqual(Pref{ .channel = .push, .kind = .dm, .enabled = false }, pref);
    for ([_][]const u8{
        "",
        "null",
        "[]",
        "{\"channel\":\"fax\",\"kind\":\"dm\",\"enabled\":true}",
        "{\"channel\":0,\"kind\":\"dm\",\"enabled\":true}",
        "{\"channel\":\"push\",\"kind\":\"DM\",\"enabled\":true}",
        "{\"channel\":\"push\",\"kind\":\"dm\",\"enabled\":\"true\"}",
        "{\"channel\":\"push\",\"kind\":\"dm\"}",
    }) |bad| try testing.expectError(error.InvalidBody, parsePref(arena, bad));
}

test "notify prefs: locked update uses the current session and selected membership" {
    const fixture = try setup();
    defer fixture.destroy();
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    var request: Request = .{
        .arena = storage.allocator(),
        .io = testing.io,
        .actor = .{ .session_id = "ada-passkey", .user_id = "ada", .method = "passkey" },
        .slug = "second",
        .pref = .{ .channel = .push, .kind = .dm, .enabled = false },
    };
    const dm = index(.push, .dm);
    try testing.expect(!(try fixture.app.withLock(request, Request.update))[dm].enabled);
    try testing.expect(!(try fixture.app.withLock(request, Request.read))[dm].enabled);
    request.slug = "";
    try testing.expectEqualStrings("a-ada", try request.memberId(fixture.db));
    try testing.expect((try fixture.app.withLock(request, Request.read))[dm].enabled);
    request.slug = "stranger";
    request.pref = error.InvalidBody;
    try testing.expectError(error.NotFound, fixture.app.withLock(request, Request.update));
    request.slug = "second";
    try testing.expectError(error.InvalidBody, fixture.app.withLock(request, Request.update));
    request.pref = .{ .channel = .push, .kind = .dm, .enabled = true };
    request.actor.session_id = "bob-passkey";
    try testing.expectError(error.Unauthorized, fixture.app.withLock(request, Request.update));
    request.actor.session_id = "ada-passkey";
    try fixture.run("UPDATE sessions SET revoked_at = 1 WHERE id = 'ada-passkey'");
    try testing.expectError(error.Unauthorized, fixture.app.withLock(request, Request.update));
    request.actor = .{ .session_id = "ada-mobile", .user_id = "ada", .method = "mobile" };
    try testing.expect(!(try fixture.app.withLock(request, Request.read))[dm].enabled);
    try testing.expect((try fixture.app.withLock(request, Request.update))[dm].enabled);
    try fixture.run("DELETE FROM mobile_devices WHERE id = 'ada-device'");
    try testing.expectError(error.Unauthorized, fixture.app.withLock(request, Request.update));
    request.actor = .{ .session_id = "bob-passkey", .user_id = "bob", .method = "passkey" };
    request.slug = null;
    try fixture.run("UPDATE sessions SET expires_at = 1 WHERE id = 'bob-passkey'");
    try testing.expectError(error.Unauthorized, fixture.app.withLock(request, Request.read));
}
