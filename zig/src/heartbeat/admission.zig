const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const access = @import("../orgs/access.zig");
const policies = @import("../policies/resolve.zig");
const budgets = @import("../usage/budget_routes.zig");

const Allocator = std.mem.Allocator;

pub const Scope = struct { member_id: []const u8, project_id: []const u8 };

pub const Work = struct {
    member_id: []const u8,
    org_id: []const u8,
    project_id: []const u8,
    task_id: []const u8,
    manual: bool,
};

pub fn pending(db: sqlite.Db, arena: Allocator, wake_id: []const u8, source: []const u8, agent_id: []const u8, now: i64, scope: ?Scope) !Work {
    return validate(db, arena, wake_id, null, source, agent_id, now, scope);
}

pub fn started(db: sqlite.Db, arena: Allocator, wake_id: []const u8, run_id: []const u8, source: []const u8, agent_id: []const u8, now: i64, scope: ?Scope) !Work {
    return validate(db, arena, wake_id, run_id, source, agent_id, now, scope);
}

fn validate(db: sqlite.Db, arena: Allocator, wake_id: []const u8, run_id: ?[]const u8, source: []const u8, agent_id: []const u8, now: i64, scope: ?Scope) !Work {
    if (try codes.exists(db, "SELECT 1 FROM instance_flags WHERE key = 'halted' AND value = '1'", &.{})) return error.WakeUnavailable;
    const stmt = try codes.prepared(db,
        \\SELECT m.id, m.org_id, p.id, t.id, w.reason = 'run_now'
        \\FROM wakeups w
        \\JOIN members m ON m.id = w.member_id
        \\JOIN tasks t ON t.id = w.task_id
        \\JOIN projects p ON p.id = t.project_id AND p.org_id = t.org_id
        \\WHERE w.id = ?1 AND (
        \\  (w.reason = 'assignment' AND w.assignment_current = 1 AND t.assignee_id = m.id
        \\    AND t.status NOT IN ('done', 'cancelled'))
        \\  OR (w.reason = 'run_now' AND m.id = ?6 AND p.id = ?7)
        \\) AND
        \\      ((?5 IS NULL AND w.status = 'pending' AND (w.not_before IS NULL OR w.not_before <= ?4))
        \\       OR (w.status = 'started' AND w.run_id = ?5
        \\           AND EXISTS (SELECT 1 FROM runs own WHERE own.id = ?5 AND own.ended_at IS NULL)))
        \\  AND m.kind = 'agent' AND m.paused = 0 AND m.role <> 'viewer' AND m.agent_id = ?3
        \\  AND p.repo = ?2 AND COALESCE(p.home_instance, '') = ''
        \\  AND NOT EXISTS (
        \\    SELECT 1 FROM wakeups x
        \\    WHERE x.id <> w.id AND x.status = 'started'
        \\      AND (x.member_id = m.id OR (x.reason IN ('assignment', 'run_now') AND x.task_id = t.id))
        \\  )
        \\  AND NOT EXISTS (
        \\    SELECT 1 FROM runs active
        \\    WHERE active.task_id = t.id AND active.ended_at IS NULL AND (?5 IS NULL OR active.id <> ?5)
        \\  )
    , &.{
        .{ .text = wake_id },
        .{ .text = source },
        .{ .text = agent_id },
        .{ .int = now },
        codes.Param.opt(run_id),
        codes.Param.opt(if (scope) |s| s.member_id else null),
        codes.Param.opt(if (scope) |s| s.project_id else null),
    });
    defer stmt.finalize();
    if (!try stmt.step()) return error.WakeUnavailable;
    const work: Work = .{
        .member_id = try stmt.textAlloc(arena, 0) orelse return error.WakeUnavailable,
        .org_id = try stmt.textAlloc(arena, 1) orelse return error.WakeUnavailable,
        .project_id = try stmt.textAlloc(arena, 2) orelse return error.WakeUnavailable,
        .task_id = try stmt.textAlloc(arena, 3) orelse return error.WakeUnavailable,
        .manual = stmt.int(4) != 0,
    };
    const permission = try access.projectAccess(db, arena, .{ .member = work.member_id }, work.project_id);
    if (permission != .write and permission != .admin) return if (work.manual) error.WakeNoAccess else error.WakeUnavailable;
    const cap = try policies.maxRunsPerHour(db, arena, work.member_id);
    if (try spentRunSlots(db, work.member_id, now, run_id) >= cap) return error.WakeUnavailable;
    var cache: budgets.BudgetStateCache = .empty;
    defer cache.deinit(arena);
    if (try budgets.memberBudgetState(db, arena, now, work.org_id, work.member_id, &cache) == .paused) return error.WakeUnavailable;
    return work;
}

pub fn skipPendingManual(db: sqlite.Db, wake_id: []const u8, now: i64) !void {
    const stmt = try codes.prepared(db,
        \\UPDATE wakeups SET status = 'skipped', ended_at = ?2, not_before = NULL,
        \\    detail = json_patch(COALESCE(detail, '{}'), '{"reason":"no_access"}')
        \\WHERE id = ?1 AND reason = 'run_now' AND status = 'pending' AND run_id IS NULL
    , &.{ .{ .text = wake_id }, .{ .int = now } });
    defer stmt.finalize();
    _ = try stmt.step();
}

pub fn manualPrompt(db: sqlite.Db, arena: Allocator, task_id: []const u8) ![]const u8 {
    const stmt = try codes.prepared(db,
        \\SELECT t.number, p.key, t.title, t.status, t.description
        \\FROM tasks t JOIN projects p ON p.id = t.project_id WHERE t.id = ?
    , &.{.{ .text = task_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return error.WakeUnavailable;
    return std.fmt.allocPrint(arena, "Manual wake (run_now) for {s}-{d}: {s}\nTask ID: {s}\nStatus: {s}\n\n{s}\n\nReview the read-only checkout and report the result.", .{
        (try stmt.text(1)).?, stmt.int(0), (try stmt.text(2)).?, task_id, (try stmt.text(3)).?, (try stmt.text(4)).?,
    });
}

fn spentRunSlots(db: sqlite.Db, member_id: []const u8, now: i64, run_id: ?[]const u8) !i64 {
    const stmt = try codes.prepared(db,
        \\SELECT COUNT(DISTINCT run_id)
        \\FROM wakeups WHERE member_id = ?1 AND started_at > ?2 AND (?3 IS NULL OR run_id <> ?3)
    , &.{
        .{ .text = member_id },
        .{ .int = now - 60 * 60 * 1000 },
        codes.Param.opt(run_id),
    });
    defer stmt.finalize();
    if (!try stmt.step()) return error.WakeUnavailable;
    return stmt.int(0);
}

test "wake admission rechecks dues, grants, assignment, budget, cap and launch linkage" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('home', 'home', 'Home', 1), ('shared', 'shared', 'Shared', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('a', 'home', 'agent', 'codex', 'a', 'A', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, repo, created_at)
        \\VALUES ('project', 'shared', 'P', 'Project', '/ready', 1);
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
        \\VALUES ('grant', 'project', 'home', 'write', 'a', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, created_by, created_at, updated_at)
        \\VALUES ('task', 'shared', 'project', 1, 'Work', 'todo', 1, 'a', 'a', 1, 1);
        \\INSERT INTO wakeups (id, member_id, reason, task_id, status, created_at, not_before)
        \\VALUES ('old', 'a', 'assignment', 'task', 'pending', 1, 10),
        \\       ('wake', 'a', 'assignment', 'task', 'pending', 1, 10);
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
        \\VALUES ('cap', 'agent', 'a', 'heartbeat.maxRunsPerHour', '1', 'a', 1);
    );
    const db = fixture.db;
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "old", "/ready", "codex", 10, null));
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "wake", "/ready", "codex", 9, null));
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "wake", "/wrong", "codex", 10, null));
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "wake", "/ready", "claude", 10, null));
    try testing.expectEqualStrings("home", (try pending(db, arena, "wake", "/ready", "codex", 10, null)).org_id);
    try fixture.run("UPDATE tasks SET title = 'Edited', assignee_id = 'a' WHERE id = 'task'");
    try testing.expectEqualStrings("task", (try pending(db, arena, "wake", "/ready", "codex", 10, null)).task_id);
    try fixture.run(
        \\INSERT INTO runs (id, repo, agent_id, prompt, state, created_at)
        \\VALUES ('run', '/ready', 'codex', '', 'running', 11);
        \\UPDATE wakeups SET status = 'started', run_id = 'run', started_at = 11 WHERE id = 'wake';
    );
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "other", "/ready", "codex", 12, null));
    try testing.expectEqualStrings("task", (try started(db, arena, "wake", "run", "/ready", "codex", 12, null)).task_id);
    try fixture.run("UPDATE grants SET permission = 'read'");
    try testing.expectError(error.WakeUnavailable, started(db, arena, "wake", "run", "/ready", "codex", 12, null));
    try fixture.run("UPDATE grants SET permission = 'write'; INSERT INTO instance_flags (key, value) VALUES ('halted', '1')");
    try testing.expectError(error.WakeUnavailable, started(db, arena, "wake", "run", "/ready", "codex", 12, null));
    try fixture.run(
        \\DELETE FROM instance_flags WHERE key = 'halted';
        \\UPDATE runs SET member_id = 'a' WHERE id = 'run';
        \\INSERT INTO budgets (id, org_id, scope_kind, scope_id, monthly_usd, created_by, updated_at)
        \\VALUES ('budget', 'home', 'org', 'home', 1, 'a', 12);
        \\INSERT INTO events (id, ts, kind, run_id, reported_cost_usd) VALUES ('usage', 12, 'usage', 'run', 1);
    );
    try testing.expectError(error.WakeUnavailable, started(db, arena, "wake", "run", "/ready", "codex", 12, null));
    try fixture.run("DELETE FROM budgets WHERE id = 'budget'; UPDATE tasks SET assignee_id = NULL; UPDATE tasks SET assignee_id = 'a'");
    try testing.expectError(error.WakeUnavailable, started(db, arena, "wake", "run", "/ready", "codex", 12, null));
    try fixture.run("INSERT INTO wakeups (id, member_id, reason, task_id, status, created_at) VALUES ('other', 'a', 'assignment', 'task', 'pending', 12)");
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "other", "/ready", "codex", 12, null));
    try fixture.run("UPDATE runs SET ended_at = 13 WHERE id = 'run'");
    try testing.expectError(error.WakeUnavailable, started(db, arena, "wake", "run", "/ready", "codex", 13, null));
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "other", "/ready", "codex", 13, null));
    try testing.expectError(error.WakeUnavailable, pending(db, arena, "other", "/ready", "codex", 3_600_012, null));
    try fixture.run("UPDATE wakeups SET status = 'done' WHERE id = 'wake'");
    try testing.expectEqualStrings("project", (try pending(db, arena, "other", "/ready", "codex", 3_600_012, null)).project_id);
}

test {
    _ = @import("dispatch.zig");
}
