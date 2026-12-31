const std = @import("std");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const JsNum = @import("../usage/routes.zig").JsNum;

const models_url = "https://models.dev/api.json";
const fetch_timeout_ms = 30_000;
const max_body_bytes = 16 * 1024 * 1024;
const daily_ms = 24 * 60 * 60 * 1000;
const Value = std.json.Value;

const Row = struct {
    provider: []const u8,
    modelId: []const u8,
    name: []const u8,
    inputUsdMtok: JsNum,
    outputUsdMtok: JsNum,
    cacheReadUsdMtok: ?JsNum,
    contextWindow: ?i64,
    toolCall: bool,
    reasoning: bool,
    fetchedAt: i64,
};

const registry_providers = std.StaticStringMap([]const u8).initComptime(.{
    .{ "claude", "anthropic" },
    .{ "codex", "openai" },
    .{ "gemini", "google" },
    .{ "agy", "google" },
    .{ "copilot", "github-copilot" },
});

pub const Price = struct { input: f64, output: f64, cache_read: f64 };

pub fn priceOf(db: sqlite.Db, runtime: ?[]const u8, model_id: ?[]const u8) sqlite.Error!?Price {
    const provider = registry_providers.get(runtime orelse return null) orelse return null;
    const model = model_id orelse return null;
    if (model.len == 0) return null;
    const stmt = try db.prepare(
        \\SELECT input_usd_mtok, output_usd_mtok, COALESCE(cache_read_usd_mtok, input_usd_mtok)
        \\FROM model_registry WHERE provider = ? AND substr(?, 1, length(model_id)) = model_id
        \\ORDER BY length(model_id) DESC LIMIT 1
    );
    defer stmt.finalize();
    try stmt.bindText(1, provider);
    try stmt.bindText(2, model);
    if (!try stmt.step()) return null;
    return .{ .input = stmt.real(0), .output = stmt.real(1), .cache_read = stmt.real(2) };
}

const Args = struct { arena: std.mem.Allocator, provider: ?[]const u8 };

fn listLocked(db: sqlite.Db, args: Args) anyerror![]Row {
    const stmt = try db.prepare(
        \\SELECT provider, model_id, name, input_usd_mtok, output_usd_mtok, cache_read_usd_mtok,
        \\       context_window, tool_call, reasoning, fetched_at
        \\FROM model_registry WHERE (?1 IS NULL OR provider = ?1) ORDER BY provider, model_id
    );
    defer stmt.finalize();
    if (args.provider) |provider| try stmt.bindText(1, provider) else try stmt.bindNull(1);
    var rows: std.ArrayList(Row) = .empty;
    while (try stmt.step()) {
        try rows.append(args.arena, .{
            .provider = try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow,
            .modelId = try stmt.textAlloc(args.arena, 1) orelse return error.CorruptRow,
            .name = try stmt.textAlloc(args.arena, 2) orelse return error.CorruptRow,
            .inputUsdMtok = .{ .value = stmt.real(3) },
            .outputUsdMtok = .{ .value = stmt.real(4) },
            .cacheReadUsdMtok = if (stmt.isNull(5)) null else .{ .value = stmt.real(5) },
            .contextWindow = if (stmt.isNull(6)) null else stmt.int(6),
            .toolCall = stmt.int(7) == 1,
            .reasoning = stmt.int(8) == 1,
            .fetchedAt = stmt.int(9),
        });
    }
    return rows.items;
}

pub fn list(call: *Call) !void {
    const arena = call.res.arena;
    const provider = try query.first(arena, call.req.url.query, "provider");
    const rows = try codes.run(call.services.app, Args{ .arena = arena, .provider = provider }, listLocked);
    try headers.sendJson(call.res, rows);
}

const Model = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8,
    input: f64,
    output: f64,
    cache_read: ?f64 = null,
    context: ?f64 = null,
    tool_call: bool = false,
    reasoning: bool = false,
};

fn field(object: std.json.ObjectMap, name: []const u8, comptime tag: std.meta.FieldEnum(Value)) !@FieldType(Value, @tagName(tag)) {
    const value = object.get(name) orelse return error.InvalidModel;
    if (value != tag) return error.InvalidModel;
    return @field(value, @tagName(tag));
}

fn number(value: Value) !f64 {
    const n: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| try std.fmt.parseFloat(f64, text),
        else => return error.InvalidModel,
    };
    return if (std.math.isFinite(n)) n else error.InvalidModel;
}

fn price(value: Value) !f64 {
    const usd = try number(value);
    return if (usd >= 0) usd else error.InvalidModel;
}

fn parseModel(provider: []const u8, candidate: Value) !Model {
    if (candidate != .object) return error.InvalidModel;
    const object = candidate.object;
    const cost = try field(object, "cost", .object);
    var model: Model = .{
        .provider = provider,
        .id = try field(object, "id", .string),
        .name = try field(object, "name", .string),
        .input = try price(cost.get("input") orelse return error.InvalidModel),
        .output = try price(cost.get("output") orelse return error.InvalidModel),
    };
    if (cost.get("cache_read")) |value| model.cache_read = try price(value);
    if (object.contains("tool_call")) model.tool_call = try field(object, "tool_call", .bool);
    if (object.contains("reasoning")) model.reasoning = try field(object, "reasoning", .bool);
    if (object.contains("limit")) {
        const limit = try field(object, "limit", .object);
        if (limit.get("context")) |value| model.context = try number(value);
    }
    return model;
}

fn parseFeed(arena: std.mem.Allocator, body: []const u8) ![]Model {
    const feed = try std.json.parseFromSliceLeaky(Value, arena, body, .{ .duplicate_field_behavior = .use_last });
    if (feed != .object) return error.InvalidRegistry;
    var rows: std.ArrayList(Model) = .empty;
    var providers = feed.object.iterator();
    while (providers.next()) |provider| {
        if (provider.value_ptr.* != .object) return error.InvalidRegistry;
        const models = try field(provider.value_ptr.object, "models", .object);
        for (models.values()) |candidate| {
            const model = parseModel(provider.key_ptr.*, candidate) catch continue;
            try rows.append(arena, model);
        }
    }
    if (rows.items.len == 0) return error.NoPricedModels;
    return rows.items;
}

fn lastFetched(db: sqlite.Db, _: void) (sqlite.Error || error{NoDatabase})!?i64 {
    const stmt = try db.prepare("SELECT MAX(fetched_at) FROM model_registry");
    defer stmt.finalize();
    if (!try stmt.step() or stmt.isNull(0)) return null;
    return stmt.int(0);
}

const Replacement = struct {
    models: []const Model,
    previous: ?i64,
    fetched_at: i64,
};

fn replaceLocked(db: sqlite.Db, data: Replacement) anyerror!usize {
    if (try lastFetched(db, {}) != data.previous) {
        const stmt = try db.prepare("SELECT COUNT(*) FROM model_registry");
        defer stmt.finalize();
        if (!try stmt.step()) return error.CorruptRegistry;
        return @intCast(stmt.int(0));
    }
    const at = if (data.previous) |previous| @max(data.fetched_at, try std.math.add(i64, previous, 1)) else data.fetched_at;
    try db.exec("DELETE FROM model_registry");
    const stmt = try db.prepare(
        \\INSERT OR REPLACE INTO model_registry (provider, model_id, name, input_usd_mtok, output_usd_mtok,
        \\   cache_read_usd_mtok, context_window, tool_call, reasoning, fetched_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    );
    defer stmt.finalize();
    for (data.models) |model| {
        try stmt.bindText(1, model.provider);
        try stmt.bindText(2, model.id);
        try stmt.bindText(3, model.name);
        try stmt.bindReal(4, model.input);
        try stmt.bindReal(5, model.output);
        if (model.cache_read) |cost| try stmt.bindReal(6, cost) else try stmt.bindNull(6);
        if (model.context) |context| try stmt.bindReal(7, context) else try stmt.bindNull(7);
        try stmt.bindInt(8, @intFromBool(model.tool_call));
        try stmt.bindInt(9, @intFromBool(model.reasoning));
        try stmt.bindInt(10, at);
        _ = try stmt.step();
        try stmt.reset();
    }
    return data.models.len;
}

fn refreshFrom(app: *App, only_stale: bool, fetch: anytype) !?usize {
    if (!app.registry_refresh.tryLock()) return error.RefreshInProgress;
    defer app.registry_refresh.unlock(app.io);
    const previous = try codes.run(app, {}, lastFetched);
    if (only_stale and previous != null and ids.nowMs(app.io) -| previous.? <= daily_ms) return null;
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try fetch(a, app.io);
    const models = try parseFeed(a, body);
    return try codes.runTx(app, Replacement{ .models = models, .previous = previous, .fetched_at = ids.nowMs(app.io) }, replaceLocked);
}

pub fn refresh(call: *Call) !void {
    const Result = struct { ok: bool = false, models: usize = 0 };
    const count = refreshFrom(call.services.app, false, fetchModels) catch |err| {
        logFailure(err);
        return headers.sendJson(call.res, Result{});
    };
    try headers.sendJson(call.res, Result{ .ok = true, .models = count.? });
}

pub fn refreshLoop(app: *App) void {
    var only_stale = true;
    while (true) {
        _ = refreshFrom(app, only_stale, fetchModels) catch |err| {
            if (err == error.Canceled) return;
            logFailure(err);
        };
        app.io.sleep(.fromMilliseconds(daily_ms), .awake) catch return;
        only_stale = false;
    }
}

fn logFailure(err: anyerror) void {
    if (err == error.RefreshInProgress) return;
    std.log.warn("model registry refresh failed: {t}", .{err});
}

fn fetchModels(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    const self = try std.process.executablePathAlloc(io, a);
    return runFetchWorker(a, io, &.{ self, "__registry-fetch" }, fetch_timeout_ms);
}

fn runFetchWorker(a: std.mem.Allocator, io: std.Io, argv: []const []const u8, timeout_ms: i64) ![]const u8 {
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    const result = try std.process.run(a, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_body_bytes),
        .stderr_limit = .limited(4096),
        .timeout = timeout.toDeadline(io),
    });
    if (result.term != .exited or result.term.exited != 0) {
        for (result.stderr) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.RegistryFetchFailed;
        }
        if (result.stderr.len > 0) std.log.warn("model registry fetch worker: {s}", .{result.stderr});
        return error.RegistryFetchFailed;
    }
    return result.stdout;
}

pub fn fetchCommand(init: std.process.Init) u8 {
    _ = std.c.alarm(fetch_timeout_ms / 1000);
    const uri = comptime std.Uri.parse(models_url) catch unreachable;
    const bytes = get(init.arena.allocator(), init.io, uri, max_body_bytes) catch |err| {
        std.Io.File.stderr().writeStreamingAll(init.io, @errorName(err)) catch {};
        return 1;
    };
    std.Io.File.stdout().writeStreamingAll(init.io, bytes) catch return 1;
    return 0;
}

fn get(a: std.mem.Allocator, io: std.Io, uri: std.Uri, body_limit: usize) anyerror![]const u8 {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    var req = try client.request(.GET, uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
    });
    defer {
        if (req.connection) |connection| connection.closing = true;
        req.deinit();
    }
    try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    if (response.head.status.class() != .success) return error.BadStatus;
    if (response.head.content_encoding != .identity) return error.BadEncoding;
    if (response.head.content_length) |length| if (length > body_limit) return error.StreamTooLong;
    var transfer_buffer: [256]u8 = undefined;
    return response.reader(&transfer_buffer).allocRemaining(a, .limited(body_limit)) catch |err| switch (err) {
        error.ReadFailed => response.bodyErr() orelse error.ReadFailed,
        else => err,
    };
}

const Fixture = @import("../auth/fixture.zig").Fixture;
const testing = std.testing;
const test_feed =
    \\{"a":{"models":{
    \\  "name-key":{"id":"paid","name":"Original","cost":{"input":0.125,"output":2}},
    \\  "duplicate":{"id":"paid","name":"Paid","cost":{"input":0.25,"output":3,"cache_read":0},"limit":{"context":64000},"tool_call":true},
    \\  "no-pricing":{"id":"unpriced","name":"Unpriced"},
    \\  "negative-input":{"id":"negative-input","name":"Bad","cost":{"input":-1,"output":2}},
    \\  "negative-output":{"id":"negative-output","name":"Bad","cost":{"input":1,"output":-2}},
    \\  "negative-cache":{"id":"negative-cache","name":"Bad","cost":{"input":1,"output":2,"cache_read":-1}},
    \\  "invalid-null":{"id":"bad","name":"Bad","cost":{"input":1,"output":2,"cache_read":null}},
    \\  "invalid-number":{"id":"bad","name":"Bad","cost":{"input":"1","output":2}}
    \\}},"b":{"models":{"m":{"id":"m","name":"Free","cost":{"input":0,"output":0},"reasoning":true}}}}
;

fn fixtureFeed(_: std.mem.Allocator, _: std.Io) ![]const u8 {
    return test_feed;
}

test "model registry refresh: priced models replace prior rows and are skipped at fresh startup" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    const app = &fixture.app;
    try testing.expectEqual(@as(?usize, 3), try refreshFrom(app, true, fixtureFeed));
    const Offline = struct {
        fn fetch(_: std.mem.Allocator, _: std.Io) ![]const u8 {
            return error.Offline;
        }
    };
    try testing.expectEqual(@as(?usize, null), try refreshFrom(app, true, Offline.fetch));
    try testing.expectError(error.Offline, refreshFrom(app, false, Offline.fetch));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try codes.run(app, Args{ .arena = arena.allocator(), .provider = null }, listLocked);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("Paid", rows[0].name);
    try testing.expectEqualStrings("paid", rows[0].modelId);
    try testing.expectEqual(@as(f64, 0.25), rows[0].inputUsdMtok.value);
    try testing.expectEqual(@as(f64, 3), rows[0].outputUsdMtok.value);
    try testing.expectEqual(@as(f64, 0), rows[0].cacheReadUsdMtok.?.value);
    try testing.expectEqual(@as(?i64, 64000), rows[0].contextWindow);
    try testing.expect(rows[0].toolCall and !rows[0].reasoning);
    try testing.expect(!rows[1].toolCall and rows[1].reasoning);
    try testing.expect(rows[1].contextWindow == null and rows[1].cacheReadUsdMtok == null);
    try testing.expectEqual(rows[0].fetchedAt, rows[1].fetchedAt);
    try fixture.run("INSERT INTO model_registry VALUES ('old', 'old', 'Old', 0, 0, NULL, NULL, 0, 0, 1)");
    try fixture.run("UPDATE model_registry SET fetched_at = 1");
    try testing.expectError(error.Offline, refreshFrom(app, true, Offline.fetch));
    try testing.expectEqual(@as(?i64, 1), try lastFetched(fixture.db, {}));
    try testing.expectEqual(@as(?usize, 3), try refreshFrom(app, true, fixtureFeed));
    try testing.expect((try lastFetched(fixture.db, {})).? > 1);
    try testing.expectEqual(@as(usize, 0), (try listLocked(fixture.db, .{ .arena = arena.allocator(), .provider = "old" })).len);
}

test "model registry refresh: invalid feeds and failed inserts preserve a complete prior registry" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.run("INSERT INTO model_registry VALUES ('old', 'old', 'Old', 0, 0, NULL, NULL, 0, 0, 1)");
    const Failure = struct {
        fn noPrices(_: std.mem.Allocator, _: std.Io) ![]const u8 {
            return
            \\{"a":{"models":{"m":{"id":"m","name":"Free","cost":{"input":0,"output":0,"cache_read":-1}}}}}
            ;
        }
        fn badProvider(_: std.mem.Allocator, _: std.Io) ![]const u8 {
            return
            \\{"a":{"models":{"m":{"id":"m","name":"Paid","cost":{"input":1,"output":2}}}},"broken":{"models":[]}}
            ;
        }
        fn malformed(_: std.mem.Allocator, _: std.Io) ![]const u8 {
            return "{";
        }
    };
    try testing.expectError(error.NoPricedModels, refreshFrom(&fixture.app, false, Failure.noPrices));
    try testing.expectError(error.InvalidModel, refreshFrom(&fixture.app, false, Failure.badProvider));
    try testing.expectError(error.UnexpectedEndOfInput, refreshFrom(&fixture.app, false, Failure.malformed));
    try fixture.run(
        \\CREATE TRIGGER reject_b BEFORE INSERT ON model_registry WHEN NEW.provider = 'b'
        \\BEGIN SELECT RAISE(ABORT, 'fixture insert failure'); END
    );
    try testing.expectError(error.Constraint, refreshFrom(&fixture.app, false, fixtureFeed));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try listLocked(fixture.db, .{ .arena = arena.allocator(), .provider = null });
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("old", rows[0].provider);
    try testing.expectEqual(@as(i64, 1), rows[0].fetchedAt);
}

test "model registry refresh: a busy refresh refuses a second fetch" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    const Unreachable = struct {
        fn fetch(_: std.mem.Allocator, _: std.Io) ![]const u8 {
            return error.UnexpectedFetch;
        }
    };
    {
        try testing.expect(fixture.app.registry_refresh.tryLock());
        defer fixture.app.registry_refresh.unlock(testing.io);
        try testing.expectError(error.RefreshInProgress, refreshFrom(&fixture.app, false, Unreachable.fetch));
    }
    try testing.expectEqual(@as(?usize, 3), try refreshFrom(&fixture.app, false, fixtureFeed));
}

test "model registry refresh: a competing commit wins over an in-flight snapshot" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    const snapshot = try codes.run(&fixture.app, {}, lastFetched);
    try testing.expectEqual(@as(?usize, 3), try refreshFrom(&fixture.app, false, fixtureFeed));
    const late = Replacement{
        .models = &.{.{ .provider = "late", .id = "late", .name = "Late", .input = 1, .output = 2 }},
        .previous = snapshot,
        .fetched_at = ids.nowMs(testing.io),
    };
    try testing.expectEqual(@as(usize, 2), try codes.runTx(&fixture.app, late, replaceLocked));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rows = try listLocked(fixture.db, .{ .arena = arena.allocator(), .provider = null });
    try testing.expectEqualStrings("Paid", rows[0].name);
}

test "model registry refresh: transport limits response size and rejects redirects" {
    const Stub = @import("../guard/laya_stub.zig").Stub;
    const stub = try Stub.start(&.{
        .{ .body = "0123456789" },
        .{ .status = 302 },
        .{ .body = "{}" },
    });
    defer stub.stop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var url: [64]u8 = undefined;
    const uri = try std.Uri.parse(stub.url(&url));
    const a = arena.allocator();
    try testing.expectError(error.StreamTooLong, get(a, testing.io, uri, 5));
    try testing.expectError(error.BadStatus, get(a, testing.io, uri, 5));
    try testing.expectEqualStrings("{}", try get(a, testing.io, uri, 5));
    try testing.expectEqual(@as(u32, 3), stub.hits.load(.acquire));
}

test "model registry refresh: a stalled fetch worker is terminated at the deadline" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const start = std.Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Timeout, runFetchWorker(arena.allocator(), testing.io, &.{ "/bin/sleep", "5" }, 100));
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 2000);
}
