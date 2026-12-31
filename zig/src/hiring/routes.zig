const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const orgs = @import("../orgs/repo.zig");

const hire_view =
    \\json_object(
    \\    'id', h.id, 'orgId', h.org_id, 'teamId', h.team_id, 'requestedBy', h.requested_by,
    \\    'spec', json(h.spec), 'status', h.status, 'phaseStartedAt', h.phase_started_at,
    \\    'decidedBy', h.decided_by, 'decisionReason', h.decision_reason,
    \\    'hiredMemberId', h.hired_member_id, 'onboarding', h.onboarding, 'createdAt', h.created_at,
    \\    'candidates', json((
    \\        SELECT json_group_array(json_object(
    \\            'id', c.id, 'status', c.status, 'systemScore', c.system_score, 'total', c.total,
    \\            'profile', json_object(
    \\                'id', p.id, 'orgId', p.org_id, 'runtime', p.runtime, 'model', p.model,
    \\                'persona', p.persona, 'skills', json(p.skills), 'scope', json(p.scope),
    \\                'fallbacks', json(p.fallbacks), 'card', json(p.card), 'cardAt', p.card_at
    \\            ),
    \\            'answers', json((
    \\                SELECT json_group_array(json_object(
    \\                    'questionId', a.question_id, 'body', a.body,
    \\                    'runId', a.run_id, 'createdAt', a.created_at
    \\                ) ORDER BY a.created_at, a.rowid)
    \\                FROM interview_answers a JOIN interview_questions aq ON aq.id = a.question_id
    \\                WHERE a.candidate_id = c.id AND aq.request_id = h.id
    \\            )),
    \\            'scorecards', json((
    \\                SELECT json_group_array(json_object(
    \\                    'scorerId', s.scorer_id, 'fit', s.fit, 'depth', s.depth,
    \\                    'honesty', s.honesty, 'notes', s.notes, 'createdAt', s.created_at
    \\                ) ORDER BY s.created_at, s.scorer_id)
    \\                FROM scorecards s WHERE s.candidate_id = c.id
    \\            ))
    \\        ) ORDER BY c.rowid)
    \\        FROM hire_candidates c JOIN profiles p ON p.id = c.profile_id AND p.org_id = h.org_id
    \\        WHERE c.request_id = h.id
    \\    )),
    \\    'questions', json((
    \\        SELECT json_group_array(json_object(
    \\            'id', q.id, 'candidateId', q.candidate_id, 'askedBy', q.asked_by,
    \\            'kind', q.kind, 'body', q.body, 'createdAt', q.created_at
    \\        ) ORDER BY q.rowid)
    \\        FROM interview_questions q WHERE q.request_id = h.id
    \\    )),
    \\    'reviewers', json((
    \\        SELECT json_group_array(json_object(
    \\            'memberId', r.member_id,
    \\            'asked', json(CASE r.asked WHEN 1 THEN 'true' ELSE 'false' END)
    \\        ) ORDER BY r.rowid)
    \\        FROM hire_reviewers r WHERE r.request_id = h.id
    \\    ))
    \\)
;

const Request = struct {
    arena: std.mem.Allocator,
    slug: []const u8,
    user_id: []const u8,
    hire_id: ?[]const u8,
};

fn readLocked(db: sqlite.Db, request: Request) !?[]const u8 {
    const org = try orgs.orgBySlug(db, request.arena, request.slug) orelse return null;
    _ = try orgs.memberForUser(db, request.arena, org.id, request.user_id) orelse return null;

    if (request.hire_id) |id| return view(db, request.arena, org.id, id);
    const stmt = try codes.prepared(db, "SELECT json_group_array(" ++ hire_view ++ " ORDER BY h.created_at DESC, h.id) FROM hire_requests h WHERE h.org_id = ?", &.{.{ .text = org.id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return try stmt.textAlloc(request.arena, 0) orelse error.CorruptRow;
}

pub fn view(db: sqlite.Db, arena: std.mem.Allocator, org_id: []const u8, hire_id: []const u8) !?[]const u8 {
    const stmt = try codes.prepared(db, "SELECT " ++ hire_view ++ " FROM hire_requests h WHERE h.org_id = ? AND h.id = ?", &.{ .{ .text = org_id }, .{ .text = hire_id } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return try stmt.textAlloc(arena, 0) orelse error.CorruptRow;
}

pub fn read(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const arena = call.res.arena;
    const payload = try codes.run(call.services.app, Request{
        .arena = arena,
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .user_id = actor.user_id,
        .hire_id = if (call.req.param("id")) |id| try middleware.percentDecode(arena, id) else null,
    }, readLocked);
    call.res.body = payload orelse return headers.sendNotFoundJson(call.res);
    call.res.header("content-type", "application/json");
}
