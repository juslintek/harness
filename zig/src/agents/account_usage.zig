const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const budgets = @import("../usage/budget_routes.zig");
const quota = @import("../usage/quota.zig");
const JsNum = @import("../usage/routes.zig").JsNum;
const specs = @import("specs.zig");

const hour_ms = 60 * 60 * 1000;

const Totals = struct {
    inputTokens: i64 = 0,
    outputTokens: i64 = 0,
    cacheReadTokens: i64 = 0,
    cacheWriteTokens: i64 = 0,
    reasoningTokens: i64 = 0,
    reportedCostUsd: ?JsNum = null,
    estimatedCostUsd: JsNum = .{ .value = 0 },
    unpricedEvents: i64 = 0,
    events: i64 = 0,

    fn add(self: *Totals, bucket: Totals) void {
        self.inputTokens += bucket.inputTokens;
        self.outputTokens += bucket.outputTokens;
        self.cacheReadTokens += bucket.cacheReadTokens;
        self.cacheWriteTokens += bucket.cacheWriteTokens;
        self.reasoningTokens += bucket.reasoningTokens;
        self.reportedCostUsd = if (bucket.reportedCostUsd) |cost|
            if (self.events == 0) cost else if (self.reportedCostUsd) |sum| .{ .value = sum.value + cost.value } else null
        else
            null;
        self.estimatedCostUsd.value += bucket.estimatedCostUsd.value;
        self.unpricedEvents += bucket.unpricedEvents;
        self.events += bucket.events;
    }

    fn writeFields(self: Totals, writer: anytype) !void {
        inline for (@typeInfo(Totals).@"struct".field_names) |name| {
            try writer.objectField(name);
            try writer.write(@field(self, name));
        }
    }
};

const Day = struct {
    day: ?[]const u8,
    totals: Totals = .{},

    pub fn jsonStringify(self: Day, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("day");
        try writer.write(self.day);
        try self.totals.writeFields(writer);
        try writer.endObject();
    }
};

const Window = struct {
    window: []const u8,
    usedPercent: ?JsNum,
    resetsAt: ?i64,
    totals: Totals,

    pub fn jsonStringify(self: Window, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("window");
        try writer.write(self.window);
        try writer.objectField("usedPercent");
        try writer.write(self.usedPercent);
        try writer.objectField("resetsAt");
        try writer.write(self.resetsAt);
        try self.totals.writeFields(writer);
        try writer.endObject();
    }
};

const Request = struct {
    arena: std.mem.Allocator,
    runtime: []const u8,
    account_id: []const u8,
    since: f64,
    now: i64,
};

const Report = struct {
    accountId: []const u8,
    runtime: []const u8,
    totals: Totals,
    byDay: []const Day,
    windows: []const Window,
};

fn findRuntime(db: sqlite.Db, request: Request, is_default: bool) !bool {
    const stmt = try codes.prepared(db, "SELECT runtime FROM agent_accounts WHERE id = ?", &.{.{ .text = request.account_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return is_default;
    return std.mem.eql(u8, (try stmt.text(0)) orelse return error.CorruptAccount, request.runtime);
}

fn readBuckets(db: sqlite.Db, request: Request, since: f64, until: ?i64, days: ?*std.ArrayList(Day)) !Totals {
    const stmt = try db.prepare(
        \\SELECT strftime('%Y-%m-%d', ts / 1000, 'unixepoch') AS day,
        \\       agent, gen_ai_request_model AS model,
        \\       COALESCE(sum(gen_ai_usage_input_tokens), 0), COALESCE(sum(gen_ai_usage_output_tokens), 0),
        \\       COALESCE(sum(cache_read_tokens), 0), COALESCE(sum(cache_write_tokens), 0),
        \\       COALESCE(sum(reasoning_tokens), 0), sum(reported_cost_usd),
        \\       reported_cost_usd IS NOT NULL AS reported, count(*)
        \\FROM events WHERE kind = 'usage' AND COALESCE(account_id, 'default:' || agent) = ?1
        \\ AND ts >= ?2 AND (?3 IS NULL OR ts <= ?3)
        \\GROUP BY day, agent, model, reported ORDER BY day DESC, agent, model, reported
    );
    defer stmt.finalize();
    try stmt.bindText(1, request.account_id);
    try stmt.bindReal(2, since);
    if (until) |end| try stmt.bindInt(3, end) else try stmt.bindNull(3);

    var totals: Totals = .{};
    while (try stmt.step()) {
        var bucket: Totals = .{
            .inputTokens = stmt.int(3),
            .outputTokens = stmt.int(4),
            .cacheReadTokens = stmt.int(5),
            .cacheWriteTokens = stmt.int(6),
            .reasoningTokens = stmt.int(7),
            .events = stmt.int(10),
        };
        if (stmt.int(9) == 1 and !stmt.isNull(8)) {
            bucket.estimatedCostUsd.value = stmt.real(8);
            bucket.reportedCostUsd = bucket.estimatedCostUsd;
        } else if (try budgets.estimateCost(db, try stmt.text(1), try stmt.text(2), stmt.real(3), stmt.real(4), stmt.real(5))) |estimate| {
            bucket.estimatedCostUsd.value = estimate;
        } else {
            bucket.unpricedEvents = bucket.events;
        }
        totals.add(bucket);
        if (days) |list| {
            const day = try stmt.text(0);
            if (list.items.len == 0 or !std.mem.eql(u8, list.items[list.items.len - 1].day orelse "", day orelse "")) {
                try list.append(request.arena, .{ .day = if (day) |value| try request.arena.dupe(u8, value) else null });
            }
            list.items[list.items.len - 1].totals.add(bucket);
        }
    }
    return totals;
}

fn windowDuration(window: []const u8) i64 {
    const durations = std.StaticStringMap(i64).initComptime(.{
        .{ "five_hour", 5 * hour_ms },
        .{ "primary", 5 * hour_ms },
        .{ "seven_day", 7 * 24 * hour_ms },
        .{ "secondary", 7 * 24 * hour_ms },
    });
    return durations.get(window) orelse 24 * hour_ms;
}

fn readWindows(db: sqlite.Db, request: Request, is_default: bool) ![]Window {
    const stmt = try codes.prepared(db,
        \\SELECT provider, window, used_percent, resets_at, ts FROM (
        \\  SELECT provider, window, used_percent, resets_at, ts,
        \\         row_number() OVER (PARTITION BY window ORDER BY ts DESC, rowid DESC) AS rn
        \\  FROM quota_snapshots WHERE account_id = ? OR (account_id IS NULL AND provider = ?)
        \\) WHERE rn = 1 ORDER BY window
    , &.{ .{ .text = request.account_id }, .opt(if (is_default) request.runtime else null) });
    defer stmt.finalize();

    var windows: std.ArrayList(Window) = .empty;
    while (try stmt.step()) {
        const provider = (try stmt.text(0)) orelse return error.CorruptQuota;
        const window = (try stmt.textAlloc(request.arena, 1)) orelse return error.CorruptQuota;
        const used = if (stmt.isNull(2)) null else stmt.real(2);
        const reset = if (stmt.isNull(3)) null else stmt.int(3);
        const percent = quota.currentPercent(used, reset, provider, stmt.int(4), request.now);
        const end = @max(reset orelse request.now, request.now);
        const start = @max(request.since, @as(f64, @floatFromInt(end -| windowDuration(window))));
        try windows.append(request.arena, .{
            .window = window,
            .usedPercent = if (percent) |value| .{ .value = value } else null,
            .resetsAt = reset,
            .totals = try readBuckets(db, request, start, end, null),
        });
    }
    return windows.items;
}

fn readLocked(db: sqlite.Db, request: Request) !?Report {
    const default_id = try std.fmt.allocPrint(request.arena, quota.default_account_prefix ++ "{s}", .{request.runtime});
    const is_default = std.mem.eql(u8, request.account_id, default_id);
    if (!try findRuntime(db, request, is_default)) return null;

    var days: std.ArrayList(Day) = .empty;
    const totals = try readBuckets(db, request, request.since, null, &days);
    return .{
        .accountId = request.account_id,
        .runtime = request.runtime,
        .totals = totals,
        .byDay = days.items,
        .windows = try readWindows(db, request, is_default),
    };
}

pub fn get(call: *routes.Call) anyerror!void {
    const arena = call.res.arena;
    var since: f64 = 0;
    if (try query.first(arena, call.req.url.query, "since")) |text| {
        const raw = parity.jsTrim(text);
        since = parity.coerceNumber(raw) orelse return headers.sendError(call.res, 400, "invalid query");
        if (raw.len == 0 or since != @floor(since) or since < 0) return headers.sendError(call.res, 400, "invalid query");
    }
    const agents = call.services.agents orelse return routes.notImplemented(call);
    const id = try middleware.percentDecode(arena, call.req.param("id") orelse "");
    const spec = specs.find(agents.specs, id) orelse return headers.sendError(call.res, 404, "unknown agent");
    const app = call.services.app;
    const report = try codes.run(app, Request{
        .arena = arena,
        .runtime = spec.id,
        .account_id = try middleware.percentDecode(arena, call.req.param("acct") orelse ""),
        .since = since,
        .now = ids.nowMs(app.io),
    }, readLocked) orelse return headers.sendError(call.res, 404, "account not found");
    try headers.sendJson(call.res, report);
}
