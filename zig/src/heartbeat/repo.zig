const std = @import("std");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");

pub const Reason = enum { assignment, comment, mention, laya_mention };
pub const Status = enum { pending, skipped };

pub const NewWake = struct {
    member_id: []const u8,
    reason: Reason,
    task_id: ?[]const u8 = null,
    channel_id: ?[]const u8 = null,
    message_id: ?[]const u8 = null,
    caused_by: ?[]const u8 = null,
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
    const stmt = try db.prepare("INSERT INTO wakeups (id, member_id, reason, task_id, channel_id, message_id, detail, caused_by, status, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)");
    defer stmt.finalize();
    try stmt.bindText(1, &id);
    try stmt.bindText(2, wake.member_id);
    try stmt.bindText(3, @tagName(wake.reason));
    if (wake.task_id) |task_id| try stmt.bindText(4, task_id) else try stmt.bindNull(4);
    if (wake.channel_id) |channel_id| try stmt.bindText(5, channel_id) else try stmt.bindNull(5);
    if (wake.message_id) |message_id| try stmt.bindText(6, message_id) else try stmt.bindNull(6);
    if (wake.detail) |json| try stmt.bindText(7, json) else try stmt.bindNull(7);
    if (wake.caused_by) |caused_by| try stmt.bindText(8, caused_by) else try stmt.bindNull(8);
    try stmt.bindText(9, @tagName(wake.status));
    try stmt.bindInt(10, wake.now);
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

test "wake repository stores chat mentions and nullable references" {
    const fixture_mod = @import("../auth/fixture.zig");
    const testing = std.testing;
    const fixture = try fixture_mod.Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES ('agent', 'org', 'agent', 'fixture', 'agent', 'Agent', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project', 'org', 'P', 'Project', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES ('task', 'org', 'project', 1, 'Task', '', 'todo', 1, 'human', 1, 1);
        \\INSERT INTO channels (id, org_id, kind, name, created_at) VALUES ('channel', 'org', 'org', 'general', 1);
        \\INSERT INTO messages (id, channel_id, body, created_at) VALUES ('message', 'channel', 'hello', 1);
    );

    try insertWake(fixture.db, testing.io, .{
        .member_id = "agent",
        .reason = .mention,
        .channel_id = "channel",
        .message_id = "message",
        .detail = "{\"excerpt\":\"mention\"}",
        .status = .pending,
        .now = 300,
    });
    try insertWake(fixture.db, testing.io, .{
        .member_id = "agent",
        .reason = .laya_mention,
        .channel_id = "channel",
        .message_id = "message",
        .detail = "{\"chitchat\":\"hello\"}",
        .status = .skipped,
        .now = 301,
    });

    const stmt = try fixture.db.prepare("SELECT id, member_id, reason, task_id, channel_id, message_id, detail, caused_by, status, run_id, created_at, started_at, ended_at FROM wakeups ORDER BY created_at");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expect((try stmt.text(0) orelse return error.TestUnexpectedResult).len > 0);
    try testing.expectEqualStrings("agent", try stmt.text(1) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("mention", try stmt.text(2) orelse return error.TestUnexpectedResult);
    try testing.expect(stmt.isNull(3));
    try testing.expectEqualStrings("channel", try stmt.text(4) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("message", try stmt.text(5) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("{\"excerpt\":\"mention\"}", try stmt.text(6) orelse return error.TestUnexpectedResult);
    try testing.expect(stmt.isNull(7));
    try testing.expectEqualStrings("pending", try stmt.text(8) orelse return error.TestUnexpectedResult);
    try testing.expect(stmt.isNull(9));
    try testing.expectEqual(@as(i64, 300), stmt.int(10));
    try testing.expect(stmt.isNull(11) and stmt.isNull(12));
    try testing.expect(try stmt.step());
    try testing.expect((try stmt.text(0) orelse return error.TestUnexpectedResult).len > 0);
    try testing.expectEqualStrings("agent", try stmt.text(1) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("laya_mention", try stmt.text(2) orelse return error.TestUnexpectedResult);
    try testing.expect(stmt.isNull(3));
    try testing.expectEqualStrings("channel", try stmt.text(4) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("message", try stmt.text(5) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("{\"chitchat\":\"hello\"}", try stmt.text(6) orelse return error.TestUnexpectedResult);
    try testing.expect(stmt.isNull(7));
    try testing.expectEqualStrings("skipped", try stmt.text(8) orelse return error.TestUnexpectedResult);
    try testing.expect(stmt.isNull(9));
    try testing.expectEqual(@as(i64, 301), stmt.int(10));
    try testing.expect(stmt.isNull(11) and stmt.isNull(12));
    try testing.expect(!try stmt.step());

    try insertWake(fixture.db, testing.io, .{
        .member_id = "agent",
        .reason = .assignment,
        .task_id = "task",
        .channel_id = "channel",
        .message_id = "message",
        .caused_by = "agent",
        .detail = null,
        .status = .pending,
        .now = 302,
    });
    try fixture.db.exec("DELETE FROM tasks WHERE id = 'task'; DELETE FROM channels WHERE id = 'channel'");
    const references = try fixture.db.prepare("SELECT task_id, channel_id, message_id, caused_by FROM wakeups WHERE created_at = 302");
    defer references.finalize();
    try testing.expect(try references.step());
    try testing.expect(references.isNull(0) and references.isNull(1));
    try testing.expectEqualStrings("message", try references.text(2) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("agent", try references.text(3) orelse return error.TestUnexpectedResult);
    try testing.expect(!try references.step());

    try testing.expectError(error.Constraint, insertWake(fixture.db, testing.io, .{
        .member_id = "missing-member",
        .reason = .mention,
        .channel_id = "missing-channel",
        .message_id = "missing-message",
        .detail = null,
        .status = .pending,
        .now = 303,
    }));
    const count = try fixture.db.prepare("SELECT COUNT(*) FROM wakeups");
    defer count.finalize();
    try testing.expect(try count.step());
    try testing.expectEqual(@as(i64, 3), count.int(0));
}
