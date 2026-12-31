const std = @import("std");
const app_mod = @import("../app.zig");
const sqlite = @import("../db/sqlite.zig");

pub const Result = struct { text: []const u8, is_error: bool = false };
const Args = struct { arena: std.mem.Allocator, member: []const u8, org: []const u8 };

fn dbOf(state: *app_mod.State) !sqlite.Db {
    return .{ .handle = state.db orelse return error.NoDatabase };
}

fn readLocked(args: *const Args, state: *app_mod.State) !Result {
    const db = try dbOf(state);
    const stmt = db.prepare(
        \\SELECT json_group_array(json_object(
        \\ 'hire', h.id, 'team', h.team_id,
        \\ 'title', json_extract(h.spec, '$.title'), 'specialty', json_extract(h.spec, '$.specialty'),
        \\ 'summary', json_extract(h.spec, '$.summary'), 'status', h.status,
        \\ 'candidates', json((SELECT json_group_array(json_object(
        \\   'candidate', c.id, 'runtime', p.runtime, 'model', p.model, 'status', c.status,
        \\   'total', c.total, 'card', json(p.card),
        \\   'answers', json((SELECT json_group_array(json_object('question', q.body, 'answer', a.body) ORDER BY a.created_at, a.rowid)
        \\     FROM interview_answers a JOIN interview_questions q ON q.id = a.question_id
        \\     WHERE a.candidate_id = c.id AND q.request_id = h.id)),
        \\   'scorecards', json((SELECT json_group_array(json_object(
        \\      'by', coalesce(m.handle, s.scorer_id), 'fit', s.fit, 'depth', s.depth, 'honesty', s.honesty, 'notes', s.notes)
        \\      ORDER BY s.created_at, s.scorer_id)
        \\     FROM scorecards s LEFT JOIN members m ON m.id = s.scorer_id WHERE s.candidate_id = c.id))
        \\ ) ORDER BY c.rowid) FROM hire_candidates c JOIN profiles p ON p.id = c.profile_id AND p.org_id = h.org_id WHERE c.request_id = h.id))
        \\) ORDER BY h.created_at DESC, h.id)
        \\FROM hire_requests h
        \\WHERE h.org_id = ? AND h.status NOT IN ('hired','rejected','cancelled') AND (
        \\ EXISTS (SELECT 1 FROM team_members tm WHERE tm.team_id = h.team_id AND tm.member_id = ?) OR
        \\ EXISTS (SELECT 1 FROM hire_reviewers r WHERE r.request_id = h.id AND r.member_id = ?) OR
        \\ EXISTS (SELECT 1 FROM members approver
        \\   WHERE approver.id = ? AND approver.kind = 'agent' AND approver.id = CASE WHEN EXISTS (
        \\     SELECT 1 FROM positions asker WHERE asker.org_id = h.org_id AND asker.member_id = h.requested_by
        \\       AND asker.team_id = h.team_id AND asker.is_manager = 1) THEN
        \\     (SELECT target.member_id FROM positions asker JOIN positions target
        \\        ON target.id = asker.reports_to AND target.org_id = h.org_id
        \\       WHERE asker.org_id = h.org_id AND asker.member_id = h.requested_by
        \\         AND asker.team_id = h.team_id AND asker.is_manager = 1
        \\       ORDER BY asker.created_at, asker.id LIMIT 1)
        \\   ELSE
        \\     (SELECT target.member_id FROM positions target
        \\       WHERE target.org_id = h.org_id AND target.team_id = h.team_id
        \\         AND target.is_manager = 1 AND target.member_id IS NOT NULL
        \\       ORDER BY target.created_at, target.id LIMIT 1) END)
        \\)
    ) catch |err| {
        std.log.err("hire_list prepare failed: {t}: {s}", .{ err, db.errmsg() });
        return err;
    };
    defer stmt.finalize();
    try stmt.bindText(1, args.org);
    inline for (2..5) |index| try stmt.bindText(index, args.member);
    if (!try stmt.step()) return .{ .text = "[]" };
    return .{ .text = try stmt.textAlloc(args.arena, 0) orelse "[]" };
}

pub fn list(arena: std.mem.Allocator, app: *app_mod.App, member: ?[]const u8, org: ?[]const u8) anyerror!Result {
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    return app.withLock(&Args{
        .arena = arena,
        .member = member orelse return unbound,
        .org = org orelse return unbound,
    }, readLocked);
}
