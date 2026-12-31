const std = @import("std");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const access = @import("../orgs/access.zig");
const board = @import("../board/repo.zig");
const chat = @import("../chat/repo.zig");
const json_helpers = @import("../json.zig");
const parity = @import("../parity.zig");
const Allocator = std.mem.Allocator;

pub const Reason = enum { assignment, comment, mention, laya_mention, subtask, retro, run_now, hire_review, hire_decision, onboarding, approval_resolved, policy_review, lesson_review };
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
    try insertWakeWithId(db, &id, wake);
}

pub fn insertWakeWithId(db: sqlite.Db, id: []const u8, wake: NewWake) !void {
    const stmt = try db.prepare("INSERT INTO wakeups (id, member_id, reason, task_id, channel_id, message_id, detail, caused_by, status, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)");
    defer stmt.finalize();
    try stmt.bindText(1, id);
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

pub fn settleRunWakes(db: sqlite.Db, run_id: []const u8, state: []const u8, reason: ?[]const u8, now: i64) !void {
    const stmt = try db.prepare(
        \\WITH incomplete_wake AS (
        \\  SELECT w.id, CASE w.reason WHEN 'hire_decision' THEN 'decision_missing' ELSE 'review_missing' END AS reason
        \\  FROM runs r
        \\  JOIN wakeups w ON w.id = r.batch_id AND w.run_id = r.id AND w.member_id = r.member_id
        \\  JOIN members m ON m.id = w.member_id AND m.org_id = r.org_id
        \\  WHERE r.id = ?1 AND ?2 = 'completed' AND (
        \\    (w.reason = 'hire_decision' AND EXISTS (SELECT 1 FROM hire_requests h
        \\      WHERE h.org_id = r.org_id AND w.caused_by = 'hire:' || h.id AND h.status = 'deciding'
        \\        AND h.id = CASE WHEN json_valid(w.detail) THEN json_extract(w.detail, '$.requestId') END
        \\        AND w.created_at >= h.phase_started_at))
        \\    OR (w.reason = 'policy_review' AND EXISTS (SELECT 1 FROM policy_proposals p
        \\      JOIN policy_review_requests invite ON invite.proposal_id = p.id AND invite.reviewer_id = m.id
        \\      WHERE p.org_id = r.org_id AND p.status = 'open' AND p.proposed_by = w.caused_by
        \\        AND p.id = CASE WHEN json_valid(w.detail) THEN json_extract(w.detail, '$.proposal') END
        \\        AND NOT EXISTS (SELECT 1 FROM policy_reviews review WHERE review.proposal_id = p.id AND review.reviewer_id = m.id)))
        \\  )
        \\)
        \\UPDATE wakeups SET status = CASE WHEN ?2 = 'completed' AND id NOT IN (SELECT id FROM incomplete_wake)
        \\  THEN 'done' ELSE 'failed' END,
        \\  ended_at = ?3, not_before = NULL,
        \\  detail = json_patch(CASE WHEN json_valid(detail) THEN detail ELSE '{}' END,
        \\    json_object('state', ?2, 'reason', coalesce((SELECT reason FROM incomplete_wake WHERE id = wakeups.id), ?4)))
        \\WHERE run_id = ?1 AND status = 'started'
    );
    defer stmt.finalize();
    try stmt.bindText(1, run_id);
    try stmt.bindText(2, state);
    try stmt.bindInt(3, now);
    if (reason) |text| try stmt.bindText(4, text) else try stmt.bindNull(4);
    _ = try stmt.step();
}

pub const WakeupView = struct {
    id: []const u8,
    memberId: []const u8,
    reason: []const u8,
    taskId: ?[]const u8 = null,
    taskNumber: ?i64 = null,
    channelId: ?[]const u8 = null,
    channelName: ?[]const u8 = null,
    messageId: ?[]const u8 = null,
    detail: std.json.Value,
    causedBy: ?[]const u8,
    status: []const u8,
    runId: ?[]const u8,
    createdAt: i64,
    startedAt: ?i64,
    endedAt: ?i64,
};

fn publicDetail(arena: Allocator, raw: ?[]const u8, reason: []const u8) Allocator.Error!std.json.ObjectMap {
    const normalized = try parity.normalizeJsonSurrogates(arena, raw orelse return .{});
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json_helpers.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    var detail: std.json.ObjectMap = .{};
    switch (parsed) {
        .object => detail = parsed.object,
        .array => |values| for (values.items, 0..) |value, index| {
            try detail.put(arena, try std.fmt.allocPrint(arena, "{d}", .{index}), value);
        },
        else => {},
    }
    _ = detail.orderedRemove("excerpt");
    if (std.mem.eql(u8, reason, "approval_resolved")) {
        const kind = detail.get("kind") orelse return detail;
        if (kind == .string and std.mem.eql(u8, kind.string, "command")) _ = detail.orderedRemove("reason");
    }
    return detail;
}

pub fn listWakeups(db: sqlite.Db, arena: Allocator, org_id: []const u8, viewer_id: []const u8, limit: i64) ![]WakeupView {
    const stmt = try db.prepare(
        \\SELECT w.id, w.member_id, w.reason, w.task_id, w.channel_id, w.message_id, w.detail,
        \\       w.caused_by, w.status, w.run_id, w.created_at, w.started_at, w.ended_at
        \\FROM wakeups w JOIN members m ON m.id = w.member_id
        \\WHERE m.org_id = ? ORDER BY w.created_at DESC, w.id DESC LIMIT ?
    );
    defer stmt.finalize();
    try stmt.bindText(1, org_id);
    try stmt.bindInt(2, limit);
    var wakeups: std.ArrayList(WakeupView) = .empty;
    while (try stmt.step()) {
        const reason = try stmt.textAlloc(arena, 2) orelse return error.CorruptRow;
        var wake: WakeupView = .{
            .id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow,
            .memberId = try stmt.textAlloc(arena, 1) orelse return error.CorruptRow,
            .reason = reason,
            .detail = .{ .object = try publicDetail(arena, try stmt.textAlloc(arena, 6), reason) },
            .causedBy = try stmt.textAlloc(arena, 7),
            .status = try stmt.textAlloc(arena, 8) orelse return error.CorruptRow,
            .runId = try stmt.textAlloc(arena, 9),
            .createdAt = stmt.int(10),
            .startedAt = if (stmt.isNull(11)) null else stmt.int(11),
            .endedAt = if (stmt.isNull(12)) null else stmt.int(12),
        };
        if (try stmt.text(3)) |id| {
            if (try board.task(db, arena, id)) |task| {
                if (try access.projectAccess(db, arena, .{ .member = viewer_id }, task.projectId) != .none) {
                    wake.taskId = task.id;
                    wake.taskNumber = task.number;
                }
            }
        }
        if (try stmt.text(4)) |id| {
            if (try chat.getChannel(db, arena, id)) |channel| {
                if (try chat.channelAccess(db, arena, viewer_id, channel.id) != .none) {
                    wake.channelId = channel.id;
                    wake.channelName = channel.name;
                    wake.messageId = try stmt.textAlloc(arena, 5);
                }
            }
        }
        try wakeups.append(arena, wake);
    }
    return wakeups.items;
}

test "wake repository flags a completed decision run that left its linked hire open" {
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const codes = @import("../auth/codes.zig");
    const testing = std.testing;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1), ('peer', 'peer', 'Peer', 1);
        \\INSERT INTO teams (id, org_id, name, created_at) VALUES ('team', 'org', 'Team', 1), ('peer-team', 'peer', 'Peer Team', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('agent', 'org', 'agent', 'codex', 'agent', 'Agent', 'member', 1);
        \\INSERT INTO hire_requests (id, org_id, team_id, requested_by, spec, status, phase_started_at, created_at, updated_at)
        \\VALUES ('open', 'org', 'team', 'agent', '{}', 'deciding', 1, 1, 1),
        \\       ('resolved', 'org', 'team', 'agent', '{}', 'rejected', 1, 1, 1),
        \\       ('foreign', 'peer', 'peer-team', 'agent', '{}', 'deciding', 1, 1, 1);
        \\INSERT INTO wakeups (id, member_id, reason, detail, caused_by, status, run_id, created_at, started_at)
        \\VALUES ('open', 'agent', 'hire_decision', '{"requestId":"open"}', 'hire:open', 'started', 'open', 1, 2),
        \\       ('resolved', 'agent', 'hire_decision', '{"requestId":"resolved"}', 'hire:resolved', 'started', 'resolved', 1, 2),
        \\       ('foreign', 'agent', 'hire_decision', '{"requestId":"foreign"}', 'hire:foreign', 'started', 'foreign', 1, 2),
        \\       ('unbound', 'agent', 'hire_decision', '{"requestId":"open"}', 'hire:open', 'started', 'open', 1, 2),
        \\       ('malformed', 'agent', 'hire_decision', '{', 'hire:open', 'started', 'malformed', 1, 2),
        \\       ('halted', 'agent', 'hire_decision', '{"requestId":"open"}', 'hire:open', 'started', 'halted', 1, 2);
        \\INSERT INTO runs (id, repo, agent_id, org_id, member_id, batch_id, prompt, state, created_at)
        \\SELECT run_id, '/scratch', 'codex', 'org', member_id, id, '', 'running', 2 FROM wakeups WHERE id <> 'unbound';
    );
    for ([_][]const u8{ "open", "resolved", "foreign", "malformed" }) |id| {
        try settleRunWakes(fixture.db, id, "completed", null, 3);
    }
    try settleRunWakes(fixture.db, "halted", "cancelled", "halted", 3);
    try testing.expect(try codes.exists(fixture.db,
        \\SELECT 1 FROM wakeups w JOIN hire_requests h ON h.id = json_extract(w.detail, '$.requestId')
        \\WHERE w.id = 'open' AND w.status = 'failed' AND w.ended_at = 3
        \\  AND json_extract(w.detail, '$.reason') = 'decision_missing' AND h.status = 'deciding'
    , &.{}));
    try testing.expect(!try codes.exists(fixture.db,
        \\SELECT 1 FROM wakeups WHERE id IN ('resolved', 'foreign', 'unbound', 'malformed')
        \\  AND (status <> 'done' OR json_extract(detail, '$.reason') IS NOT NULL)
    , &.{}));
    try testing.expect(try codes.exists(fixture.db,
        \\SELECT 1 FROM wakeups WHERE id = 'halted' AND status = 'failed' AND json_extract(detail, '$.reason') = 'halted'
    , &.{}));
}

test "wake repository records a policy review missing from a completed run" {
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('writer', 'org', 'agent', 'codex', 'writer', 'Writer', 'member', 1),
        \\       ('reviewer', 'org', 'agent', 'codex', 'reviewer', 'Reviewer', 'member', 1);
        \\INSERT INTO policy_proposals (id, org_id, layer, target_id, key, value, reason, proposed_by, status, created_at)
        \\VALUES ('missing', 'org', 'agent', 'writer', 'autonomy', '"strict"', 'test', 'writer', 'open', 1),
        \\       ('written', 'org', 'agent', 'writer', 'autonomy', '"strict"', 'test', 'writer', 'open', 1);
        \\INSERT INTO policy_review_requests (proposal_id, reviewer_id)
        \\VALUES ('missing', 'reviewer'), ('written', 'reviewer');
        \\INSERT INTO policy_reviews (proposal_id, reviewer_id, verdict, comment, created_at)
        \\VALUES ('written', 'reviewer', 'approve', '', 3);
        \\INSERT INTO wakeups (id, member_id, reason, detail, caused_by, status, run_id, created_at, started_at)
        \\VALUES ('missing', 'reviewer', 'policy_review', '{"proposal":"missing"}', 'writer', 'started', 'missing', 1, 2),
        \\       ('written', 'reviewer', 'policy_review', '{"proposal":"written"}', 'writer', 'started', 'written', 1, 2);
        \\INSERT INTO runs (id, repo, agent_id, org_id, member_id, batch_id, prompt, state, created_at)
        \\SELECT run_id, '/scratch', 'codex', 'org', member_id, id, '', 'running', 2 FROM wakeups;
    );
    try settleRunWakes(fixture.db, "missing", "completed", null, 4);
    try settleRunWakes(fixture.db, "written", "completed", null, 4);
    const codes = @import("../auth/codes.zig");
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM wakeups WHERE id = 'missing' AND status = 'failed' AND ended_at = 4 AND json_extract(detail, '$.reason') = 'review_missing'", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM wakeups WHERE id = 'written' AND status = 'done' AND ended_at = 4 AND json_extract(detail, '$.reason') IS NULL", &.{}));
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
