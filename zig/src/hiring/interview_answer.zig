const std = @import("std");
const app_mod = @import("../app.zig");
const ids = @import("../ids.zig");
const rounds = @import("rounds.zig");
const score = @import("score.zig");
const sqlite = @import("../db/sqlite.zig");

pub const Outcome = enum { recorded, unknown_question, other_candidate, closed };

pub const Answer = struct {
    question_id: []const u8,
    candidate_id: []const u8,
    org_id: []const u8,
    run_id: []const u8,
    body: []const u8,
};

const Write = struct {
    answer: Answer,
    now: i64,

    fn execute(write: Write, db: sqlite.Db) sqlite.Error!Outcome {
        const answer = write.answer;
        const question = try db.prepare(
            \\SELECT q.candidate_id IS NULL OR q.candidate_id = c.id,
            \\       c.status != 'failed' AND h.status IN ('interviewing', 'answering') AND h.phase_started_at >= ?5 AND (
            \\           NOT EXISTS (SELECT 1 FROM hire_interview_rounds r WHERE r.candidate_id = c.id)
            \\           OR EXISTS (
            \\               SELECT 1 FROM hire_interview_rounds r WHERE r.candidate_id = c.id
            \\                 AND r.run_id = ?4 AND r.settled_at IS NULL AND r.kind = q.kind
            \\                 AND r.kind = CASE h.status WHEN 'interviewing' THEN 'base' ELSE 'followup' END
            \\           )
            \\       ),
            \\       h.status = 'answering', h.id
            \\FROM hire_candidates c
            \\JOIN hire_requests h ON h.id = c.request_id
            \\JOIN interview_questions q ON q.request_id = h.id
            \\WHERE c.id = ?1 AND h.org_id = ?2 AND q.id = ?3
        );
        defer question.finalize();
        try question.bindText(1, answer.candidate_id);
        try question.bindText(2, answer.org_id);
        try question.bindText(3, answer.question_id);
        try question.bindText(4, answer.run_id);
        try question.bindInt(5, write.now - score.phase_ms);
        if (!try question.step()) return .unknown_question;
        if (question.int(0) == 0) return .other_candidate;
        if (question.int(1) == 0) return .closed;
        const followups_only = question.int(2);
        const request_id = (try question.text(3)) orelse return error.Step;

        const insert = try db.prepare(
            \\INSERT OR IGNORE INTO interview_answers (question_id, candidate_id, body, run_id, created_at)
            \\VALUES (?, ?, ?, ?, ?)
        );
        defer insert.finalize();
        try insert.bindText(1, answer.question_id);
        try insert.bindText(2, answer.candidate_id);
        try insert.bindText(3, answer.body);
        try insert.bindText(4, answer.run_id);
        try insert.bindInt(5, write.now);
        _ = try insert.step();

        const complete = try db.prepare(
            \\UPDATE hire_candidates SET status = 'answered'
            \\WHERE id = ?1 AND NOT EXISTS (
            \\  SELECT 1 FROM interview_questions q
            \\  LEFT JOIN interview_answers a ON a.question_id = q.id AND a.candidate_id = ?1
            \\  WHERE q.request_id = ?2 AND (q.candidate_id IS NULL OR q.candidate_id = ?1)
            \\    AND (?3 = 0 OR q.kind = 'followup') AND a.question_id IS NULL
            \\)
        );
        defer complete.finalize();
        try complete.bindText(1, answer.candidate_id);
        try complete.bindText(2, request_id);
        try complete.bindInt(3, followups_only);
        _ = try complete.step();
        return .recorded;
    }

    fn locked(answer: Answer, state: *app_mod.State) !Outcome {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        return db.transaction(Write{ .answer = answer, .now = ids.nowMs(state.io) }, execute);
    }
};

pub fn record(app: *app_mod.App, answer: Answer) !Outcome {
    return app.withLock(answer, Write.locked);
}

const CardTarget = struct { profile_id: []const u8, question_id: ?[]const u8 };

pub fn cardTarget(db: sqlite.Db, arena: std.mem.Allocator, candidate_id: []const u8, org_id: []const u8) !?CardTarget {
    const stmt = try db.prepare(
        \\SELECT p.id, (
        \\    SELECT q.id FROM interview_questions q
        \\    WHERE q.request_id = h.id AND q.kind = 'base'
        \\      AND (q.candidate_id IS NULL OR q.candidate_id = c.id)
        \\      AND q.body = ?3
        \\    ORDER BY q.rowid LIMIT 1
        \\)
        \\FROM hire_candidates c
        \\JOIN hire_requests h ON h.id = c.request_id
        \\JOIN profiles p ON p.id = c.profile_id AND p.org_id = h.org_id
        \\WHERE c.id = ?1 AND h.org_id = ?2 AND h.status IN ('interviewing', 'answering')
        \\  AND c.status NOT IN ('failed', 'hired', 'rejected')
        \\  AND NOT EXISTS (SELECT 1 FROM members m WHERE m.profile_id = p.id)
        \\  AND NOT EXISTS (SELECT 1 FROM hire_candidates other WHERE other.profile_id = p.id AND other.id != c.id)
    );
    defer stmt.finalize();
    try stmt.bindText(1, candidate_id);
    try stmt.bindText(2, org_id);
    try stmt.bindText(3, rounds.card_question);
    if (!try stmt.step()) return null;
    return .{
        .profile_id = try stmt.textAlloc(arena, 0) orelse return error.Step,
        .question_id = try stmt.textAlloc(arena, 1),
    };
}

pub fn recordInTransaction(db: sqlite.Db, answer: Answer, now: i64) sqlite.Error!Outcome {
    return (Write{ .answer = answer, .now = now }).execute(db);
}

test "hiring deadline rejects answer and profile card callbacks without writes" {
    const codes = @import("../auth/codes.zig");
    const fixture_mod = @import("../auth/fixture.zig");
    const tools = @import("../mcp/tools.zig");
    const testing = std.testing;
    const fixture = try fixture_mod.Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO teams (id, org_id, name, created_at) VALUES ('team', 'org', 'Team', 1);
        \\INSERT INTO profiles (id, org_id, runtime, created_at, updated_at) VALUES ('p', 'org', 'codex', 1, 1);
        \\INSERT INTO hire_requests (id, org_id, team_id, requested_by, spec, status, phase_started_at, created_at, updated_at)
        \\VALUES ('hire', 'org', 'team', 'requester', '{}', 'interviewing', 1, 1, 1);
        \\INSERT INTO hire_candidates (id, request_id, profile_id, status) VALUES ('c', 'hire', 'p', 'interviewing');
        \\INSERT INTO hire_interview_rounds (candidate_id, kind, run_id, created_at) VALUES ('c', 'base', 'run', 2);
        \\INSERT INTO interview_questions (id, request_id, kind, body, created_at)
        \\VALUES ('text', 'hire', 'base', 'First question', 1), ('card', 'hire', 'base', '
    ++ rounds.card_question ++ "', 1);");

    const answer_tool = tools.find("interview_answer").?;
    const card_tool = tools.find("profile_card_submit").?;
    var ctx: tools.Ctx = .{
        .arena = arena,
        .app = &fixture.app,
        .deps = &.{},
        .identity = .{ .run_id = "run", .scopes = &.{"interview"}, .member_id = null, .org_id = "org", .candidate_id = "c" },
        .tool = answer_tool,
        .args = try std.json.parseFromSliceLeaky(std.json.Value, arena,
            \\{"question":"text","answer":"Answer"}
        , .{}),
    };
    const expired_answer = try answer_tool.handler(&ctx);
    try testing.expect(expired_answer.is_error);
    try testing.expectEqualStrings("interview is closed", expired_answer.text);

    ctx.tool = card_tool;
    ctx.args = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"card":{"summary":"Backend dev","specialties":["backend"],"strengths":["sql"],"limits":["no frontend"],"preferredTaskTypes":["feature"]}}
    , .{});
    const expired_card = try card_tool.handler(&ctx);
    try testing.expect(expired_card.is_error);
    try testing.expectEqualStrings("interview is closed", expired_card.text);
    try testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM interview_answers", &.{}));
    try testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM profiles WHERE card IS NOT NULL", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM hire_candidates WHERE id = 'c' AND status = 'interviewing'", &.{}));

    const answer: Answer = .{ .question_id = "text", .candidate_id = "c", .org_id = "org", .run_id = "run", .body = "Answer" };
    try testing.expectEqual(.closed, try recordInTransaction(fixture.db, answer, score.phase_ms + 2));
    try testing.expectEqual(.recorded, try recordInTransaction(fixture.db, answer, score.phase_ms + 1));
}
