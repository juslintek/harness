const std = @import("std");
const codes = @import("../auth/codes.zig");
const budgets = @import("../usage/budget_routes.zig");
const policies = @import("../policies/explain.zig");
const rounds = @import("../hiring/rounds.zig");
const score = @import("../hiring/score.zig");
const sqlite = @import("../db/sqlite.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Scope = struct { org_id: []const u8, source: []const u8, revision: []const u8 };
pub const Kind = enum { base, followup };
pub const Round = struct { candidate_id: []const u8, kind: Kind };
pub const Work = struct { requester: []const u8, request_id: []const u8, model: ?[]const u8, role: []const u8 };

pub fn projectPaths(db: sqlite.Db, arena: Allocator) anyerror![]const []const u8 {
    const rows = try db.prepare("SELECT DISTINCT repo FROM projects WHERE repo IS NOT NULL");
    defer rows.finalize();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try rows.step()) {
        if (try rows.textAlloc(arena, 0)) |path| try paths.append(arena, path);
    }
    return paths.items;
}

fn allows(db: sqlite.Db, arena: Allocator, ctx: policies.Context, runtime: []const u8) !bool {
    const value = (try policies.list(db, arena, ctx, .{ .key = "router.allowedRuntimes" }))[0].value;
    if (value == .null) return true;
    if (value != .array) return false;
    for (value.array.items) |item| {
        if (item == .string and eql(u8, item.string, runtime)) return true;
    }
    return false;
}

pub fn validate(db: sqlite.Db, arena: Allocator, scope: Scope, round: Round, runtime: []const u8, run_id: ?[]const u8, now: i64) !Work {
    if (try codes.exists(db, "SELECT 1 FROM instance_flags WHERE key = 'halted' AND value = '1'", &.{})) return error.InterviewUnavailable;
    const row = try codes.prepared(db,
        \\SELECT h.requested_by, h.id, p.model, h.spec, t.id
        \\FROM hire_interview_rounds q JOIN hire_candidates c ON c.id = q.candidate_id
        \\JOIN hire_requests h ON h.id = c.request_id JOIN teams t ON t.id = h.team_id AND t.org_id = h.org_id
        \\JOIN members m ON m.id = h.requested_by AND m.org_id = h.org_id
        \\JOIN profiles p ON p.id = c.profile_id AND p.org_id = h.org_id AND p.runtime = ?4
        \\WHERE q.candidate_id = ?1 AND q.kind = ?2 AND h.org_id = ?3 AND q.settled_at IS NULL
        \\  AND m.role <> 'viewer' AND m.paused = 0 AND h.phase_started_at >= ?5
        \\  AND h.status = CASE q.kind WHEN 'base' THEN 'interviewing' ELSE 'answering' END
        \\  AND (c.status = 'interviewing' OR (c.status = 'answered' AND ?6 IS NOT NULL))
        \\  AND CASE WHEN json_valid(p.scope) THEN json_type(p.scope, '$.readOnly') = 'true' ELSE 0 END
        \\  AND NOT EXISTS (SELECT 1 FROM members attached WHERE attached.profile_id = p.id)
        \\  AND NOT EXISTS (SELECT 1 FROM hire_candidates other WHERE other.profile_id = p.id AND other.id <> c.id)
        \\  AND NOT EXISTS (SELECT 1 FROM projects pr WHERE pr.repo = ?7
        \\    OR substr(pr.repo, 1, length(?7) + 1) = ?7 || '/'
        \\    OR substr(?7, 1, length(pr.repo) + 1) = pr.repo || '/')
        \\  AND ((?6 IS NULL AND q.run_id IS NULL) OR (q.run_id = ?6 AND EXISTS (
        \\    SELECT 1 FROM runs r WHERE r.id = ?6 AND r.ended_at IS NULL AND r.org_id = h.org_id
        \\      AND r.agent_id = ?4 AND r.account_id = 'default:' || ?4 AND r.charged_to = m.id
        \\      AND r.repo = ?7 AND r.member_id IS NULL AND r.task_id IS NULL AND r.project_id IS NULL
        \\  )))
    , &.{
        .{ .text = round.candidate_id }, .{ .text = @tagName(round.kind) }, .{ .text = scope.org_id },
        .{ .text = runtime },            .{ .int = now - score.phase_ms },  codes.Param.opt(run_id),
        .{ .text = scope.source },
    });
    defer row.finalize();
    if (!try row.step()) return error.InterviewUnavailable;
    const work: Work = .{
        .requester = try row.textAlloc(arena, 0) orelse return error.InterviewUnavailable,
        .request_id = try row.textAlloc(arena, 1) orelse return error.InterviewUnavailable,
        .model = try row.textAlloc(arena, 2),
        .role = try row.textAlloc(arena, 3) orelse return error.InterviewUnavailable,
    };
    const team_id = try row.textAlloc(arena, 4) orelse return error.InterviewUnavailable;
    if (!try allows(db, arena, .{ .org_id = scope.org_id }, runtime) or
        !try allows(db, arena, .{ .org_id = scope.org_id, .team_id = team_id }, runtime)) return error.InterviewUnavailable;
    var cache: budgets.BudgetStateCache = .empty;
    defer cache.deinit(arena);
    if (try budgets.memberBudgetState(db, arena, now, scope.org_id, work.requester, &cache) == .paused) return error.InterviewUnavailable;
    if (run_id == null) {
        if (!try rounds.eligibleDefault(db, arena, now, runtime)) return error.InterviewUnavailable;
    } else if (!try codes.exists(db,
        \\SELECT 1 FROM agent_accounts a JOIN agent_links l ON l.agent_id = a.runtime AND l.enabled = 1
        \\WHERE a.runtime = ?1 AND a.id = 'default:' || ?1 AND a.kind = 'login' AND a.home IS NULL
        \\  AND a.state IN ('active', 'unknown')
    , &.{.{ .text = runtime }})) return error.InterviewUnavailable;
    return work;
}

pub fn claim(db: sqlite.Db, round: Round, run_id: []const u8) !void {
    const changed = try codes.touched(db,
        \\UPDATE hire_interview_rounds SET run_id = ?3
        \\WHERE candidate_id = ?1 AND kind = ?2 AND run_id IS NULL AND settled_at IS NULL RETURNING candidate_id
    , &.{ .{ .text = round.candidate_id }, .{ .text = @tagName(round.kind) }, .{ .text = run_id } });
    if (changed != 1) return error.InterviewUnavailable;
}
