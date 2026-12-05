const std = @import("std");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");

pub const Reason = enum { assignment, comment };
pub const Status = enum { pending, skipped };

pub const NewWake = struct {
    member_id: []const u8,
    reason: Reason,
    task_id: []const u8,
    caused_by: []const u8,
    detail: ?[]const u8,
    status: Status,
    now: i64,
};

pub fn startedRunsSince(db: sqlite.Db, member_id: []const u8, since: i64) !i64 {
    const stmt = try db.prepare("SELECT COUNT(DISTINCT run_id) FROM wakeups WHERE member_id = ? AND started_at > ?");
    defer stmt.finalize();
    try stmt.bindText(1, member_id);
    try stmt.bindInt(2, since);
    if (!try stmt.step()) return error.CorruptRow;
    return stmt.int(0);
}

pub fn insertWake(db: sqlite.Db, io: std.Io, wake: NewWake) !void {
    const id = ids.uuidV7(io);
    const stmt = try db.prepare("INSERT INTO wakeups (id, member_id, reason, task_id, detail, caused_by, status, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)");
    defer stmt.finalize();
    try stmt.bindText(1, &id);
    try stmt.bindText(2, wake.member_id);
    try stmt.bindText(3, @tagName(wake.reason));
    try stmt.bindText(4, wake.task_id);
    if (wake.detail) |json| try stmt.bindText(5, json) else try stmt.bindNull(5);
    try stmt.bindText(6, wake.caused_by);
    try stmt.bindText(7, @tagName(wake.status));
    try stmt.bindInt(8, wake.now);
    _ = try stmt.step();
}

test "wake repository counts started run IDs and leaves new timestamps null" {
    const fixture_mod = @import("../auth/fixture.zig");
    const testing = std.testing;
    const fixture = try fixture_mod.Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES ('agent', 'org', 'agent', 'fixture', 'agent', 'Agent', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project', 'org', 'P', 'Project', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES ('task', 'org', 'project', 1, 'Task', '', 'todo', 1, 'human', 1, 1);
        \\INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES
        \\('boundary', 'agent', 'assignment', 'started', 'r0', 1000, 100),
        \\('inside-a', 'agent', 'assignment', 'done', 'r1', 1, 101),
        \\('inside-b', 'agent', 'assignment', 'failed', 'r1', 2, 150),
        \\('no-run', 'agent', 'assignment', 'skipped', NULL, 3, 200);
    );
    try testing.expectEqual(@as(i64, 1), try startedRunsSince(fixture.db, "agent", 100));
    try insertWake(fixture.db, testing.io, .{
        .member_id = "agent",
        .reason = .assignment,
        .task_id = "task",
        .caused_by = "human",
        .detail = null,
        .status = .pending,
        .now = 300,
    });
    const stmt = try fixture.db.prepare("SELECT status, created_at, started_at, ended_at FROM wakeups WHERE task_id = 'task'");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("pending", try stmt.text(0) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(@as(i64, 300), stmt.int(1));
    try testing.expect(stmt.isNull(2) and stmt.isNull(3));
}
