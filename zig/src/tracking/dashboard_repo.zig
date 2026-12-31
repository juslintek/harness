const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const budgets = @import("../usage/budget_routes.zig");
const JsNum = @import("../usage/routes.zig").JsNum;

const Allocator = std.mem.Allocator;
const MemberTimes = std.StringHashMapUnmanaged(Time);
const TaskTimes = std.StringHashMapUnmanaged(i64);

const Time = struct { wall: i64 = 0, waiting: i64 = 0 };
const RunTimes = struct { members: MemberTimes = .empty, tasks: TaskTimes = .empty };
const Tool = struct { name: []const u8, count: i64 };

pub const MemberReport = struct {
    memberId: []const u8,
    handle: []const u8,
    runs: i64 = 0,
    completed: i64 = 0,
    inputTokens: i64 = 0,
    outputTokens: i64 = 0,
    cacheReadTokens: i64 = 0,
    costUsd: JsNum = .{ .value = 0 },
    costEstimated: bool = false,
    unpricedEvents: i64 = 0,
    wallMs: i64,
    waitingMs: i64,
    activeMs: i64,
    plannerMinutes: i64 = 0,
    reviewerMinutes: i64 = 0,
    tasksDone: i64 = 0,
    tools: []Tool,
    stack: [][]const u8,
};

pub const Task = struct {
    number: i64,
    title: []const u8,
    status: []const u8,
    assignee: ?[]const u8,
    plannerMinutes: ?i64,
    reviewerMinutes: ?i64,
    agentActiveMinutes: i64,
};

pub fn runTimes(db: sqlite.Db, arena: Allocator, org_id: []const u8, since: i64, now: i64) !RunTimes {
    const stmt = try codes.prepared(db,
        \\SELECT r.member_id, r.task_id, COALESCE(r.ended_at, ?1) - r.started_at AS wall,
        \\  (SELECT COALESCE(sum(MAX(0, COALESCE(a.decided_at, MIN(?1, COALESCE(r.ended_at, ?1))) - a.created_at)), 0)
        \\   FROM approvals a WHERE a.run_id = r.id) AS waiting
        \\FROM runs r JOIN members m ON m.id = r.member_id
        \\WHERE m.org_id = ?2 AND r.started_at >= ?3
    , &.{ .{ .int = now }, .{ .text = org_id }, .{ .int = since } });
    defer stmt.finalize();
    var times: RunTimes = .{};
    while (try stmt.step()) {
        const wall = stmt.int(2);
        const waiting = @min(wall, stmt.int(3));
        const member_id = try stmt.text(0) orelse return error.CorruptRow;
        const member = try times.members.getOrPut(arena, member_id);
        if (!member.found_existing) {
            member.key_ptr.* = try arena.dupe(u8, member_id);
            member.value_ptr.* = .{};
        }
        member.value_ptr.wall += wall;
        member.value_ptr.waiting += waiting;
        if (try stmt.text(1)) |task_id| {
            const task = try times.tasks.getOrPut(arena, task_id);
            if (!task.found_existing) {
                task.key_ptr.* = try arena.dupe(u8, task_id);
                task.value_ptr.* = 0;
            }
            task.value_ptr.* += wall - waiting;
        }
    }
    return times;
}

fn latestMinutes(comptime kind: []const u8) []const u8 {
    return "(SELECT e.minutes FROM task_estimates e WHERE e.task_id = t.id AND e.kind = '" ++ kind ++
        "' ORDER BY e.created_at DESC, e.rowid DESC LIMIT 1)";
}

const planner_minutes = latestMinutes("planner");
const reviewer_minutes = latestMinutes("reviewer");

pub fn tasks(db: sqlite.Db, arena: Allocator, org_id: []const u8, since: i64, times: TaskTimes) ![]Task {
    const stmt = try codes.prepared(db,
        \\SELECT t.id, t.number, t.title, t.status, m.handle,
    ++ " " ++ planner_minutes ++ ", " ++ reviewer_minutes ++
        \\
        \\FROM tasks t LEFT JOIN members m ON m.id = t.assignee_id
        \\WHERE t.org_id = ? AND t.updated_at >= ?
        \\ORDER BY t.updated_at DESC, t.number DESC LIMIT 100
    , &.{ .{ .text = org_id }, .{ .int = since } });
    defer stmt.finalize();
    var result: std.ArrayList(Task) = .empty;
    while (try stmt.step()) {
        const task_id = try stmt.text(0) orelse return error.CorruptRow;
        const active_ms = times.get(task_id) orelse 0;
        try result.append(arena, .{
            .number = stmt.int(1),
            .title = try stmt.textAlloc(arena, 2) orelse return error.CorruptRow,
            .status = try stmt.textAlloc(arena, 3) orelse return error.CorruptRow,
            .assignee = try stmt.textAlloc(arena, 4),
            .plannerMinutes = if (stmt.isNull(5)) null else stmt.int(5),
            .reviewerMinutes = if (stmt.isNull(6)) null else stmt.int(6),
            .agentActiveMinutes = @divFloor(active_ms + 30_000, 60_000),
        });
    }
    return result.items;
}

const ReportArgs = struct {
    arena: Allocator,
    db: sqlite.Db,
    member_id: []const u8,
    org_id: []const u8,
    since: i64,

    fn prepare(args: ReportArgs, sql: []const u8) !sqlite.Stmt {
        return codes.prepared(args.db, sql, &.{ .{ .text = args.member_id }, .{ .int = args.since } });
    }
};

fn readCounts(args: ReportArgs, report: *MemberReport) !void {
    const runs = try args.prepare(
        \\SELECT count(*), count(*) FILTER (WHERE state = 'completed')
        \\FROM runs WHERE member_id = ?1 AND started_at >= ?2
    );
    defer runs.finalize();
    if (!try runs.step()) return error.CorruptRow;
    report.runs = runs.int(0);
    report.completed = runs.int(1);

    const finished = try codes.prepared(args.db, "SELECT count(*), COALESCE(sum(" ++ planner_minutes ++
        "), 0), COALESCE(sum(" ++ reviewer_minutes ++ "), 0)" ++
        \\
        \\FROM tasks t JOIN projects p ON p.id = t.project_id
        \\WHERE t.assignee_id = ?1 AND t.updated_at >= ?2 AND t.status = 'done'
        \\  AND (p.org_id = ?3 OR EXISTS (
        \\    SELECT 1 FROM grants g WHERE g.project_id = p.id AND g.org_id = ?3
        \\  ))
    , &.{ .{ .text = args.member_id }, .{ .int = args.since }, .{ .text = args.org_id } });
    defer finished.finalize();
    if (!try finished.step()) return error.CorruptRow;
    report.tasksDone = finished.int(0);
    report.plannerMinutes = finished.int(1);
    report.reviewerMinutes = finished.int(2);
}

fn readUsage(args: ReportArgs, report: *MemberReport) !void {
    const stmt = try args.prepare(
        \\SELECT e.agent, e.gen_ai_request_model, COALESCE(e.gen_ai_usage_input_tokens, 0),
        \\  COALESCE(e.gen_ai_usage_output_tokens, 0), COALESCE(e.cache_read_tokens, 0), e.reported_cost_usd
        \\FROM events e JOIN runs r ON r.id = e.run_id
        \\WHERE e.kind = 'usage' AND r.member_id = ?1 AND r.started_at >= ?2
    );
    defer stmt.finalize();
    while (try stmt.step()) {
        report.inputTokens += stmt.int(2);
        report.outputTokens += stmt.int(3);
        report.cacheReadTokens += stmt.int(4);
        if (!stmt.isNull(5)) {
            report.costUsd.value += stmt.real(5);
        } else if (try budgets.estimateCost(args.db, try stmt.text(0), try stmt.text(1), stmt.real(2), stmt.real(3), stmt.real(4))) |cost| {
            report.costUsd.value += cost;
            report.costEstimated = true;
        } else {
            report.unpricedEvents += 1;
        }
    }
}

fn toolsOf(args: ReportArgs) ![]Tool {
    const stmt = try args.prepare(
        \\SELECT e.gen_ai_tool_name AS name, count(*) AS calls
        \\FROM events e JOIN runs r ON r.id = e.run_id
        \\WHERE e.kind = 'tool_call' AND e.gen_ai_tool_name IS NOT NULL AND r.member_id = ?1 AND r.started_at >= ?2
        \\GROUP BY name ORDER BY calls DESC, name LIMIT 5
    );
    defer stmt.finalize();
    var result: std.ArrayList(Tool) = .empty;
    while (try stmt.step()) try result.append(args.arena, .{
        .name = try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow,
        .count = stmt.int(1),
    });
    return result.items;
}

fn stackOf(args: ReportArgs) ![][]const u8 {
    const stmt = try args.prepare(
        \\SELECT DISTINCT s.item FROM run_stack s JOIN runs r ON r.id = s.run_id
        \\WHERE r.member_id = ?1 AND r.started_at >= ?2 ORDER BY s.item
    );
    defer stmt.finalize();
    var result: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) try result.append(args.arena, try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow);
    return result.items;
}

pub fn memberReports(db: sqlite.Db, arena: Allocator, org_id: []const u8, since: i64, times: MemberTimes) ![]MemberReport {
    const stmt = try codes.prepared(db, "SELECT id, handle FROM members WHERE org_id = ? ORDER BY handle", &.{.{ .text = org_id }});
    defer stmt.finalize();
    var result: std.ArrayList(MemberReport) = .empty;
    while (try stmt.step()) {
        const member_id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow;
        const time = times.get(member_id) orelse Time{};
        const args: ReportArgs = .{ .arena = arena, .db = db, .member_id = member_id, .org_id = org_id, .since = since };
        var report: MemberReport = .{
            .memberId = member_id,
            .handle = try stmt.textAlloc(arena, 1) orelse return error.CorruptRow,
            .wallMs = time.wall,
            .waitingMs = time.waiting,
            .activeMs = time.wall - time.waiting,
            .tools = try toolsOf(args),
            .stack = try stackOf(args),
        };
        try readCounts(args, &report);
        try readUsage(args, &report);
        try result.append(arena, report);
    }
    return result.items;
}
