const std = @import("std");
const body = @import("body.zig");
const codes = @import("../auth/codes.zig");
const guard = @import("../orgs/guard.zig");
const policies = @import("../policies/explain.zig");
const repo = @import("repo.zig");
const settle = @import("settle.zig");
const sqlite = @import("../db/sqlite.zig");

const eql = std.mem.eql;
pub const phase_ms = 20 * 60 * 1000;

pub fn value(db: sqlite.Db, ctx: guard.Ctx, current: policies.Context, key: policies.Key) !std.json.Value {
    return (try policies.list(db, ctx.arena, current, .{ .key = @tagName(key) }))[0].value;
}

fn reviewersFinished(db: sqlite.Db, id: []const u8) !bool {
    return !try codes.exists(db,
        \\SELECT 1 FROM hire_reviewers r JOIN hire_candidates c ON c.request_id = r.request_id
        \\WHERE r.request_id = ?1 AND c.status <> 'failed' AND NOT EXISTS (
        \\  SELECT 1 FROM scorecards s WHERE s.scorer_id = r.member_id AND s.candidate_id = c.id
        \\)
    , &.{.{ .text = id }});
}

const Totals = struct {
    best_id: ?[]const u8 = null,
    best_total: f64 = 0,
};

fn totals(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, ready: []const []const u8) !Totals {
    const rows = try codes.prepared(db,
        \\SELECT c.id, p.runtime, p.card IS NOT NULL,
        \\  EXISTS (SELECT 1 FROM json_each(p.card, '$.specialties') WHERE value = ?2),
        \\  (SELECT COUNT(*) FROM interview_questions q WHERE q.request_id = ?1 AND (q.candidate_id IS NULL OR q.candidate_id = c.id)),
        \\  (SELECT COUNT(*) FROM interview_questions q JOIN interview_answers a ON a.question_id = q.id AND a.candidate_id = c.id
        \\    WHERE q.request_id = ?1 AND (q.candidate_id IS NULL OR q.candidate_id = c.id)),
        \\  (SELECT AVG((s.fit + s.depth + s.honesty) / 3.0) FROM scorecards s WHERE s.candidate_id = c.id)
        \\FROM hire_candidates c
        \\JOIN profiles p ON p.id = c.profile_id AND p.org_id = ?3
        \\WHERE c.request_id = ?1 AND c.status <> 'failed' ORDER BY c.rowid
    , &.{ .{ .text = head.id }, .{ .text = head.spec.specialty }, .{ .text = head.org_id } });
    defer rows.finalize();

    const any_reviewed = try codes.exists(db,
        \\SELECT 1 FROM scorecards s JOIN hire_candidates c ON c.id = s.candidate_id
        \\WHERE c.request_id = ? AND c.status <> 'failed'
    , &.{.{ .text = head.id }});
    var result: Totals = .{};
    while (try rows.step()) {
        const id = try repo.required(rows, ctx.arena, 0);
        const runtime = try rows.text(1) orelse return error.CorruptRow;
        const engine_ready = for (ready) |name| {
            if (eql(u8, name, runtime)) break true;
        } else false;
        const card: f64 = if (rows.int(2) == 1) 1 else 0;
        const specialty: f64 = if (rows.int(3) == 1) 1 else 0;
        const answered = if (rows.int(4) == 0) 0 else rows.real(5) / rows.real(4);
        const system = 5 * (0.3 * card + 0.3 * answered + 0.3 * specialty + if (engine_ready) @as(f64, 0.1) else 0);
        const total = if (!rows.isNull(6))
            0.6 * rows.real(6) + 0.4 * system
        else if (any_reviewed)
            0.4 * system
        else
            system;
        const update = try db.prepare("UPDATE hire_candidates SET system_score = ?, total = ? WHERE id = ?");
        defer update.finalize();
        try update.bindReal(1, system);
        try update.bindReal(2, total);
        try update.bindText(3, id);
        _ = try update.step();
        if (result.best_id == null or total > result.best_total) result = .{ .best_id = id, .best_total = total };
    }
    return result;
}

pub fn advance(db: sqlite.Db, ctx: guard.Ctx, current: repo.Head, ready: []const []const u8) !void {
    if (ctx.now - current.started_at <= phase_ms and !try reviewersFinished(db, current.id)) return;
    const best = try totals(db, ctx, current, ready);
    try codes.execute(db, "UPDATE hire_requests SET status = 'deciding', phase_started_at = ?1, updated_at = ?1 WHERE id = ?2", &.{ .{ .int = ctx.now }, .{ .text = current.id } });
    var head = current;
    head.status = "deciding";
    const context: policies.Context = .{ .org_id = head.org_id, .team_id = head.team_id };
    const mode = try value(db, ctx, context, .@"hiring.decision");
    if (mode != .string) return error.CorruptPolicy;
    if (eql(u8, mode.string, "manager")) {
        const manager = try repo.approver(db, ctx.arena, head) orelse return;
        return settle.wake(db, ctx, head, manager, .hire_decision, .{ .requestId = head.id });
    }
    if (eql(u8, mode.string, "auto")) {
        const min = body.number(try value(db, ctx, context, .@"hiring.autoMinScore")) orelse return error.CorruptPolicy;
        const hit = best.best_id != null and best.best_total >= min;
        const reason = if (hit)
            try std.fmt.allocPrint(ctx.arena, "best total {d:.2} reached {d}", .{ best.best_total, min })
        else
            try std.fmt.allocPrint(ctx.arena, "no candidate reached {d}", .{min});
        const result = try settle.decide(db, ctx, head, "policy:auto", .{ .candidate = if (hit) best.best_id else null, .reason = reason });
        if (result == .failure) return error.HiringSettlementFailed;
    }
}

pub fn save(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, candidate: repo.Candidate, scorer: []const u8, input: body.Score, ready: []const []const u8) !void {
    if (!eql(u8, head.status, "scoring") or eql(u8, candidate.status, "failed")) return error.CandidateCannotBeScored;
    try codes.execute(db,
        \\INSERT INTO scorecards (candidate_id, scorer_id, fit, depth, honesty, notes, created_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?)
        \\ON CONFLICT (candidate_id, scorer_id) DO UPDATE SET fit = excluded.fit, depth = excluded.depth,
        \\  honesty = excluded.honesty, notes = excluded.notes, created_at = excluded.created_at
    , &.{
        .{ .text = candidate.id }, .{ .text = scorer },       .{ .int = input.fit },
        .{ .int = input.depth },   .{ .int = input.honesty }, .{ .text = input.notes },
        .{ .int = ctx.now },
    });
    try advance(db, ctx, head, ready);
}
