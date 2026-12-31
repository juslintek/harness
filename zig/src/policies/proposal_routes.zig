const std = @import("std");
const codes = @import("../auth/codes.zig");
const fail = @import("../orgs/fail.zig");
const guard = @import("../orgs/guard.zig");
const ids = @import("../ids.zig");
const log_text = @import("../logs/text.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const json = @import("../json.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const policy = @import("explain.zig");
const resolve = @import("resolve.zig");
const triggers = @import("../heartbeat/triggers.zig");
const wakes = @import("../heartbeat/repo.zig");
const write = @import("write.zig");

const Allocator = std.mem.Allocator;
pub const Status = enum { open, approved, rejected, withdrawn };
const Review = struct {
    reviewerId: []const u8,
    verdict: []const u8,
    comment: ?[]const u8,
};
const Proposal = struct {
    id: []const u8,
    orgId: []const u8,
    layer: []const u8 = "agent",
    targetId: []const u8,
    key: []const u8,
    value: std.json.Value,
    reason: []const u8,
    proposedBy: []const u8,
    status: []const u8,
    decidedBy: ?[]const u8,
    decisionReason: ?[]const u8,
    createdAt: i64,
    decidedAt: ?i64,
    reviewers: []const []const u8,
    reviews: []const Review,
};

fn statusFilter(arena: Allocator, query: []const u8) !?Status {
    const query_end = std.mem.findScalar(u8, query, '#') orelse query.len;
    var pairs = std.mem.splitScalar(u8, query[0..query_end], '&');
    var status: ?Status = null;
    while (pairs.next()) |pair| {
        const separator = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        const key = try middleware.percentDecode(arena, pair[0..separator]);
        if (key.len == 0) continue;
        if (!std.mem.eql(u8, key, "status")) return error.InvalidQuery;
        if (status != null) continue;
        if (separator == pair.len) return error.InvalidQuery;
        const value = try middleware.percentDecode(arena, pair[separator + 1 ..]);
        status = std.meta.stringToEnum(Status, value) orelse return error.InvalidQuery;
    }
    return status;
}

fn requiredText(stmt: sqlite.Stmt, arena: Allocator, column: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, column) orelse error.CorruptRow;
}

fn proposalReviewers(db: sqlite.Db, arena: Allocator, proposal_id: []const u8) ![]const []const u8 {
    const stmt = try db.prepare("SELECT reviewer_id FROM policy_review_requests WHERE proposal_id = ? ORDER BY reviewer_id");
    defer stmt.finalize();
    try stmt.bindText(1, proposal_id);
    var reviewers: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) try reviewers.append(arena, try requiredText(stmt, arena, 0));
    return reviewers.items;
}

fn proposalReviews(db: sqlite.Db, arena: Allocator, proposal_id: []const u8) ![]const Review {
    const stmt = try db.prepare("SELECT reviewer_id, verdict, comment FROM policy_reviews WHERE proposal_id = ? ORDER BY created_at, reviewer_id");
    defer stmt.finalize();
    try stmt.bindText(1, proposal_id);
    var reviews: std.ArrayList(Review) = .empty;
    while (try stmt.step()) {
        try reviews.append(arena, .{
            .reviewerId = try requiredText(stmt, arena, 0),
            .verdict = try requiredText(stmt, arena, 1),
            .comment = try stmt.textAlloc(arena, 2),
        });
    }
    return reviews.items;
}

const Request = struct {
    arena: Allocator,
    slug: []const u8,
    user_id: []const u8,
    query: []const u8,
};

fn listLocked(db: sqlite.Db, request: Request) !?[]Proposal {
    const arena = request.arena;
    const org = try orgs.orgBySlug(db, arena, request.slug) orelse return null;
    const member = try orgs.memberForUser(db, arena, org.id, request.user_id) orelse return null;
    if (!member.role.atLeast(.admin)) return error.Forbidden;
    const status = try statusFilter(arena, request.query);
    const columns = "SELECT id, target_id, key, value, reason, proposed_by, status, decided_by, decision_reason, created_at, decided_at FROM policy_proposals WHERE org_id = ?";
    const order = " ORDER BY created_at DESC, id DESC";
    const stmt = try db.prepare(if (status == null) columns ++ order else columns ++ " AND status = ?" ++ order);
    defer stmt.finalize();
    try stmt.bindText(1, org.id);
    if (status) |filter| try stmt.bindText(2, @tagName(filter));
    var proposals: std.ArrayList(Proposal) = .empty;
    while (try stmt.step()) {
        const id = try requiredText(stmt, arena, 0);
        const value = try parity.normalizeJsonSurrogates(arena, try requiredText(stmt, arena, 3));
        try proposals.append(arena, .{
            .id = id,
            .orgId = org.id,
            .targetId = try requiredText(stmt, arena, 1),
            .key = try requiredText(stmt, arena, 2),
            .value = try std.json.parseFromSliceLeaky(std.json.Value, arena, value, json.parse_options),
            .reason = try requiredText(stmt, arena, 4),
            .proposedBy = try requiredText(stmt, arena, 5),
            .status = try requiredText(stmt, arena, 6),
            .decidedBy = try stmt.textAlloc(arena, 7),
            .decisionReason = try stmt.textAlloc(arena, 8),
            .createdAt = stmt.int(9),
            .decidedAt = if (stmt.isNull(10)) null else stmt.int(10),
            .reviewers = try proposalReviewers(db, arena, id),
            .reviews = try proposalReviews(db, arena, id),
        });
    }
    return proposals.items;
}

pub fn list(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const proposals = codes.run(call.services.app, Request{
        .arena = call.res.arena,
        .slug = try middleware.percentDecode(call.res.arena, call.req.param("org") orelse ""),
        .user_id = actor.user_id,
        .query = call.req.url.query,
    }, listLocked) catch |err| switch (err) {
        error.InvalidQuery => return headers.sendError(call.res, 400, "invalid query"),
        error.Forbidden => return headers.sendError(call.res, 403, "forbidden"),
        else => return err,
    };
    try headers.sendJson(call.res, proposals orelse return headers.sendNotFoundJson(call.res));
}

pub const Verdict = enum {
    approve,
    reject,

    fn status(self: Verdict) Status {
        return switch (self) {
            .approve => .approved,
            .reject => .rejected,
        };
    }
};
pub const Decision = struct { verdict: Verdict, reason: []const u8 };
pub const DecisionResult = union(enum) { refused: []const u8, decided: ?triggers.CapNotice };

pub const Mutation = struct {
    arena: Allocator,
    io: std.Io,
    now: i64,
    org_id: []const u8,
    actor_id: []const u8,
};

pub const ScopedProposal = struct {
    id: []const u8,
    target_id: []const u8,
    key: []const u8,
    value: []const u8,
    reason: []const u8,
    proposer: []const u8,
    status: Status,
};

pub fn scopedProposal(db: sqlite.Db, ctx: Mutation, id: []const u8) !?ScopedProposal {
    const stmt = try codes.prepared(db, "SELECT target_id, key, value, reason, proposed_by, status FROM policy_proposals WHERE id = ? AND org_id = ?", &.{
        .{ .text = id }, .{ .text = ctx.org_id },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{
        .id = id,
        .target_id = try requiredText(stmt, ctx.arena, 0),
        .key = try requiredText(stmt, ctx.arena, 1),
        .value = try requiredText(stmt, ctx.arena, 2),
        .reason = try requiredText(stmt, ctx.arena, 3),
        .proposer = try requiredText(stmt, ctx.arena, 4),
        .status = std.meta.stringToEnum(Status, try requiredText(stmt, ctx.arena, 5)) orelse return error.CorruptRow,
    };
}

fn parseDecision(arena: Allocator, raw: []const u8) !Decision {
    const normalized = try parity.normalizeJsonSurrogates(arena, raw);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (parsed != .object) return error.InvalidBody;
    const obj = parsed.object;
    const decision = obj.get("decision") orelse return error.InvalidBody;
    if (decision != .string) return error.InvalidBody;
    const given_reason = obj.get("reason");
    if (obj.count() != @as(usize, if (given_reason == null) 1 else 2)) return error.InvalidBody;
    const reason = given_reason orelse std.json.Value{ .string = "" };
    if (reason != .string or (parity.codePoints(reason.string) catch return error.InvalidBody) > 2000)
        return error.InvalidBody;
    const verdict = std.meta.stringToEnum(Verdict, decision.string) orelse return error.InvalidBody;
    return .{ .verdict = verdict, .reason = reason.string };
}

const WakeDetail = struct {
    kind: ?[]const u8 = null,
    outcome: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    proposal: []const u8,
    excerpt: ?log_text.JsonText = null,
    cap: ?[]const u8 = null,
};

fn recordWake(db: sqlite.Db, ctx: Mutation, member: orgs.MemberRow, reason: wakes.Reason, detail: WakeDetail) !?triggers.CapNotice {
    const cap = try resolve.maxRunsPerHour(db, ctx.arena, member.id);
    const capped = try wakes.startedRunsSince(db, member.id, ctx.now - 3_600_000) >= cap;
    var fields = detail;
    if (capped) fields.cap = "hourly";
    try wakes.insertWake(db, ctx.io, .{
        .member_id = member.id,
        .reason = reason,
        .caused_by = ctx.actor_id,
        .detail = try std.json.Stringify.valueAlloc(ctx.arena, fields, .{ .emit_null_optional_fields = false }),
        .status = if (capped) .skipped else .pending,
        .now = ctx.now,
    });
    return if (capped) .{ .arena = ctx.arena, .member_id = member.id, .handle = member.handle, .cap = cap, .now = ctx.now } else null;
}

fn wakeMember(db: sqlite.Db, ctx: Mutation, member_id: []const u8) !?orgs.MemberRow {
    const member = try orgs.memberById(db, ctx.arena, member_id) orelse return null;
    if (member.kind != .agent or member.paused or !std.mem.eql(u8, member.orgId, ctx.org_id) or std.mem.eql(u8, member.id, ctx.actor_id)) return null;
    return member;
}

pub fn wakeReviewers(db: sqlite.Db, ctx: Mutation, proposal: ScopedProposal) ![]triggers.CapNotice {
    const proposer = try orgs.memberById(db, ctx.arena, proposal.proposer);
    const reason_json = try std.json.Stringify.valueAlloc(ctx.arena, proposal.reason, .{});
    const excerpt = try std.fmt.allocPrint(ctx.arena, "{s}: @{s} proposes {s} = {s} because {s}", .{
        proposal.id, if (proposer) |member| member.handle else "someone", proposal.key, proposal.value, reason_json,
    });
    const units = try log_text.toUtf16(ctx.arena, excerpt);
    var wake_ctx = ctx;
    wake_ctx.actor_id = proposal.proposer;
    const pending = try codes.prepared(db,
        \\SELECT request.reviewer_id FROM policy_review_requests request
        \\WHERE request.proposal_id = ?1
        \\  AND NOT EXISTS (SELECT 1 FROM policy_reviews review
        \\    WHERE review.proposal_id = ?1 AND review.reviewer_id = request.reviewer_id)
        \\  AND NOT EXISTS (SELECT 1 FROM wakeups w WHERE w.member_id = request.reviewer_id
        \\    AND w.reason = 'policy_review'
        \\    AND CASE WHEN json_valid(w.detail) THEN json_extract(w.detail, '$.proposal') END = ?1)
        \\ORDER BY request.reviewer_id
    , &.{.{ .text = proposal.id }});
    defer pending.finalize();

    var notices: std.ArrayList(triggers.CapNotice) = .empty;
    while (try pending.step()) {
        const member = try wakeMember(db, wake_ctx, try requiredText(pending, ctx.arena, 0)) orelse continue;
        if (try recordWake(db, wake_ctx, member, .policy_review, .{
            .proposal = proposal.id,
            .excerpt = log_text.JsonText{ .units = units[0..@min(units.len, 500)] },
        })) |notice| try notices.append(ctx.arena, notice);
    }
    return notices.items;
}

fn manages(db: sqlite.Db, ctx: Mutation, proposer: []const u8) !bool {
    return codes.exists(db,
        \\WITH RECURSIVE reports(position_id, depth) AS (
        \\  SELECT reports_to, 1 FROM positions WHERE member_id = ?1 AND org_id = ?3
        \\  UNION ALL
        \\  SELECT p.reports_to, r.depth + 1 FROM positions p JOIN reports r ON r.position_id = p.id
        \\  WHERE p.org_id = ?3 AND r.depth < 32
        \\)
        \\SELECT 1 FROM reports r JOIN positions p ON p.id = r.position_id
        \\WHERE p.member_id = ?2 AND p.org_id = ?3 AND p.is_manager = 1 LIMIT 1
    , &.{ .{ .text = proposer }, .{ .text = ctx.actor_id }, .{ .text = ctx.org_id } });
}

pub fn memberInOrg(db: sqlite.Db, ctx: Mutation, member_id: []const u8) !bool {
    return codes.exists(db, "SELECT 1 FROM members WHERE id = ? AND org_id = ?", &.{
        .{ .text = member_id }, .{ .text = ctx.org_id },
    });
}

pub fn decideProposal(db: sqlite.Db, ctx: Mutation, proposal: ScopedProposal, decision: Decision, by_agent: bool) !DecisionResult {
    if (proposal.status != .open) return .{ .refused = "already decided" };
    if (by_agent) {
        if (!try memberInOrg(db, ctx, ctx.actor_id)) return .{ .refused = "decider not in org" };
        if (!try manages(db, ctx, proposal.proposer)) return .{ .refused = "decider is not a manager of the proposer" };
    }

    if (decision.verdict == .approve) {
        const key = std.meta.stringToEnum(policy.Key, proposal.key) orelse return .{ .refused = "unknown key" };
        const target: write.Target = .{ .layer = .agent, .id = proposal.target_id, .key = key };
        const target_ctx = try write.orgContext(db, ctx.arena, ctx.org_id, target) orelse return .{ .refused = "unknown target" };
        const normalized = try parity.normalizeJsonSurrogates(ctx.arena, proposal.value);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, normalized, json.parse_options);
        if (by_agent and key == .autonomy) {
            const proposer_ctx = if (std.mem.eql(u8, proposal.proposer, proposal.target_id)) target_ctx else try write.orgContext(db, ctx.arena, ctx.org_id, .{ .layer = .agent, .id = proposal.proposer, .key = key }) orelse
                return .{ .refused = "member not in org" };
            const current = try policy.list(db, ctx.arena, proposer_ctx, .{ .key = proposal.key });
            if ((policy.autonomyRank(value) orelse -1) < (policy.autonomyRank(current[0].value) orelse -1))
                return .{ .refused = "an agent cannot approve loosening this key" };
        }
        const setter = try std.fmt.allocPrint(ctx.arena, "proposal:{s}", .{proposal.id});
        if (try write.set(db, ctx.arena, ctx.io, ctx.now, target, target_ctx, value, setter)) |reason|
            return .{ .refused = reason };
    }
    const status = @tagName(decision.verdict.status());
    try codes.execute(db, "UPDATE policy_proposals SET status = ?, decided_by = ?, decision_reason = ?, decided_at = ? WHERE id = ? AND org_id = ? AND status = 'open'", &.{
        .{ .text = status }, .{ .text = ctx.actor_id }, .{ .text = decision.reason },
        .{ .int = ctx.now }, .{ .text = proposal.id },  .{ .text = ctx.org_id },
    });
    const member = try wakeMember(db, ctx, proposal.proposer) orelse return .{ .decided = null };
    return .{ .decided = try recordWake(db, ctx, member, .approval_resolved, .{
        .kind = "policy",
        .outcome = status,
        .reason = decision.reason,
        .proposal = proposal.id,
    }) };
}

fn decideLocked(db: sqlite.Db, args: guard.Args([]const u8)) !DecisionResult {
    const scope = try guard.resolveOrg(db, args.ctx, args.slug, .admin);
    try guard.needStepUp(args.ctx);
    const ctx: Mutation = .{
        .arena = args.ctx.arena,
        .io = args.ctx.io,
        .now = args.ctx.now,
        .org_id = scope.org.id,
        .actor_id = args.ctx.actor.user_id,
    };
    const proposal = try scopedProposal(db, ctx, args.id) orelse return error.NotFound;
    const decision = try parseDecision(ctx.arena, try guard.bodyOf([]const u8, args));
    return decideProposal(db, ctx, proposal, decision, false);
}

pub fn decide(call: *routes.Call) anyerror!void {
    const app = call.services.app;
    const arena = call.res.arena;
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const args: guard.Args([]const u8) = .{
        .ctx = .{ .arena = arena, .actor = actor, .io = app.io, .now = ids.nowMs(app.io) },
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .id = try middleware.percentDecode(arena, call.req.param("id") orelse ""),
        .body = call.req.body(),
    };
    const result = fail.inTx(app, args, decideLocked) catch |err| return fail.send(call.res, err);
    switch (result) {
        .refused => |reason| return headers.sendError(call.res, 409, reason),
        .decided => |cap| if (cap) |notice| notice.report(app) catch |err|
            std.log.warn("policy proposal wake cap diagnostic failed: {t}", .{err}),
    }
    try headers.sendJson(call.res, guard.Ok{});
}
