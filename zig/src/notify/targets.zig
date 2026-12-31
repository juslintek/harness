const std = @import("std");
const app_mod = @import("../app.zig");
const KeyStore = @import("../agents/keys.zig").Store;
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Actor = @import("../http/policy.zig").Actor;
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const mobile = @import("mobile_routes.zig");
const safe_endpoint = @import("safe_endpoint.zig");
const vapid = @import("vapid.zig");
const web_push_crypto = @import("web_push_crypto.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Channel = enum { push, email, slack, telegram, webhook };
const Webhook = struct { url: []const u8, secret: ?[]const u8 = null };
const Body = union(enum) {
    standard: struct { channel: Channel, value: []const u8 },
    webhook: Webhook,
};

const replay_note = "Verify X-Harness-Signature over the X-Harness-Timestamp value, a dot, then the raw request body, and reject timestamps older than 5 minutes. The secret is shown only once.";

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn bounded(text: []const u8, min: usize, max: usize) bool {
    const len = parity.codePoints(text) catch return false;
    return len >= min and len <= max;
}

fn parseObject(arena: Allocator, raw: []const u8) !std.json.ObjectMap {
    const text = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const normalized = try parity.normalizeJsonSurrogates(arena, text);
    const parsed = std.json.parseFromSliceLeaky(Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (parsed != .object) return error.InvalidBody;
    return parsed.object;
}

fn parseBody(arena: Allocator, raw: []const u8) !Body {
    const object = try parseObject(arena, raw);
    const channel_name = stringField(object, "channel") orelse return error.InvalidBody;
    const channel = std.meta.stringToEnum(Channel, channel_name) orelse return error.InvalidBody;
    if (channel == .webhook) {
        const url = stringField(object, "url") orelse return error.InvalidBody;
        if (!bounded(url, 0, 2000)) return error.InvalidBody;
        const secret = if (object.get("secret")) |item| blk: {
            if (item != .string or !bounded(item.string, 16, 200)) return error.InvalidBody;
            break :blk item.string;
        } else null;
        return .{ .webhook = .{ .url = url, .secret = secret } };
    }

    const record = object.get("value") orelse return error.InvalidBody;
    if (record != .object) return error.InvalidBody;
    for (record.object.keys(), record.object.values()) |key, entry| {
        if (std.mem.eql(u8, key, "__proto__")) continue;
        if (entry != .string or !bounded(entry.string, 0, 2000)) return error.InvalidBody;
    }
    const required: []const []const u8 = switch (channel) {
        .push => &.{ "endpoint", "p256dh", "auth" },
        .email => &.{"address"},
        .slack => &.{"userId"},
        .telegram => &.{"chatId"},
        .webhook => unreachable,
    };
    var kept: std.json.ObjectMap = .empty;
    for (required) |key| {
        const value = parity.jsTrim(stringField(record.object, key) orelse return error.InvalidBody);
        if (value.len == 0) return error.InvalidBody;
        try kept.put(arena, key, .{ .string = value });
    }
    return .{ .standard = .{
        .channel = channel,
        .value = try std.json.Stringify.valueAlloc(arena, Value{ .object = kept }, .{}),
    } };
}

const Caller = struct {
    member: mobile.CallerArgs,
    actor: Actor,
    io: std.Io,

    fn fromCall(call: *Call) !Caller {
        const actor = call.actor orelse return error.Unauthorized;
        return .{
            .member = .{ .arena = call.res.arena, .user_id = actor.user_id, .org_slug = try mobile.orgSlug(call) },
            .actor = actor,
            .io = call.services.app.io,
        };
    }

    fn memberId(self: Caller, db: sqlite.Db) ![]const u8 {
        _ = try sessions.currentInstanceAdmin(db, self.actor, ids.nowMs(self.io)) orelse return error.Unauthorized;
        return try mobile.callerMemberId(db, self.member) orelse error.NotFound;
    }

    fn read(self: Caller, state: *app_mod.State) ![]const u8 {
        return self.memberId(.{ .handle = state.db orelse return error.NoDatabase });
    }
};

const Insert = struct {
    caller: Caller,
    member_id: []const u8,
    channel: Channel,
    value: []const u8,
    id: []const u8,

    fn run(self: Insert, state: *app_mod.State) ![]const u8 {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        if (self.channel == .webhook) return db.durableTransaction(self, write);
        return db.transaction(self, write);
    }

    fn write(self: Insert, db: sqlite.Db) ![]const u8 {
        if (!std.mem.eql(u8, self.member_id, try self.caller.memberId(db))) return error.NotFound;
        if (self.channel != .webhook) {
            const same = try db.prepare("SELECT id FROM notify_targets WHERE member_id = ? AND channel = ? AND value = ?");
            defer same.finalize();
            try same.bindText(1, self.member_id);
            try same.bindText(2, @tagName(self.channel));
            try same.bindText(3, self.value);
            if (try same.step()) return try same.textAlloc(self.caller.member.arena, 0) orelse error.CorruptRow;
        }
        const stmt = try db.prepare("INSERT INTO notify_targets (id, member_id, channel, value, created_at) VALUES (?, ?, ?, ?, ?)");
        defer stmt.finalize();
        try stmt.bindText(1, self.id);
        try stmt.bindText(2, self.member_id);
        try stmt.bindText(3, @tagName(self.channel));
        try stmt.bindText(4, self.value);
        try stmt.bindInt(5, ids.nowMs(self.caller.io));
        _ = try stmt.step();
        return self.id;
    }

    fn withSecret(self: Insert, app: *app_mod.App, keys: *KeyStore, alias: []const u8, secret: []const u8) ![]const u8 {
        const arena = self.caller.member.arena;
        mobile.registration_mutex.lockUncancelable(app.io);
        defer mobile.registration_mutex.unlock(app.io);
        try keys.stageWebhookSecret(arena, alias, secret);
        errdefer removeUnusedSecret(app, keys, arena, alias) catch |err|
            std.log.warn("could not roll back a staged notification secret: {t}", .{err});
        return app.withLock(self, run);
    }
};

fn removeUnusedSecret(app: *app_mod.App, keys: *KeyStore, arena: Allocator, alias: []const u8) !void {
    if (!try app.withLock(alias, mobile.findExistingAlias)) try keys.removeTargetSecret(arena, alias);
}

pub fn sweepOrphanAliases(app: *app_mod.App, keys: *KeyStore, arena: Allocator) !void {
    mobile.registration_mutex.lockUncancelable(app.io);
    defer mobile.registration_mutex.unlock(app.io);
    const referenced = try app.withLock(arena, referencedAliases);
    try keys.sweepTargetSecrets(arena, referenced);
}

fn referencedAliases(arena: Allocator, state: *app_mod.State) !std.StringHashMapUnmanaged(void) {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    const stmt = try db.prepare(
        "SELECT coalesce(json_extract(value, '$.secretName'), " ++
            "CASE WHEN channel = 'webhook' THEN 'webhook.' || id END) " ++
            "FROM notify_targets WHERE channel IN ('push', 'webhook')",
    );
    defer stmt.finalize();
    var referenced: std.StringHashMapUnmanaged(void) = .empty;
    while (try stmt.step()) {
        const alias = try stmt.textAlloc(arena, 0) orelse continue;
        try referenced.put(arena, alias, {});
    }
    return referenced;
}

fn keyShape(encoded: []const u8, size: usize, first: ?u8) bool {
    var decoded: [65]u8 = undefined;
    defer std.crypto.secureZero(u8, &decoded);
    if (size > decoded.len or !web_push_crypto.decodeKey(decoded[0..size], encoded)) return false;
    return if (first) |prefix| size > 0 and decoded[0] == prefix else true;
}

pub fn pushKey(call: *Call) !void {
    const agent = call.services.agents orelse return error.NoAgentService;
    try headers.sendJson(call.res, .{ .key = try vapid.publicKey(call.res.arena, &agent.keys) });
}

pub fn subscribeBrowserPush(call: *Call) !void {
    const app = call.services.app;
    const caller = try Caller.fromCall(call);
    const member_id = try app.withLock(caller, Caller.read);
    const arena = call.res.arena;
    const body = try parseObject(arena, call.req.body() orelse return error.InvalidBody);
    const endpoint = stringField(body, "endpoint") orelse return error.InvalidBody;
    const keys = body.get("keys") orelse return error.InvalidBody;
    if (keys != .object) return error.InvalidBody;
    const p256dh = stringField(keys.object, "p256dh") orelse return error.InvalidBody;
    const auth = stringField(keys.object, "auth") orelse return error.InvalidBody;
    if (!bounded(endpoint, 0, 2048) or !bounded(p256dh, 0, web_push_crypto.key_max_chars) or !bounded(auth, 0, 100)) return error.InvalidBody;

    const test_mode = if (call.services.agents) |agents| std.mem.eql(u8, agents.env.get("HARNESS_TEST") orelse "", "1") else false;
    safe_endpoint.check(app.io, endpoint, test_mode) catch
        return headers.sendError(call.res, 400, "invalid subscription");
    if (!keyShape(p256dh, 65, 4) or !keyShape(auth, 16, null))
        return headers.sendError(call.res, 400, "invalid subscription");

    const id = ids.uuidV7(app.io);
    const stored = try std.json.Stringify.valueAlloc(arena, .{ .endpoint = endpoint, .p256dh = p256dh, .auth = auth }, .{});
    const saved = try app.withLock(Insert{
        .caller = caller,
        .member_id = member_id,
        .channel = .push,
        .value = stored,
        .id = &id,
    }, Insert.run);
    call.res.status = 201;
    try headers.sendJson(call.res, .{ .id = saved });
}

test "browser push checks the decoded key shape like Bun Buffer.from" {
    const codec = std.base64.standard.Encoder;
    var key: [65]u8 = @splat(0xff);
    key[0] = 4;
    var buffer: [codec.calcSize(key.len)]u8 = undefined;
    const encoded = codec.encode(&buffer, &key);
    try std.testing.expect(keyShape(encoded, 65, 4));
    try std.testing.expect(!keyShape(encoded, 65, 5));
    try std.testing.expect(keyShape("_w?\n", 1, 255));
    try std.testing.expect(!keyShape("_w==AAAA", 2, null));
    try std.testing.expect(keyShape("ŁA", 1, 0));
    try std.testing.expect(!keyShape("_wĽAA", 2, null));
}

pub fn addTarget(call: *Call) anyerror!void {
    const app = call.services.app;
    const caller = try Caller.fromCall(call);
    const member_id = try app.withLock(caller, Caller.read);
    const arena = call.res.arena;
    const body = try parseBody(arena, call.req.body() orelse return error.InvalidBody);
    const id = ids.uuidV7(app.io);
    switch (body) {
        .standard => |target| {
            const saved = try app.withLock(Insert{
                .caller = caller,
                .member_id = member_id,
                .channel = target.channel,
                .value = target.value,
                .id = &id,
            }, Insert.run);
            call.res.status = 201;
            try headers.sendJson(call.res, .{ .id = saved });
        },
        .webhook => |webhook| {
            const agents = call.services.agents orelse return error.NoAgentService;
            const test_mode = std.mem.eql(u8, agents.env.get("HARNESS_TEST") orelse "", "1");
            safe_endpoint.check(app.io, webhook.url, test_mode) catch
                return headers.sendError(call.res, 400, "endpoint is not a public HTTPS address");

            var generated: [64]u8 = undefined;
            const secret = webhook.secret orelse blk: {
                var entropy: [32]u8 = undefined;
                try app.io.randomSecure(&entropy);
                generated = std.fmt.bytesToHex(entropy, .lower);
                break :blk &generated;
            };
            const alias = try std.fmt.allocPrint(arena, "webhook.{s}", .{&id});
            const stored = try std.json.Stringify.valueAlloc(arena, .{ .url = webhook.url, .secretName = alias }, .{});
            const saved = try (Insert{
                .caller = caller,
                .member_id = member_id,
                .channel = .webhook,
                .value = stored,
                .id = &id,
            }).withSecret(app, &agents.keys, alias, secret);
            call.res.status = 201;
            try headers.sendJson(call.res, .{ .id = saved, .secret = secret, .note = replay_note });
        },
    }
}

const Delete = struct {
    caller: Caller,
    id: []const u8,
    have_secret_store: bool,

    fn run(self: Delete, state: *app_mod.State) !?[]const u8 {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        return db.durableTransaction(self, write);
    }

    fn write(self: Delete, db: sqlite.Db) !?[]const u8 {
        const member_id = try self.caller.memberId(db);
        const stmt = try db.prepare("DELETE FROM notify_targets WHERE id = ? AND member_id = ? RETURNING channel, value");
        defer stmt.finalize();
        try stmt.bindText(1, self.id);
        try stmt.bindText(2, member_id);
        if (!try stmt.step()) return error.NotFound;
        const name = try secretAlias(self.caller.member.arena, self.id, (try stmt.text(0)) orelse return error.CorruptRow, (try stmt.text(1)) orelse return error.CorruptRow);
        if (name != null and !self.have_secret_store) return error.NoAgentService;
        _ = try stmt.step();
        return name;
    }
};

fn secretAlias(arena: Allocator, id: []const u8, channel: []const u8, raw: []const u8) !?[]const u8 {
    const webhook = std.mem.eql(u8, channel, "webhook");
    if (!webhook and !std.mem.eql(u8, channel, "push")) return null;
    const value = try std.json.parseFromSliceLeaky(Value, arena, raw, json.parse_options);
    if (value != .object) return error.CorruptRow;
    if (webhook) {
        const own_alias = try std.fmt.allocPrint(arena, "webhook.{s}", .{id});
        const alias = value.object.get("secretName") orelse return own_alias;
        if (alias == .null) return own_alias;
        if (alias == .string and std.mem.eql(u8, alias.string, own_alias)) return own_alias;
        return null;
    }
    const alias = stringField(value.object, "secretName") orelse return null;
    return if (std.mem.startsWith(u8, alias, "push.")) alias else null;
}

pub fn deleteTarget(call: *Call) anyerror!void {
    const app = call.services.app;
    const caller = try Caller.fromCall(call);
    const id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse return error.NotFound);
    const agents = call.services.agents;
    mobile.registration_mutex.lockUncancelable(app.io);
    defer mobile.registration_mutex.unlock(app.io);
    if (try app.withLock(Delete{ .caller = caller, .id = id, .have_secret_store = agents != null }, Delete.run)) |alias| {
        removeUnusedSecret(app, &agents.?.keys, call.res.arena, alias) catch |err|
            std.log.warn("notification target committed but its signing secret could not be removed: {t}", .{err});
    }
    try headers.sendJson(call.res, .{ .ok = true });
}

const TestSecretWriter = struct {
    const agent_runner = @import("../agents/runner.zig");
    const spec = @import("../agents/specs.zig");

    fn run(_: *anyopaque, _: Allocator, _: []const []const u8, _: i64, _: []const spec.EnvPair) agent_runner.Error!agent_runner.Out {
        return .{ .code = 0, .stdout = "", .stderr = "" };
    }
};

test "notify targets: failed webhook insert discards its staged alias" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const keys = @import("../agents/keys.zig");
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.addUser("ada", false);
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'first', 'First', 1);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('member', 'org', 'human', 'ada', 'ada', 'Ada', 'viewer', 1);
        \\INSERT INTO sessions (id, user_id, token_hash, method, created_at, last_seen_at, expires_at)
        \\VALUES ('session', 'ada', 'fixture-hash', 'passkey', 1, 1, 9223372036854775807);
        \\CREATE TRIGGER reject_webhook BEFORE INSERT ON notify_targets BEGIN SELECT RAISE(ABORT, 'fixture insert failed'); END;
    );
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(testing.io, &path)];
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    var store: KeyStore = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .home = home,
        .env = &environment,
        .runner = .{ .ctx = fixture, .run_fn = TestSecretWriter.run },
    };
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var diag: keys.Diag = .{};
    try store.put(arena, &diag, .openai, "fixture-unrelated");
    const baseline = try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096));
    const alias = "webhook.01234567-89ab-cdef-0123-456789abcdef";
    const insert: Insert = .{
        .caller = .{
            .member = .{ .arena = arena, .user_id = "ada", .org_slug = "" },
            .actor = .{ .user_id = "ada", .session_id = "session", .method = "passkey" },
            .io = testing.io,
        },
        .member_id = "member",
        .channel = .webhook,
        .value = "{\"url\":\"https://8.8.8.8/unused\",\"secretName\":\"" ++ alias ++ "\"}",
        .id = "01234567-89ab-cdef-0123-456789abcdef",
    };
    try testing.expectError(error.Constraint, insert.withSecret(&fixture.app, &store, alias, "fixture-webhook-secret"));
    try testing.expectEqualStrings(baseline, try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096)));
    try testing.expect(!try fixture.app.withLock(@as([]const u8, alias), mobile.findExistingAlias));
}

test "notify targets: persisted aliases cannot delete another integration's secret" {
    const testing = std.testing;
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try testing.expectEqual(@as(?[]const u8, null), try secretAlias(arena, "one", "webhook", "{\"secretName\":\"openai\"}"));
    try testing.expectEqual(@as(?[]const u8, null), try secretAlias(arena, "one", "webhook", "{\"secretName\":\"webhook.two\"}"));
    try testing.expectEqual(@as(?[]const u8, null), try secretAlias(arena, "one", "push", "{\"secretName\":\"webhook.two\"}"));
    try testing.expectEqualStrings("webhook.one", (try secretAlias(arena, "one", "webhook", "{}")).?);
    try testing.expectEqualStrings("push.one", (try secretAlias(arena, "one", "push", "{\"secretName\":\"push.one\"}")).?);
}

test "notify targets: startup sweep removes interrupted cleanup aliases and preserves live and legacy secrets" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.addUser("ada", false);
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'first', 'First', 1);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('member', 'org', 'human', 'ada', 'ada', 'Ada', 'viewer', 1);
        \\INSERT INTO notify_targets VALUES
        \\('01234567-89ab-7000-8000-000000000001', 'member', 'webhook', '{"url":"https://8.8.8.8/unused"}', 1),
        \\('01234567-89ab-7000-8000-000000000002', 'member', 'webhook', '{"secretName":"webhook.01234567-89ab-7000-8000-000000000002"}', 2),
        \\('device', 'member', 'push', '{"secretName":"push.01234567-89ab-7000-8000-000000000003"}', 3),
        \\('01234567-89ab-7000-8000-000000000004', 'member', 'webhook', '{"secretName":"webhook.01234567-89ab-7000-8000-000000000004"}', 4);
        \\DELETE FROM notify_targets WHERE id = '01234567-89ab-7000-8000-000000000004';
    );
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(testing.io, &path)];
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    var store: KeyStore = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .home = home,
        .env = &environment,
        .runner = .{ .ctx = fixture, .run_fn = TestSecretWriter.run },
    };
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const kept =
        \\"webhook.01234567-89ab-7000-8000-000000000001":"fixture-implicit",
        \\"webhook.01234567-89ab-7000-8000-000000000002":"fixture-explicit",
        \\"push.01234567-89ab-7000-8000-000000000003":"fixture-current",
        \\"webhook.legacy":"fixture-legacy",
        \\"push.legacy-device":"fixture-legacy-push",
        \\"openai":"fixture-unrelated",
        \\"vapid.private":"fixture-vapid"
    ;
    const initial = "{" ++ kept ++
        ",\"webhook.01234567-89ab-7000-8000-000000000004\":\"fixture-deleted\"," ++
        "\"push.01234567-89ab-7000-8000-000000000005\":\"fixture-rotated\"}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secrets.json", .data = initial });

    for (0..2) |_| {
        try sweepOrphanAliases(&fixture.app, &store, arena);
        const file = try tmp.dir.readFileAlloc(testing.io, "secrets.json", arena, .limited(4096));
        const actual = try std.json.parseFromSliceLeaky(Value, arena, file, json.parse_options);
        const expected = try std.json.parseFromSliceLeaky(Value, arena, "{" ++ kept ++ "}", json.parse_options);
        try testing.expectEqualDeep(expected.object.keys(), actual.object.keys());
        for (expected.object.keys()) |alias| {
            try testing.expectEqualStrings(expected.object.get(alias).?.string, actual.object.get(alias).?.string);
        }
    }
}
