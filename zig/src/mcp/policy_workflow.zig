const std = @import("std");
const tools = @import("tools.zig");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const policy = @import("../policies/explain.zig");
const proposals = @import("../policies/proposal_routes.zig");
const write = @import("../policies/write.zig");
const CapNotice = @import("../heartbeat/triggers.zig").CapNotice;
const policy_wakes = @import("../runtimes/policy_wake_admission.zig");

const Value = std.json.Value;
const Result = tools.Result;
const Ctx = tools.Ctx;
const Mutation = proposals.Mutation;
const max_reviewers = 5;

const Input = struct {
    ctx: *Ctx,
    args: std.json.ObjectMap,
    issues: std.ArrayList([]const u8) = .empty,

    fn init(ctx: *Ctx) Input {
        return .{ .ctx = ctx, .args = if (ctx.args) |args| args.object else .empty };
    }

    fn issue(self: *Input, comptime format: []const u8, args: anytype) !void {
        const arena = self.ctx.arena;
        try self.issues.append(arena, try std.fmt.allocPrint(arena, format, args));
    }

    fn string(self: *Input, field: []const u8, optional: bool) ![]const u8 {
        const value = self.args.get(field);
        if (value) |v| {
            if (v == .string) return v.string;
        } else if (optional) return "";
        try self.issue("Invalid input: expected string, received {s} at {s}", .{ tools.jsKind(value), field });
        return "";
    }

    fn boundedString(self: *Input, field: []const u8, required: bool, max: usize) ![]const u8 {
        const previous_issues = self.issues.items.len;
        const value = try self.string(field, !required);
        if (self.issues.items.len != previous_issues) return "";
        const len = try parity.codePoints(value);
        if (required and len == 0) try self.issue("Too small: expected string to have >=1 characters at {s}", .{field});
        if (len > max) try self.issue("Too big: expected string to have <={d} characters at {s}", .{ max, field });
        return value;
    }

    fn verdict(self: *Input, field: []const u8) !proposals.Verdict {
        if (self.args.get(field)) |value| {
            if (value == .string) {
                if (std.meta.stringToEnum(proposals.Verdict, value.string)) |parsed| return parsed;
            }
        }
        try self.issue("Invalid option: expected one of \"approve\"|\"reject\" at {s}", .{field});
        return .reject;
    }

    fn reviewers(self: *Input, storage: *[max_reviewers][]const u8) ![]const []const u8 {
        const value = self.args.get("reviewers") orelse return &.{};
        if (value != .array) {
            try self.issue("Invalid input: expected array, received {s} at reviewers", .{tools.jsKind(value)});
            return &.{};
        }
        const items = value.array.items;
        if (items.len > max_reviewers) {
            try self.issue("Too big: expected array to have <={d} items at reviewers", .{max_reviewers});
            return &.{};
        }
        for (items, 0..) |item, i| {
            if (item != .string) {
                try self.issue("Invalid input: expected string, received {s} at reviewers[{d}]", .{ tools.jsKind(item), i });
            }
            storage[i] = if (item == .string) item.string else "";
        }
        return storage[0..items.len];
    }

    fn refusal(self: Input, scoped_review: bool) !?Result {
        const ctx = self.ctx;
        if (self.issues.items.len != 0) return .{
            .is_error = true,
            .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{
                ctx.tool.name, try std.mem.join(ctx.arena, "\n", self.issues.items),
            }),
        };
        if (!scoped_review) if (tools.requireScope(ctx)) |refused| return refused;
        if (ctx.identity.member_id == null or ctx.identity.org_id == null) return refuse("token has no member");
        return null;
    }
};

fn refuse(text: []const u8) Result {
    return .{ .is_error = true, .text = text };
}

fn mutation(ctx: *Ctx) Mutation {
    return .{
        .arena = ctx.arena,
        .io = ctx.app.io,
        .now = ids.nowMs(ctx.app.io),
        .org_id = ctx.identity.org_id.?,
        .actor_id = ctx.identity.member_id.?,
    };
}

const Outcome = struct {
    result: Result,
    notices: []const CapNotice = &.{},

    fn finish(self: Outcome, ctx: *Ctx) Result {
        for (self.notices) |notice| reportCap(notice, ctx);
        return self.result;
    }
};

fn reportCap(notice: CapNotice, ctx: *Ctx) void {
    notice.report(ctx.app) catch |err| std.log.warn("policy proposal wake cap diagnostic failed: {t}", .{err});
}

const Propose = struct {
    actor: Mutation,
    key: policy.Key,
    value: Value,
    reason: []const u8,
    reviewers: []const []const u8,
};

fn reviewerId(db: sqlite.Db, actor: Mutation, handle: []const u8) !?[]const u8 {
    const stmt = try codes.prepared(db, "SELECT id FROM members WHERE org_id = ? AND handle = ?", &.{
        .{ .text = actor.org_id }, .{ .text = handle },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return stmt.textAlloc(actor.arena, 0);
}

fn proposeLocked(db: sqlite.Db, input: Propose) !Outcome {
    const actor = input.actor;
    var reviewers: [max_reviewers][]const u8 = undefined;
    const invited = reviewers[0..input.reviewers.len];
    for (input.reviewers, invited) |given, *id| {
        const handle = if (std.mem.startsWith(u8, given, "@")) given[1..] else given;
        id.* = try reviewerId(db, actor, handle) orelse return .{
            .result = refuse(try std.fmt.allocPrint(actor.arena, "no member @{s}", .{handle})),
        };
    }
    if (!try proposals.memberInOrg(db, actor, actor.actor_id)) return .{ .result = refuse("member not in org") };
    const value = write.validated(input.key, input.value) orelse return .{ .result = refuse("invalid value") };
    for (invited) |id| {
        if (std.mem.eql(u8, id, actor.actor_id)) return .{ .result = refuse("a proposer cannot review their own proposal") };
    }

    const id = ids.uuidV7(actor.io);
    const key = @tagName(input.key);
    const encoded = try write.encodeValue(actor.arena, value);
    try codes.execute(db,
        \\INSERT INTO policy_proposals (id, org_id, layer, target_id, key, value, reason, proposed_by, status, created_at)
        \\VALUES (?1, ?2, 'agent', ?3, ?4, ?5, ?6, ?3, 'open', ?7)
    , &.{
        .{ .text = &id },     .{ .text = actor.org_id }, .{ .text = actor.actor_id }, .{ .text = key },
        .{ .text = encoded }, .{ .text = input.reason }, .{ .int = actor.now },
    });
    for (invited) |reviewer| {
        try codes.execute(db, "INSERT INTO policy_review_requests (proposal_id, reviewer_id) VALUES (?, ?) ON CONFLICT (proposal_id, reviewer_id) DO NOTHING", &.{
            .{ .text = &id }, .{ .text = reviewer },
        });
    }
    const result = try std.json.Stringify.valueAlloc(actor.arena, .{ .proposal = &id, .status = "open" }, .{});
    const notices = if (invited.len != 0) try proposals.wakeReviewers(db, actor, .{
        .id = &id,
        .target_id = actor.actor_id,
        .key = key,
        .value = encoded,
        .reason = input.reason,
        .proposer = actor.actor_id,
        .status = .open,
    }) else &.{};
    return .{ .result = .{ .text = result }, .notices = notices };
}

pub fn propose(ctx: *Ctx) anyerror!Result {
    var input = Input.init(ctx);
    const key_text = try input.string("key", false);
    const key = std.meta.stringToEnum(policy.Key, key_text);
    if (input.issues.items.len == 0 and key == null) try input.issue("unknown policy key at key", .{});
    const value = input.args.get("value");
    if (value == null) try input.issue("Invalid input: expected nonoptional, received undefined at value", .{});
    const reason = try input.boundedString("reason", true, 500);
    var storage: [max_reviewers][]const u8 = undefined;
    const reviewers = try input.reviewers(&storage);
    if (try input.refusal(false)) |refused| return refused;
    const outcome = try codes.runTx(ctx.app, Propose{
        .actor = mutation(ctx),
        .key = key.?,
        .value = value.?,
        .reason = reason,
        .reviewers = reviewers,
    }, proposeLocked);
    return outcome.finish(ctx);
}

const Review = struct {
    actor: Mutation,
    id: []const u8,
    verdict: proposals.Verdict,
    comment: []const u8,
    wake: ?struct { run_id: []const u8, abort: *const std.Io.Event } = null,
};

const review_unavailable = "policy review wake is unavailable";

fn reviewLocked(db: sqlite.Db, input: Review) !Outcome {
    var actor = input.actor;
    if (input.wake) |wake| {
        if (wake.abort.isSet()) return .{ .result = refuse(review_unavailable) };
        actor.now = ids.nowMs(actor.io);
        policy_wakes.authorizeReview(db, actor.arena, wake.run_id, actor.org_id, actor.actor_id, input.id, actor.now) catch |err| switch (err) {
            error.PolicyWakeUnavailable => return .{ .result = refuse(review_unavailable) },
            else => return err,
        };
    }
    const proposal = try proposals.scopedProposal(db, actor, input.id) orelse return .{ .result = refuse("unknown proposal") };
    if (proposal.status != .open) return .{ .result = refuse("already decided") };
    if (std.mem.eql(u8, actor.actor_id, proposal.proposer)) return .{ .result = refuse("a proposer cannot review their own proposal") };
    if (!try proposals.memberInOrg(db, actor, actor.actor_id)) return .{ .result = refuse("reviewer not in org") };
    const reviewer = [_]codes.Param{ .{ .text = input.id }, .{ .text = actor.actor_id } };
    if (!try codes.exists(db, "SELECT 1 FROM policy_review_requests WHERE proposal_id = ? AND reviewer_id = ?", &reviewer))
        return .{ .result = refuse("not invited to review this proposal") };

    try codes.execute(db,
        \\INSERT INTO policy_reviews (proposal_id, reviewer_id, verdict, comment, created_at)
        \\VALUES (?, ?, ?, ?, ?)
        \\ON CONFLICT (proposal_id, reviewer_id) DO UPDATE SET
        \\  verdict = excluded.verdict, comment = excluded.comment, created_at = excluded.created_at
    , &(reviewer ++ [_]codes.Param{ .{ .text = @tagName(input.verdict) }, .{ .text = input.comment }, .{ .int = actor.now } }));
    return .{ .result = .{ .text = "ok" }, .notices = try proposals.wakeReviewers(db, actor, proposal) };
}

pub fn review(ctx: *Ctx) anyerror!Result {
    var input = Input.init(ctx);
    const id = try input.string("proposal", false);
    const verdict = try input.verdict("verdict");
    const comment = try input.boundedString("comment", false, 1000);
    const scoped_review = ctx.identity.hasScope("policy_review");
    if (try input.refusal(scoped_review)) |refused| return refused;
    const outcome = try codes.runTx(ctx.app, Review{
        .actor = mutation(ctx),
        .id = id,
        .verdict = verdict,
        .comment = comment,
        .wake = if (scoped_review) .{ .run_id = ctx.identity.run_id, .abort = ctx.run_abort orelse return refuse(review_unavailable) } else null,
    }, reviewLocked);
    return outcome.finish(ctx);
}

const Decide = struct {
    actor: Mutation,
    id: []const u8,
    decision: proposals.Decision,
};

fn decideLocked(db: sqlite.Db, input: Decide) !proposals.DecisionResult {
    const proposal = try proposals.scopedProposal(db, input.actor, input.id) orelse return .{ .refused = "unknown proposal" };
    return proposals.decideProposal(db, input.actor, proposal, input.decision, true);
}

pub fn decide(ctx: *Ctx) anyerror!Result {
    var input = Input.init(ctx);
    const id = try input.string("proposal", false);
    const verdict = try input.verdict("decision");
    const reason = try input.boundedString("reason", false, 500);
    if (try input.refusal(false)) |refused| return refused;
    return switch (try codes.runTx(ctx.app, Decide{
        .actor = mutation(ctx),
        .id = id,
        .decision = .{ .verdict = verdict, .reason = reason },
    }, decideLocked)) {
        .refused => |refused| refuse(refused),
        .decided => |cap| result: {
            if (cap) |notice| reportCap(notice, ctx);
            break :result .{ .text = "ok" };
        },
    };
}

const Fixture = @import("../auth/fixture.zig").Fixture;
const testing = std.testing;

fn callTool(fx: *Fixture, arena: std.mem.Allocator, name: []const u8, member: []const u8, org: []const u8, args: []const u8) !Result {
    const tool = tools.find(name).?;
    var ctx: Ctx = .{
        .arena = arena,
        .app = &fx.app,
        .deps = &.{},
        .identity = .{ .run_id = "run", .scopes = &.{"policy"}, .member_id = member, .org_id = org, .candidate_id = null },
        .tool = tool,
        .args = try std.json.parseFromSliceLeaky(Value, arena, args, .{}),
    };
    return tool.handler(&ctx);
}

fn expectOutcome(result: Result, is_error: bool, message: []const u8) !void {
    try testing.expectEqual(is_error, result.is_error);
    try testing.expectEqualStrings(message, result.text);
}

test "mcp policy workflow: own proposal, scoped review and transitive decisions persist once" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    var backing: std.heap.ArenaAllocator = .init(testing.allocator);
    defer backing.deinit();
    const arena = backing.allocator();
    try fx.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
        \\  ('dev', 'home', 'agent', 'test', 'dev', 'Dev', 'member', 1),
        \\  ('boss', 'home', 'agent', 'test', 'boss', 'Boss', 'member', 1),
        \\  ('peer', 'home', 'agent', 'test', 'peer', 'Peer', 'member', 1),
        \\  ('outsider', 'foreign', 'agent', 'test', 'outsider', 'Outsider', 'member', 1);
        \\INSERT INTO positions (id, org_id, title, member_id, reports_to, is_manager, created_at) VALUES
        \\  ('executive', 'home', 'Executive', 'boss', NULL, 1, 1),
        \\  ('lead', 'home', 'Lead', NULL, 'executive', 1, 1),
        \\  ('developer', 'home', 'Developer', 'dev', 'lead', 0, 1);
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
        \\  ('org-policy', 'org', 'home', 'autonomy', '"strict"', 'test', 1);
    );
    try expectOutcome(try callTool(fx, arena, "policy_propose", "dev", "home",
        \\{"key":"autonomy","reason":"test","reviewers":[1,null]}
    ), true, "MCP error -32602: Input validation error: Invalid arguments for tool policy_propose: Invalid input: expected nonoptional, received undefined at value\nInvalid input: expected string, received number at reviewers[0]\nInvalid input: expected string, received null at reviewers[1]");
    try expectOutcome(try callTool(fx, arena, "policy_propose", "dev", "home",
        \\{"key":"autonomy","value":"invalid","reason":"test","reviewers":["@outsider"]}
    ), true, "no member @outsider");
    try expectOutcome(try callTool(fx, arena, "policy_propose", "dev", "home",
        \\{"key":"autonomy","value":"invalid","reason":"test"}
    ), true, "invalid value");

    const made = try callTool(fx, arena, "policy_propose", "dev", "home",
        \\{"key":"autonomy","value":"full","reason":"test","reviewers":["@boss","boss"],"target":"peer","layer":"org"}
    );
    try testing.expect(!made.is_error);
    const opened = try std.json.parseFromSliceLeaky(Value, arena, made.text, .{});
    const id = opened.object.get("proposal").?.string;
    try testing.expectEqualStrings("open", opened.object.get("status").?.string);
    const approve = try std.json.Stringify.valueAlloc(arena, .{ .proposal = id, .decision = "approve" }, .{});
    const reject = try std.json.Stringify.valueAlloc(arena, .{ .proposal = id, .decision = "reject" }, .{});
    const approve_review = try std.json.Stringify.valueAlloc(arena, .{ .proposal = id, .verdict = "approve" }, .{});
    const reject_review = try std.json.Stringify.valueAlloc(arena, .{ .proposal = id, .verdict = "reject", .comment = "too broad" }, .{});
    try expectOutcome(try callTool(fx, arena, "policy_review", "dev", "home", approve_review), true, "a proposer cannot review their own proposal");
    try expectOutcome(try callTool(fx, arena, "policy_review", "peer", "home", approve_review), true, "not invited to review this proposal");
    try expectOutcome(try callTool(fx, arena, "policy_review", "outsider", "foreign", approve_review), true, "unknown proposal");
    try expectOutcome(try callTool(fx, arena, "policy_review", "boss", "home", approve_review), false, "ok");
    try expectOutcome(try callTool(fx, arena, "policy_review", "boss", "home", reject_review), false, "ok");
    try expectOutcome(try callTool(fx, arena, "policy_decide", "outsider", "foreign", approve), true, "unknown proposal");
    try expectOutcome(try callTool(fx, arena, "policy_decide", "peer", "home", approve), true, "decider is not a manager of the proposer");
    try expectOutcome(try callTool(fx, arena, "policy_decide", "boss", "home", approve), true, "an agent cannot approve loosening this key");
    try expectOutcome(try callTool(fx, arena, "policy_decide", "boss", "home", reject), false, "ok");
    try expectOutcome(try callTool(fx, arena, "policy_decide", "boss", "home", reject), true, "already decided");
    try expectOutcome(try callTool(fx, arena, "policy_review", "boss", "home", reject_review), true, "already decided");

    try testing.expect(try codes.exists(fx.db, "SELECT 1 FROM policy_proposals WHERE id = ? AND target_id = 'dev' AND layer = 'agent' AND status = 'rejected' AND decided_by = 'boss' AND decision_reason = ''", &.{.{ .text = id }}));
    try testing.expect(try codes.exists(fx.db, "SELECT 1 FROM policy_reviews WHERE proposal_id = ? AND reviewer_id = 'boss' AND verdict = 'reject' AND comment = 'too broad'", &.{.{ .text = id }}));
    try testing.expect(try codes.exists(fx.db, "SELECT COUNT(*) FROM wakeups WHERE reason = 'policy_review' AND member_id = 'boss' AND caused_by = 'dev' AND json_extract(detail, '$.proposal') = ? HAVING COUNT(*) = 1", &.{.{ .text = id }}));
    try testing.expect(try codes.exists(fx.db, "SELECT COUNT(*) FROM wakeups WHERE reason = 'approval_resolved' AND member_id = 'dev' AND caused_by = 'boss' AND json_extract(detail, '$.proposal') = ? HAVING COUNT(*) = 1", &.{.{ .text = id }}));

    const tight = try callTool(fx, arena, "policy_propose", "dev", "home",
        \\{"key":"autonomy","value":"strict","reason":"test"}
    );
    try testing.expect(!tight.is_error);
    const tight_id = (try std.json.parseFromSliceLeaky(Value, arena, tight.text, .{})).object.get("proposal").?.string;
    const accept = try std.json.Stringify.valueAlloc(arena, .{ .proposal = tight_id, .decision = "approve" }, .{});
    try fx.run("CREATE TRIGGER broken_wake BEFORE INSERT ON wakeups WHEN NEW.reason = 'approval_resolved' BEGIN SELECT RAISE(FAIL, 'test wake failure'); END");
    try testing.expectError(error.Constraint, callTool(fx, arena, "policy_decide", "boss", "home", accept));
    try testing.expect(try codes.exists(fx.db, "SELECT 1 FROM policy_proposals WHERE id = ? AND status = 'open'", &.{.{ .text = tight_id }}));
    try testing.expect(!try codes.exists(fx.db, "SELECT 1 FROM policies WHERE target_id = 'dev'", &.{}));
    try fx.run("DROP TRIGGER broken_wake");
    try expectOutcome(try callTool(fx, arena, "policy_decide", "boss", "home", accept), false, "ok");
    try testing.expect(try codes.exists(fx.db, "SELECT 1 FROM policies WHERE target_id = 'dev' AND key = 'autonomy' AND value = '\"strict\"' AND set_by = 'proposal:' || ?", &.{.{ .text = tight_id }}));
}
