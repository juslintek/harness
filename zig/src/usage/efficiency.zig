const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const JsNum = @import("routes.zig").JsNum;

fn fixed(value: f64, comptime scale: comptime_int) JsNum {
    const scaled = @as(f128, value) * scale;
    return .{ .value = @floatCast(@round(scaled) / scale) };
}

const Metrics = struct {
    runs: i64,
    turns: i64,
    inputTokens: i64,
    outputTokens: i64,
    cacheReadTokens: i64,
    cacheWriteTokens: i64,
    reportedCostUsd: ?JsNum,
    cacheHitRate: JsNum,
    avgTokensPerRun: JsNum,
    avgTurnsPerRun: JsNum,

    fn fromRow(stmt: sqlite.Stmt) Metrics {
        const runs = stmt.real(1);
        const input = stmt.real(3);
        const cache_read = stmt.real(5);
        const denom = input + cache_read;
        return .{
            .runs = stmt.int(1),
            .turns = stmt.int(2),
            .inputTokens = stmt.int(3),
            .outputTokens = stmt.int(4),
            .cacheReadTokens = stmt.int(5),
            .cacheWriteTokens = stmt.int(6),
            .reportedCostUsd = if (stmt.isNull(7)) null else .{ .value = stmt.real(7) },
            .cacheHitRate = fixed(if (denom > 0) cache_read / denom else 0, 10000),
            .avgTokensPerRun = .{ .value = if (runs > 0) @round((input + stmt.real(4)) / runs) else 0 },
            .avgTurnsPerRun = fixed(if (runs > 0) stmt.real(2) / runs else 0, 100),
        };
    }

    fn writeFields(self: Metrics, jw: anytype) !void {
        inline for (@typeInfo(Metrics).@"struct".field_names) |name| {
            try jw.objectField(name);
            try jw.write(@field(self, name));
        }
    }
};

const Agent = struct {
    agent: []const u8,
    metrics: Metrics,

    pub fn jsonStringify(self: Agent, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("agent");
        try jw.write(self.agent);
        try self.metrics.writeFields(jw);
        try jw.endObject();
    }
};

pub const View = struct {
    since: i64,
    metrics: Metrics,
    by_agent: []const Agent,

    pub fn jsonStringify(self: View, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("since");
        try jw.write(self.since);
        try self.metrics.writeFields(jw);
        try jw.objectField("byAgent");
        try jw.write(self.by_agent);
        try jw.endObject();
    }
};

pub fn read(arena: std.mem.Allocator, db: sqlite.Db, since: i64) !View {
    const aggregate =
        \\ COUNT(DISTINCT run_id), COUNT(*),
        \\ COALESCE(SUM(gen_ai_usage_input_tokens), 0), COALESCE(SUM(gen_ai_usage_output_tokens), 0),
        \\ COALESCE(SUM(cache_read_tokens), 0), COALESCE(SUM(cache_write_tokens), 0),
        \\ CASE WHEN COUNT(reported_cost_usd) = COUNT(*) THEN SUM(reported_cost_usd) END
        \\ FROM events WHERE kind = 'usage' AND ts >= ?1
    ;
    const stmt = try db.prepare("SELECT NULL AS agent, " ++ aggregate ++
        " UNION ALL SELECT COALESCE(agent, 'unknown'), " ++ aggregate ++
        " GROUP BY COALESCE(agent, 'unknown') ORDER BY 1");
    defer stmt.finalize();
    try stmt.bindInt(1, since);
    if (!try stmt.step()) return error.MissingTotals;
    const totals = Metrics.fromRow(stmt);
    var agents: std.ArrayList(Agent) = .empty;
    while (try stmt.step()) {
        try agents.append(arena, .{
            .agent = (try stmt.textAlloc(arena, 0)).?,
            .metrics = Metrics.fromRow(stmt),
        });
    }
    return .{ .since = since, .metrics = totals, .by_agent = agents.items };
}
