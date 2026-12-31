const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const Call = @import("../http/routes.zig").Call;
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const budgets = @import("../usage/budget_routes.zig");
const quota = @import("../usage/quota.zig");
const JsNum = @import("../usage/routes.zig").JsNum;
const repo = @import("dashboard_repo.zig");

const Request = struct {
    arena: std.mem.Allocator,
    now: i64,
    slug: []const u8,
    user_id: []const u8,
    raw_query: []const u8,
};

const QuotaWindow = struct {
    provider: []const u8,
    window: []const u8,
    usedPercent: ?JsNum,
    resetsAt: ?i64,
    source: []const u8,
    ts: i64,
};

const Dashboard = struct {
    members: []repo.MemberReport,
    budgets: []budgets.BudgetView,
    quota: []QuotaWindow,
    tasks: []repo.Task,
};

fn sinceTime(db: sqlite.Db, request: Request) !i64 {
    if (try query.first(request.arena, request.raw_query, "since")) |raw| {
        const value = parity.coerceNumber(raw) orelse return error.InvalidSince;
        if (value < 0 or value > 9_007_199_254_740_991 or value != @floor(value)) return error.InvalidSince;
        return @intFromFloat(value);
    }
    const stmt = try codes.prepared(db, "SELECT unixepoch(? / 1000, 'unixepoch', 'start of month') * 1000", &.{.{ .int = request.now }});
    defer stmt.finalize();
    if (!try stmt.step() or stmt.isNull(0)) return error.InvalidClock;
    return stmt.int(0);
}

fn quotaWindows(arena: std.mem.Allocator, db: sqlite.Db, now: i64) ![]QuotaWindow {
    const snapshots = try quota.latestQuota(arena, db, now);
    const windows = try arena.alloc(QuotaWindow, snapshots.len);
    for (snapshots, windows) |snapshot, *window| window.* = .{
        .provider = snapshot.provider,
        .window = snapshot.window,
        .usedPercent = if (snapshot.used_percent) |value| .{ .value = value } else null,
        .resetsAt = snapshot.resets_at,
        .source = snapshot.source,
        .ts = snapshot.ts,
    };
    return windows;
}

fn load(db: sqlite.Db, request: Request) anyerror!Dashboard {
    const arena = request.arena;
    const org = try orgs.orgBySlug(db, arena, request.slug) orelse return error.Forbidden;
    _ = try orgs.memberForUser(db, arena, org.id, request.user_id) orelse return error.Forbidden;
    const since = try sinceTime(db, request);
    const time = try repo.runTimes(db, arena, org.id, since, request.now);
    return .{
        .members = try repo.memberReports(db, arena, org.id, since, time.members),
        .budgets = try budgets.budgetViews(db, arena, org.id, request.now),
        .quota = try quotaWindows(arena, db, request.now),
        .tasks = try repo.tasks(db, arena, org.id, since, time.tasks),
    };
}

pub fn get(call: *Call) anyerror!void {
    const actor = call.actor orelse return error.Unauthorized;
    const app = call.services.app;
    const arena = call.res.arena;
    const dashboard = codes.run(app, Request{
        .arena = arena,
        .now = ids.nowMs(app.io),
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .user_id = actor.user_id,
        .raw_query = call.req.url.query,
    }, load) catch |err| switch (err) {
        error.InvalidSince => return headers.sendError(call.res, 400, "invalid since"),
        else => return err,
    };
    try headers.sendJson(call.res, dashboard);
}
