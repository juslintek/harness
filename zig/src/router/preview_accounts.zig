const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const quota = @import("../usage/quota.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Policy = enum { spread, drain, expiring };

const Account = struct {
    id: []const u8,
    explicit: bool,
    headroom: ?f64,
    earliest_reset: ?i64,
    last_used: i64,
    priority: i64,
    created: i64,
};

pub const Pick = struct {
    id: ?[]const u8,
    headroom: ?f64,
    last_used: i64,
};

const Usage = struct { live: i64 = 0, last_used: i64 = 0 };

pub const Context = struct {
    usage: std.StringHashMapUnmanaged(Usage),
    quotas: []quota.QuotaView,
    now: i64,

    pub fn load(db: sqlite.Db, arena: Allocator, now: i64) !Context {
        return loadExcluding(db, arena, now, null);
    }

    pub fn loadExcluding(db: sqlite.Db, arena: Allocator, now: i64, run_id: ?[]const u8) !Context {
        const stmt = try codes.prepared(db,
            \\SELECT COALESCE(account_id, 'default:' || agent_id) AS account,
            \\  SUM(state IN ('queued', 'starting', 'running') AND (?1 IS NULL OR id IS NOT ?1)), MAX(created_at)
            \\FROM runs GROUP BY account
        , &.{codes.Param.opt(run_id)});
        defer stmt.finalize();
        var usage: std.StringHashMapUnmanaged(Usage) = .empty;
        while (try stmt.step()) {
            const id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptAccount;
            try usage.put(arena, id, .{ .live = stmt.int(1), .last_used = stmt.int(2) });
        }
        return .{ .usage = usage, .quotas = try quota.latestQuota(arena, db, now), .now = now };
    }
};

fn before(a: Account, b: Account, policy: Policy) bool {
    if (policy == .drain) {
        if (a.priority != b.priority) return a.priority < b.priority;
        if (a.created != b.created) return a.created < b.created;
    } else {
        if (policy == .expiring and a.earliest_reset != b.earliest_reset)
            return if (a.earliest_reset) |a_reset| b.earliest_reset == null or a_reset < b.earliest_reset.? else false;
        const a_headroom = a.headroom orelse 0.5;
        const b_headroom = b.headroom orelse 0.5;
        if (a_headroom != b_headroom) return a_headroom > b_headroom;
        if (a.last_used != b.last_used) return a.last_used < b.last_used;
    }
    return std.mem.order(u8, a.id, b.id) == .lt;
}

pub fn pick(db: sqlite.Db, arena: Allocator, runtime: []const u8, pinned: ?[]const u8, policy: Policy, ctx: Context) !?Pick {
    const default_id = try std.fmt.allocPrint(arena, "default:{s}", .{runtime});
    const stmt = try codes.prepared(db,
        \\WITH pool AS (
        \\  SELECT id, state, max_concurrent, priority, created_at, exhausted_until, 1 AS explicit
        \\  FROM agent_accounts WHERE runtime = ?1
        \\  UNION ALL
        \\  SELECT ?2, 'unknown', CASE ?1 WHEN 'codex' THEN 1 ELSE 2 END, 0, 0, NULL, 0
        \\  WHERE NOT EXISTS (SELECT 1 FROM agent_accounts WHERE runtime = ?1)
        \\)
        \\SELECT id, explicit, priority, created_at, max_concurrent
        \\FROM pool WHERE (?3 IS NULL OR id = ?3) AND state IN ('active', 'unknown')
        \\  AND (exhausted_until IS NULL OR exhausted_until <= ?4)
    , &.{ .{ .text = runtime }, .{ .text = default_id }, codes.Param.opt(pinned), .{ .int = ctx.now } });
    defer stmt.finalize();
    const has_quota = eql(u8, runtime, "claude") or eql(u8, runtime, "codex") or eql(u8, runtime, "agy");
    var chosen: ?Account = null;
    var spread: ?Account = null;
    while (try stmt.step()) {
        const id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptAccount;
        const usage = ctx.usage.get(id) orelse Usage{};
        if (usage.live >= stmt.int(4)) continue;
        var tightest: ?f64 = null;
        var first_reset: ?i64 = null;
        if (has_quota) for (ctx.quotas) |view| {
            const used = view.used_percent orelse continue;
            if (!eql(u8, view.provider, runtime) or !eql(u8, view.account_id, id)) continue;
            if (view.resets_at) |reset| {
                if (reset <= ctx.now) continue;
                first_reset = @min(first_reset orelse reset, reset);
            }
            tightest = @max(tightest orelse used, used);
        };
        if ((tightest orelse 0) >= 100) continue;
        const candidate: Account = .{
            .id = id,
            .explicit = stmt.int(1) != 0,
            .headroom = if (tightest) |used| 1 - used / 100 else null,
            .earliest_reset = first_reset,
            .last_used = usage.last_used,
            .priority = stmt.int(2),
            .created = stmt.int(3),
        };
        if (chosen == null or before(candidate, chosen.?, policy)) chosen = candidate;
        if (spread == null or before(candidate, spread.?, .spread)) spread = candidate;
    }
    const selected = chosen orelse return null;
    return .{
        .id = if (selected.explicit) selected.id else null,
        .headroom = spread.?.headroom,
        .last_used = selected.last_used,
    };
}
