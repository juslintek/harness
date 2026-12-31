const std = @import("std");
const accounts = @import("../router/preview_accounts.zig");
const codes = @import("../auth/codes.zig");
const guard = @import("../orgs/guard.zig");
const repo = @import("repo.zig");
const score = @import("score.zig");
const settlement = @import("settle.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const card_question = "Submit your self-description card with profile_card_submit.";
const Kind = enum { base, followup };

pub fn eligibleDefault(db: sqlite.Db, arena: Allocator, now: i64, runtime: []const u8) !bool {
    return eligibleDefaultExcluding(db, arena, now, runtime, null);
}

pub fn eligibleDefaultExcluding(db: sqlite.Db, arena: Allocator, now: i64, runtime: []const u8, run_id: ?[]const u8) !bool {
    const id = try std.fmt.allocPrint(arena, "default:{s}", .{runtime});
    if (!try codes.exists(db,
        \\SELECT 1 FROM agent_accounts a JOIN agent_links l ON l.agent_id = a.runtime AND l.enabled = 1
        \\WHERE a.id = ?1 AND a.runtime = ?2 AND a.kind = 'login' AND a.home IS NULL
    , &.{ .{ .text = id }, .{ .text = runtime } })) return false;
    const selection = try accounts.pick(db, arena, runtime, id, .spread, try accounts.Context.loadExcluding(db, arena, now, run_id));
    return selection != null and selection.?.id != null;
}

pub fn enqueueBase(db: sqlite.Db, candidate_id: []const u8, now: i64) !void {
    try codes.execute(db, "INSERT INTO hire_interview_rounds (candidate_id, kind, created_at) VALUES (?, 'base', ?)", &.{
        .{ .text = candidate_id }, .{ .int = now },
    });
}

fn phase(db: sqlite.Db, head: *repo.Head, now: i64, status: []const u8) !void {
    try codes.execute(db, "UPDATE hire_requests SET status = ?1, phase_started_at = ?2, updated_at = ?2 WHERE id = ?3", &.{
        .{ .text = status }, .{ .int = now }, .{ .text = head.id },
    });
    head.status = status;
    head.started_at = now;
}

fn wakeReviewers(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head) !void {
    const rows = try codes.prepared(db, "SELECT member_id FROM hire_reviewers WHERE request_id = ? ORDER BY rowid", &.{.{ .text = head.id }});
    defer rows.finalize();
    while (try rows.step()) {
        const member_id = try repo.required(rows, ctx.arena, 0);
        try settlement.wake(db, ctx, head, member_id, .hire_review, .{ .requestId = head.id, .phase = head.status });
    }
}

fn inviteReviewers(db: sqlite.Db, head: repo.Head) !void {
    try codes.execute(db,
        \\INSERT OR IGNORE INTO hire_reviewers (request_id, member_id)
        \\SELECT ?1, m.id FROM team_members tm JOIN members m ON m.id = tm.member_id
        \\WHERE tm.team_id = ?2 AND m.org_id = ?3 AND m.kind = 'agent' AND m.role = 'member' AND m.paused = 0
        \\ORDER BY m.id = ?4 DESC, m.created_at, m.id LIMIT 2
    , &.{ .{ .text = head.id }, .{ .text = head.team_id }, .{ .text = head.org_id }, .{ .text = head.requester } });
}

fn pending(db: sqlite.Db, request_id: []const u8, kind: Kind) !bool {
    return codes.exists(db,
        \\SELECT 1 FROM hire_interview_rounds r JOIN hire_candidates c ON c.id = r.candidate_id
        \\WHERE c.request_id = ? AND r.kind = ? AND r.settled_at IS NULL
    , &.{ .{ .text = request_id }, .{ .text = @tagName(kind) } });
}

fn enqueueFollowups(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head) !bool {
    const inserted = try codes.touched(db,
        \\INSERT INTO hire_interview_rounds (candidate_id, kind, created_at)
        \\SELECT c.id, 'followup', ?1 FROM hire_candidates c
        \\WHERE c.request_id = ?2 AND c.status = 'answered' AND EXISTS (
        \\  SELECT 1 FROM interview_questions q WHERE q.request_id = ?2 AND q.kind = 'followup' AND q.candidate_id = c.id
        \\) RETURNING candidate_id
    , &.{ .{ .int = ctx.now }, .{ .text = head.id } });
    if (inserted == 0) return false;
    try codes.execute(db,
        \\UPDATE hire_candidates SET status = 'interviewing' WHERE request_id = ? AND id IN (
        \\  SELECT candidate_id FROM hire_interview_rounds WHERE kind = 'followup' AND settled_at IS NULL
        \\)
    , &.{.{ .text = head.id }});
    return true;
}

pub fn advance(db: sqlite.Db, arena: Allocator, io: std.Io, now: i64, org_id: []const u8, request_id: []const u8, ready: []const []const u8) !void {
    const ctx: guard.Ctx = .{ .arena = arena, .io = io, .now = now, .actor = .{} };
    var head = try repo.headOf(db, arena, org_id, request_id) orelse return;
    if (eql(u8, head.status, "interviewing")) {
        if (try pending(db, head.id, .base)) return;
        if (!try codes.exists(db, "SELECT 1 FROM hire_candidates WHERE request_id = ? AND status = 'answered'", &.{.{ .text = head.id }})) {
            try phase(db, &head, now, "deciding");
            const result = try settlement.decide(db, ctx, head, "harness", .{ .candidate = null, .reason = "no candidate answered" });
            if (result == .failure) return error.HiringSettlementFailed;
            return;
        }
        try phase(db, &head, now, "followups");
        try inviteReviewers(db, head);
        try wakeReviewers(db, ctx, head);
    }
    if (eql(u8, head.status, "followups")) {
        if (now - head.started_at <= score.phase_ms and try codes.exists(
            db,
            "SELECT 1 FROM hire_reviewers WHERE request_id = ? AND asked = 0",
            &.{.{ .text = head.id }},
        )) return;
        if (try enqueueFollowups(db, ctx, head)) return phase(db, &head, now, "answering");
        try phase(db, &head, now, "scoring");
        try wakeReviewers(db, ctx, head);
    } else if (eql(u8, head.status, "answering")) {
        if (try pending(db, head.id, .followup)) return;
        try phase(db, &head, now, "scoring");
        try wakeReviewers(db, ctx, head);
    }
    if (eql(u8, head.status, "scoring")) try score.advance(db, ctx, head, ready);
}

const ActiveRound = struct {
    candidate_id: []const u8,
    kind: Kind,
    org_id: []const u8,
    request_id: []const u8,
    request_status: []const u8,
    runtime: []const u8,
};

fn activeRound(db: sqlite.Db, arena: Allocator, run_id: []const u8) !?ActiveRound {
    const row = try codes.prepared(db,
        \\SELECT c.id, r.kind, h.org_id, h.id, h.status, p.runtime
        \\FROM hire_interview_rounds r JOIN hire_candidates c ON c.id = r.candidate_id
        \\JOIN hire_requests h ON h.id = c.request_id JOIN profiles p ON p.id = c.profile_id AND p.org_id = h.org_id
        \\WHERE r.run_id = ? AND r.settled_at IS NULL
    , &.{.{ .text = run_id }});
    defer row.finalize();
    if (!try row.step()) return null;
    return .{
        .candidate_id = try repo.required(row, arena, 0),
        .kind = std.meta.stringToEnum(Kind, try row.text(1) orelse return error.CorruptRow) orelse return error.CorruptRow,
        .org_id = try repo.required(row, arena, 2),
        .request_id = try repo.required(row, arena, 3),
        .request_status = try repo.required(row, arena, 4),
        .runtime = try repo.required(row, arena, 5),
    };
}

fn accepted(db: sqlite.Db, round: ActiveRound, run_id: []const u8, completed: bool) !bool {
    const counts = try codes.prepared(db,
        \\SELECT COUNT(*), COUNT(a.question_id)
        \\FROM interview_questions q LEFT JOIN interview_answers a
        \\  ON a.question_id = q.id AND a.candidate_id = ?1 AND a.run_id = ?2
        \\WHERE q.request_id = ?3 AND q.kind = ?4 AND (q.candidate_id IS NULL OR q.candidate_id = ?1)
    , &.{
        .{ .text = round.candidate_id }, .{ .text = run_id }, .{ .text = round.request_id }, .{ .text = @tagName(round.kind) },
    });
    defer counts.finalize();
    if (!try counts.step()) return error.CorruptRow;
    const answered = counts.int(1);
    return answered > 0 and (answered == counts.int(0) or (round.kind == .followup and completed));
}

fn advanceWithRuntime(db: sqlite.Db, arena: Allocator, io: std.Io, now: i64, org_id: []const u8, request_id: []const u8, runtime: []const u8) !void {
    const ready: []const []const u8 = if (try eligibleDefault(db, arena, now, runtime)) &.{runtime} else &.{};
    try advance(db, arena, io, now, org_id, request_id, ready);
}

pub fn settle(db: sqlite.Db, arena: Allocator, io: std.Io, now: i64, run_id: []const u8, completed: bool) !void {
    const round = try activeRound(db, arena, run_id) orelse return;
    const changed = try codes.touched(
        db,
        "UPDATE hire_interview_rounds SET settled_at = ? WHERE run_id = ? AND settled_at IS NULL RETURNING candidate_id",
        &.{ .{ .int = now }, .{ .text = run_id } },
    );
    if (changed == 0) return;
    const interviewing = if (round.kind == .base) "interviewing" else "answering";
    if (!eql(u8, round.request_status, interviewing)) return;
    const status = if (try accepted(db, round, run_id, completed)) "answered" else "failed";
    try codes.execute(
        db,
        "UPDATE hire_candidates SET status = ? WHERE id = ? AND status IN ('pending', 'interviewing', 'answered')",
        &.{ .{ .text = status }, .{ .text = round.candidate_id } },
    );
    try advanceWithRuntime(db, arena, io, now, round.org_id, round.request_id, round.runtime);
}

pub fn expirePending(db: sqlite.Db, arena: Allocator, io: std.Io, now: i64, org_id: []const u8, runtime: []const u8) !void {
    const cutoff = now - score.phase_ms;
    try codes.execute(db,
        \\UPDATE hire_candidates AS c SET status = 'failed'
        \\WHERE c.status IN ('interviewing', 'pending') AND EXISTS (
        \\  SELECT 1 FROM hire_interview_rounds r JOIN hire_requests h ON h.id = c.request_id
        \\  WHERE r.candidate_id = c.id AND r.run_id IS NULL AND r.settled_at IS NULL AND h.phase_started_at < ?1 AND h.org_id = ?2
        \\    AND ((h.status = 'interviewing' AND r.kind = 'base') OR (h.status = 'answering' AND r.kind = 'followup'))
        \\)
    , &.{ .{ .int = cutoff }, .{ .text = org_id } });
    try codes.execute(db,
        \\UPDATE hire_interview_rounds AS r SET settled_at = ?1
        \\WHERE r.run_id IS NULL AND r.settled_at IS NULL AND EXISTS (
        \\  SELECT 1 FROM hire_candidates c JOIN hire_requests h ON h.id = c.request_id
        \\  WHERE c.id = r.candidate_id AND c.status = 'failed' AND h.phase_started_at < ?2 AND h.org_id = ?3
        \\    AND ((h.status = 'interviewing' AND r.kind = 'base') OR (h.status = 'answering' AND r.kind = 'followup'))
        \\)
    , &.{ .{ .int = now }, .{ .int = cutoff }, .{ .text = org_id } });
    const rows = try codes.prepared(db,
        \\SELECT h.id FROM hire_requests h
        \\WHERE h.org_id = ?1 AND h.phase_started_at < ?2 AND h.status IN ('interviewing', 'followups', 'answering', 'scoring')
        \\  AND EXISTS (
        \\    SELECT 1 FROM hire_candidates c JOIN hire_interview_rounds r ON r.candidate_id = c.id WHERE c.request_id = h.id
        \\  )
    , &.{ .{ .text = org_id }, .{ .int = cutoff } });
    defer rows.finalize();
    var overdue: std.ArrayList([]const u8) = .empty;
    while (try rows.step()) try overdue.append(arena, try repo.required(rows, arena, 0));
    if (overdue.items.len == 0) return;
    const ready: []const []const u8 = if (try eligibleDefault(db, arena, now, runtime)) &.{runtime} else &.{};
    for (overdue.items) |request_id| try advance(db, arena, io, now, org_id, request_id, ready);
}

test {
    _ = @import("../runtimes/interview_dispatch.zig");
    _ = @import("interview_answer.zig");
}

test "hiring rounds settle once and advance only after the current run" {
    const fixture_mod = @import("../auth/fixture.zig");
    const answers = @import("interview_answer.zig");
    const testing = std.testing;
    const fixture = try fixture_mod.Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const db = fixture.db;

    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO teams (id, org_id, name, created_at) VALUES ('team', 'org', 'Team', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('reviewer', 'org', 'agent', 'codex', 'reviewer', 'Reviewer', 'member', 1);
        \\INSERT INTO team_members (team_id, member_id) VALUES ('team', 'reviewer');
        \\INSERT INTO profiles (id, org_id, runtime, created_at, updated_at)
        \\VALUES ('p1','org','codex',1,1), ('p2','org','codex',1,1);
        \\INSERT INTO hire_requests (id, org_id, team_id, requested_by, spec, status, phase_started_at, created_at, updated_at)
        \\VALUES ('hire','org','team','reviewer','{"title":"Dev","specialty":"backend","summary":"Fix API","mustHave":[],"taskTypes":["bugfix"]}','interviewing',1,1,1);
        \\INSERT INTO hire_candidates (id, request_id, profile_id, status)
        \\VALUES ('partial','hire','p1','interviewing'), ('full','hire','p2','interviewing');
        \\INSERT INTO hire_interview_rounds (candidate_id, kind, run_id, created_at)
        \\VALUES ('partial','base','run-partial',1), ('full','base','run-full',1);
        \\INSERT INTO interview_questions (id, request_id, kind, body, created_at)
        \\VALUES ('q1','hire','base','First',1), ('q2','hire','base','Second',1);
        \\INSERT INTO interview_answers (question_id,candidate_id,body,run_id,created_at)
        \\VALUES ('q1','partial','Partial','run-partial',2),
        \\       ('q1','full','First answer','run-full',2), ('q2','full','Second answer','run-full',2);
    );
    try settle(db, arena, testing.io, 3, "run-partial", true);
    try settle(db, arena, testing.io, 4, "run-partial", true);
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM hire_interview_rounds r JOIN hire_candidates c ON c.id = r.candidate_id
        \\WHERE c.id = 'partial' AND c.status = 'failed' AND r.settled_at = 3
    , &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM hire_reviewers", &.{}));

    try settle(db, arena, testing.io, 5, "run-full", false);
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM hire_requests h JOIN hire_reviewers r ON h.id = r.request_id
        \\WHERE h.status = 'followups' AND r.member_id = 'reviewer'
    , &.{}));
    try fixture.run(
        \\UPDATE hire_reviewers SET asked = 1;
        \\INSERT INTO interview_questions (id, request_id, candidate_id, asked_by, kind, body, created_at)
        \\VALUES ('f1','hire','full','reviewer','followup','First follow-up',6),
        \\       ('f2','hire','full','reviewer','followup','Second follow-up',6);
    );
    try advance(db, arena, testing.io, 7, "org", "hire", &.{});
    try testing.expect(try codes.exists(db, "SELECT 1 FROM hire_interview_rounds WHERE candidate_id = 'full' AND kind = 'followup' AND run_id IS NULL", &.{}));
    try fixture.run("UPDATE hire_interview_rounds SET run_id = 'run-followup' WHERE kind = 'followup';");
    var answer: answers.Answer = .{ .candidate_id = "full", .question_id = "f1", .org_id = "org", .run_id = "run-full", .body = "Follow-up" };
    try testing.expectEqual(.closed, try answers.recordInTransaction(db, answer, 8));
    answer.run_id = "run-followup";
    try testing.expectEqual(.recorded, try answers.recordInTransaction(db, answer, 8));
    try settle(db, arena, testing.io, 9, "run-followup", true);
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM hire_requests h JOIN hire_candidates c ON c.request_id = h.id
        \\WHERE h.status = 'scoring' AND c.id = 'full' AND c.status = 'answered'
    , &.{}));
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM wakeups WHERE member_id = 'reviewer' AND reason = 'hire_review' AND json_extract(detail, '$.phase') = 'scoring'
    , &.{}));
}

test "hiring rounds expire an unclaimed base after the phase deadline" {
    const fixture_mod = @import("../auth/fixture.zig");
    const testing = std.testing;
    const fixture = try fixture_mod.Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const db = fixture.db;

    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO teams (id, org_id, name, created_at) VALUES ('team', 'org', 'Team', 1);
        \\INSERT INTO profiles (id, org_id, runtime, created_at, updated_at) VALUES ('p','org','codex',1,1);
        \\INSERT INTO hire_requests (id, org_id, team_id, requested_by, spec, status, phase_started_at, created_at, updated_at)
        \\VALUES ('hire','org','team','requester','{"title":"Dev","specialty":"backend","summary":"Fix API","mustHave":[],"taskTypes":["bugfix"]}','interviewing',1,1,1);
        \\INSERT INTO hire_candidates (id, request_id, profile_id, status) VALUES ('candidate','hire','p','interviewing');
    );
    try enqueueBase(db, "candidate", 2);
    try expirePending(db, arena, testing.io, score.phase_ms + 1, "org", "codex");
    try testing.expect(try codes.exists(db, "SELECT 1 FROM hire_interview_rounds WHERE run_id IS NULL AND settled_at IS NULL", &.{}));
    try expirePending(db, arena, testing.io, score.phase_ms + 2, "org", "codex");
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM hire_requests h JOIN hire_candidates c ON c.request_id = h.id
        \\JOIN hire_interview_rounds r ON r.candidate_id = c.id
        \\WHERE h.status = 'rejected' AND h.decision_reason = 'no candidate answered'
        \\  AND c.status = 'failed' AND r.run_id IS NULL AND r.settled_at IS NOT NULL
    , &.{}));
}
