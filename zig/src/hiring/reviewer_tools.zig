const std = @import("std");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const guard = @import("../orgs/guard.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const sqlite = @import("../db/sqlite.zig");
const body = @import("body.zig");
const repo = @import("repo.zig");
const rounds = @import("rounds.zig");
const scoring = @import("score.zig");
const reviewer_admission = @import("../runtimes/reviewer_admission.zig");

const eql = std.mem.eql;

const Ask = struct { candidate: []const u8, question: []const u8 };

pub const Action = union(enum) {
    ask: Ask,
    pass,
    score: struct { candidate: []const u8, card: body.Score },
};

pub const Write = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    org_id: []const u8,
    member_id: []const u8,
    hire_id: []const u8,
    reviewer_run_id: ?[]const u8 = null,
    action: Action,
};

pub fn run(app: *app_mod.App, write: Write) !void {
    try codes.runTx(app, write, execute);
}

fn execute(db: sqlite.Db, write: Write) !void {
    const ctx: guard.Ctx = .{ .arena = write.arena, .io = write.io, .now = ids.nowMs(write.io), .actor = .{} };
    if (write.reviewer_run_id) |run_id| {
        const phase: reviewer_admission.Phase = switch (write.action) {
            .ask, .pass => .followups,
            .score => .scoring,
        };
        try reviewer_admission.authorizeTool(db, ctx.arena, run_id, write.org_id, write.member_id, write.hire_id, phase, ctx.now);
    }
    const head = try repo.headOf(db, ctx.arena, write.org_id, write.hire_id) orelse return error.UnknownHire;
    const member = try guard.memberInOrg(db, ctx, head.org_id, write.member_id) orelse return error.NoLiveMember;
    const reviewer = [_]codes.Param{ .{ .text = head.id }, .{ .text = member.id } };
    const invited = try codes.exists(db, "SELECT 1 FROM hire_reviewers WHERE request_id = ? AND member_id = ?", &reviewer);

    switch (write.action) {
        .ask, .pass => {
            if (!eql(u8, head.status, "followups")) return error.FollowupsClosed;
            if (!invited) return error.NotReviewer;
            if (write.action == .ask) {
                try ask(db, ctx, head, member.id, write.action.ask);
            } else {
                try codes.execute(db, "UPDATE hire_reviewers SET asked = 1 WHERE request_id = ? AND member_id = ?", &reviewer);
            }
            try rounds.advance(db, ctx.arena, ctx.io, ctx.now, head.org_id, head.id, try readyRuntimes(db, ctx, head, write.reviewer_run_id));
        },
        .score => |input| {
            const candidate = try repo.candidateOf(db, ctx.arena, head, input.candidate) orelse return error.UnknownCandidate;
            if (!eql(u8, head.status, "scoring") or eql(u8, candidate.status, "failed")) return error.CandidateCannotBeScored;
            if (!invited and !(member.kind == .human and member.role.atLeast(.admin))) return error.NotAllowedToScore;
            try scoring.save(db, ctx, head, candidate, member.id, input.card, try readyRuntimes(db, ctx, head, write.reviewer_run_id));
        },
    }
}

fn ask(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, reviewer: []const u8, input: Ask) !void {
    const candidate = try repo.candidateOf(db, ctx.arena, head, input.candidate) orelse return error.UnknownCandidate;
    if (eql(u8, candidate.status, "failed")) return error.UnknownCandidate;
    const question = parity.jsTrim(input.question);
    if (question.len == 0 or try parity.utf16Len(question) > 1000) return error.InvalidQuestion;
    const asked = [_]codes.Param{ .{ .text = head.id }, .{ .text = reviewer }, .{ .text = candidate.id } };
    if (try codes.exists(db,
        \\SELECT 1 FROM interview_questions
        \\WHERE request_id = ? AND asked_by = ? AND candidate_id = ? AND kind = 'followup'
    , &asked)) return error.AlreadyAsked;

    const id = ids.uuidV7(ctx.io);
    try codes.execute(db,
        \\INSERT INTO interview_questions (id, request_id, asked_by, candidate_id, kind, body, created_at)
        \\VALUES (?, ?, ?, ?, 'followup', ?, ?)
    , &.{
        .{ .text = &id },      asked[0],            asked[1], asked[2],
        .{ .text = question }, .{ .int = ctx.now },
    });
    try codes.execute(db,
        \\UPDATE hire_reviewers SET asked = 1 WHERE request_id = ?1 AND member_id = ?2 AND NOT EXISTS (
        \\  SELECT 1 FROM hire_candidates c WHERE c.request_id = ?1 AND c.status <> 'failed' AND NOT EXISTS (
        \\    SELECT 1 FROM interview_questions q
        \\    WHERE q.request_id = ?1 AND q.asked_by = ?2 AND q.candidate_id = c.id AND q.kind = 'followup'
        \\  )
        \\)
    , asked[0..2]);
}

fn readyRuntimes(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, reviewer_run_id: ?[]const u8) ![]const []const u8 {
    const rows = try codes.prepared(db,
        \\SELECT DISTINCT p.runtime FROM profiles p JOIN hire_candidates c ON c.profile_id = p.id
        \\WHERE c.request_id = ? AND p.org_id = ? AND c.status <> 'failed'
    , &.{ .{ .text = head.id }, .{ .text = head.org_id } });
    defer rows.finalize();
    var ready: std.ArrayList([]const u8) = .empty;
    while (try rows.step()) {
        const runtime = try repo.required(rows, ctx.arena, 0);
        if (try rounds.eligibleDefaultExcluding(db, ctx.arena, ctx.now, runtime, reviewer_run_id)) try ready.append(ctx.arena, runtime);
    }
    return ready.items;
}
