//! The tool table and its handlers. One
//! comptime table of `{name, scope, handler}` feeds `tools/call` and the guard's allowlist;
//! `tools/list` serves `contract/mcp-tools.json` and a test pins the table to its names and scopes.
const std = @import("std");
const app_mod = @import("../app.zig");
const approvals = @import("../guard/approvals.zig");
const limits = @import("../guard/limits.zig");
const board = @import("../board/repo.zig");
const chat = @import("../chat/repo.zig");
const codes = @import("../auth/codes.zig");
const copy_lease = @import("../federation/copy_lease.zig");
const heartbeat = @import("../heartbeat/triggers.zig");
const hire_decide = @import("../hiring/mcp_decide.zig");
const hire_list = @import("../hiring/mcp_list.zig");
const hire_request = @import("../hiring/mcp_request.zig");
const interview_answer = @import("../hiring/interview_answer.zig");
const memory_tool = @import("memory.zig");
const lesson_propose = @import("../memory/lesson_propose.zig");
const lesson_review = @import("lesson_review.zig");
const reviewer_tools = @import("../hiring/reviewer_tools.zig");
const ids = @import("../ids.zig");
const manager = @import("../runtimes/manager.zig");
const org_access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const estimates = @import("../tracking/estimates.zig");
const profile_body = @import("../profiles/body.zig");
const profiles = @import("../profiles/repo.zig");
const profile_get = @import("profile_get.zig");
const policy_get = @import("policy_get.zig");
const policy_workflow = @import("policy_workflow.zig");
const sqlite = @import("../db/sqlite.zig");
const board_routes = @import("../board/routes.zig");
const task_get = @import("task_get.zig");
const task_delegate = @import("task_delegate.zig");
const team_roster = @import("team_roster.zig");
const tokens = @import("tokens.zig");
const LocalGrant = @import("local_routes.zig").Grant;

const App = app_mod.App;
const State = app_mod.State;

/// `MAX_REPORT_CHARS`.
pub const max_report_chars = 4000;

/// `McpDeps` of server.ts. `on_report` is `onReport`; without it a report is a plain events row, as
/// in a server that has no logs slice yet.
pub const Deps = struct {
    ctx: ?*anyopaque = null,
    on_report: ?*const fn (ctx: ?*anyopaque, run_id: []const u8, text: []const u8) anyerror!void = null,
    chat_post_ctx: ?*anyopaque = null,
    on_chat_post: ?*const fn (ctx: ?*anyopaque, event: chat.MessagePosted) void = null,
    task_change_ctx: ?*anyopaque = null,
    on_task_change: ?*const fn (ctx: ?*anyopaque, change: heartbeat.TaskChange) void = null,
    hiring_agents: ?*@import("../agents/routes.zig").Ctx = null,
    hiring_interview: ?@import("../hiring/write.zig").Interview = null,
    copy_leases: ?copy_lease.Context = null,
    laya_client: ?*@import("../laya/client.zig").Client = null,
    memory_change_ctx: ?*anyopaque = null,
    on_memory_change: ?*const fn (ctx: ?*anyopaque, org_id: []const u8) void = null,
};

pub const Result = struct {
    text: []const u8,
    is_error: bool = false,
};

pub const Ctx = struct {
    arena: std.mem.Allocator,
    app: *App,
    deps: *const Deps,
    identity: tokens.Identity,
    local_grant: ?LocalGrant = null,
    tool: *const Tool,
    /// `params.arguments` of the call, or null when it was absent (`args ?? {}` in the SDK).
    args: ?std.json.Value,
    home: ?[]const u8 = null,
    run_abort: ?*const std.Io.Event = null,
};

pub const Handler = *const fn (ctx: *Ctx) anyerror!Result;

pub const Tool = struct {
    name: []const u8,
    /// The scope the handler demands first thing; null for `whoami`.
    scope: ?[]const u8,
    candidate_scope: ?[]const u8 = null,
    requires_reports: bool = false,
    handler: Handler,

    fn scopeFor(tool: Tool, identity: tokens.Identity) ?[]const u8 {
        return if (identity.candidate_id != null) tool.candidate_scope orelse tool.scope else tool.scope;
    }
};

/// The refusal every scoped tool opens with. Null means the token holds the scope.
pub fn requireScope(ctx: *const Ctx) ?Result {
    const scope = ctx.tool.scopeFor(ctx.identity) orelse return null;
    if (ctx.identity.hasScope(scope)) return null;
    return .{ .is_error = true, .text = std.fmt.allocPrint(ctx.arena, "token lacks {s} scope", .{scope}) catch "token lacks scope" };
}

fn grantRefusal(grant: LocalGrant, db: sqlite.Db, arena: std.mem.Allocator, io: std.Io, name: []const u8) !?Result {
    const reason = try grant.refusal(db, arena, io, name) orelse return null;
    return .{ .is_error = true, .text = reason };
}

fn lessonPropose(ctx: *Ctx) anyerror!Result {
    const hash = ctx.identity.verified_hash orelse return .{ .is_error = true, .text = "run token is no longer valid" };
    const classifier = if (ctx.deps.laya_client) |client| lesson_propose.Classifier.fromClient(client) else null;
    const outcome = try lesson_propose.run(ctx, &hash, classifier);
    if (outcome.event) |event| {
        if (ctx.deps.on_memory_change) |publish| publish(ctx.deps.memory_change_ctx, event.org_id);
    }
    return outcome.result;
}

/// Sorted by name, as the dump is. `contract/mcp-tools.json` is the source of the names and scopes.
pub const table = [_]Tool{
    .{ .name = "approvals_decide", .scope = "approvals_decide", .handler = approvalsDecide },
    .{ .name = "approvals_list", .scope = "approvals_decide", .handler = approvalsList },
    .{ .name = "board_list", .scope = "board", .handler = boardList },
    .{ .name = "chat_channels", .scope = "chat", .handler = chatChannels },
    .{ .name = "chat_dm", .scope = "chat", .handler = chatDm },
    .{ .name = "chat_post", .scope = "chat", .handler = chatPost },
    .{ .name = "chat_read", .scope = "chat", .handler = chatRead },
    .{ .name = "hire_decide", .scope = "hiring", .handler = hireDecide },
    .{ .name = "hire_list", .scope = "hiring", .handler = hireList },
    .{ .name = "hire_request", .scope = "hiring", .handler = hire_request.run },
    .{ .name = "interview_answer", .scope = "interview", .handler = interviewAnswer },
    .{ .name = "interview_ask", .scope = "hiring", .handler = interviewAsk },
    .{ .name = "interview_pass", .scope = "hiring", .handler = interviewPass },
    .{ .name = "interview_score", .scope = "hiring", .handler = interviewScore },
    .{ .name = "lesson_propose", .scope = "memory", .handler = lessonPropose },
    .{ .name = "lesson_review", .scope = "memory", .handler = lesson_review.run },
    .{ .name = "memory", .scope = "memory", .handler = memory_tool.run },
    .{ .name = "policy_decide", .scope = "policy", .handler = policy_workflow.decide },
    .{ .name = "policy_get", .scope = "policy", .handler = policyGet },
    .{ .name = "policy_propose", .scope = "policy", .handler = policy_workflow.propose },
    .{ .name = "policy_review", .scope = "policy", .handler = policy_workflow.review },
    .{ .name = "profile_card_submit", .scope = "profile", .candidate_scope = "interview", .handler = profileCardSubmit },
    .{ .name = "profile_get", .scope = "profile", .handler = profileGet },
    .{ .name = "report", .scope = "report", .handler = report },
    .{ .name = "task_checkout", .scope = "board", .handler = taskCheckout },
    .{ .name = "task_comment", .scope = "board", .handler = taskComment },
    .{ .name = "task_create", .scope = "board", .handler = taskCreate },
    .{ .name = "task_delegate", .scope = "board", .requires_reports = true, .handler = task_delegate.run },
    .{ .name = "task_depend", .scope = "board", .handler = taskDepend },
    .{ .name = "task_estimate", .scope = "board", .handler = taskEstimate },
    .{ .name = "task_get", .scope = "board", .handler = taskGet },
    .{ .name = "task_move", .scope = "board", .handler = taskMove },
    .{ .name = "task_release", .scope = "board", .handler = taskRelease },
    .{ .name = "task_update", .scope = "board", .handler = taskUpdate },
    .{ .name = "team_roster", .scope = "board", .requires_reports = true, .handler = teamRoster },
    .{ .name = "whoami", .scope = null, .handler = whoami },
};

pub fn find(name: []const u8) ?*const Tool {
    for (&table) |*tool| if (std.mem.eql(u8, tool.name, name)) return tool;
    return null;
}

fn teamRoster(ctx: *Ctx) anyerror!Result {
    if (requireScope(ctx)) |refused| return refused;
    const member_id = ctx.identity.member_id orelse return .{ .is_error = true, .text = "token has no member" };
    const org_id = ctx.identity.org_id orelse return .{ .is_error = true, .text = "token has no member" };
    return .{ .text = try team_roster.list(ctx.arena, ctx.app, org_id, member_id) };
}

fn hireDecide(ctx: *Ctx) anyerror!Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    var issues: std.ArrayList([]const u8) = .empty;
    const hire = try interviewString(ctx.arena, &issues, args, "hire");
    const candidate = try interviewString(ctx.arena, &issues, args, "candidate");
    const reason = try taskStringArg(ctx.arena, &issues, "reason", args.get("reason"), false, 500) orelse "";
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    const wake: ?hire_decide.DecisionWake = if (ctx.identity.hasScope("hiring_decide")) .{
        .run_id = ctx.identity.run_id,
        .abort = ctx.run_abort orelse return .{ .is_error = true, .text = hire_decide.unavailable },
    } else null;
    if (wake == null) if (requireScope(ctx)) |refused| return refused;
    if (ctx.identity.candidate_id != null) return no_member;
    if (ctx.identity.hasScope("hiring_review")) return .{ .is_error = true, .text = "not allowed to decide" };
    const decision = try hire_decide.run(ctx.app, .{
        .arena = ctx.arena,
        .io = ctx.app.io,
        .org_id = ctx.identity.org_id orelse return no_member,
        .member_id = ctx.identity.member_id orelse return no_member,
        .hire_id = hire,
        .wake = wake,
        .decision = .{ .candidate = if (std.mem.eql(u8, candidate, "none")) null else candidate, .reason = reason },
    });
    return switch (decision) {
        .failure => |message| .{ .is_error = true, .text = message },
        .ok => |member| .{ .text = try std.json.Stringify.valueAlloc(ctx.arena, .{ .ok = true, .member = member }, .{}) },
    };
}

fn hireList(ctx: *Ctx) anyerror!Result {
    if (requireScope(ctx)) |refused| return refused;
    const listed = try hire_list.list(ctx.arena, ctx.app, ctx.identity.member_id, ctx.identity.org_id);
    return .{ .text = listed.text, .is_error = listed.is_error };
}

fn interviewAnswer(ctx: *Ctx) anyerror!Result {
    var issues: std.ArrayList([]const u8) = .empty;
    var values: [2]?[]const u8 = undefined;
    inline for (.{ "question", "answer" }, 0..) |field, i| {
        const value = if (ctx.args) |args| args.object.get(field) else null;
        if (value) |argument| {
            values[i] = try taskStringArg(ctx.arena, &issues, field, argument, i == 1, if (i == 1) 2000 else null);
        } else {
            values[i] = null;
            try issues.append(ctx.arena, "Invalid input: expected string, received undefined at " ++ field);
        }
    }
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    if (requireScope(ctx)) |refused| return refused;
    const unbound: Result = .{ .is_error = true, .text = "token has no candidate" };
    const candidate_id = ctx.identity.candidate_id orelse return unbound;
    const org_id = ctx.identity.org_id orelse return unbound;
    const outcome = try interview_answer.record(ctx.app, .{
        .question_id = values[0].?,
        .candidate_id = candidate_id,
        .org_id = org_id,
        .run_id = ctx.identity.run_id,
        .body = values[1].?,
    });
    return interviewAnswerResult(outcome);
}

fn interviewAsk(ctx: *Ctx) anyerror!Result {
    return interviewReview(ctx, .ask);
}

fn interviewPass(ctx: *Ctx) anyerror!Result {
    return interviewReview(ctx, .pass);
}

fn interviewScore(ctx: *Ctx) anyerror!Result {
    return interviewReview(ctx, .score);
}

fn interviewString(
    arena: std.mem.Allocator,
    issues: *std.ArrayList([]const u8),
    args: std.json.ObjectMap,
    comptime field: []const u8,
) ![]const u8 {
    if (!args.contains(field)) try issues.append(arena, "Invalid input: expected string, received undefined at " ++ field);
    return try taskStringArg(arena, issues, field, args.get(field), false, null) orelse "";
}

fn interviewRating(
    arena: std.mem.Allocator,
    issues: *std.ArrayList([]const u8),
    args: std.json.ObjectMap,
    comptime field: []const u8,
) !i64 {
    if (!args.contains(field)) try issues.append(arena, "Invalid input: expected number, received undefined at " ++ field);
    return @intCast(try boundedIntegerArg(arena, issues, field, args.get(field), .{ .inclusive = 1 }, 5, 0));
}

fn interviewReview(ctx: *Ctx, comptime action: std.meta.Tag(reviewer_tools.Action)) !Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    var issues: std.ArrayList([]const u8) = .empty;
    const hire = try interviewString(ctx.arena, &issues, args, "hire");
    const input: reviewer_tools.Action = switch (action) {
        .ask => .{ .ask = .{
            .candidate = try interviewString(ctx.arena, &issues, args, "candidate"),
            .question = try interviewString(ctx.arena, &issues, args, "question"),
        } },
        .pass => .pass,
        .score => .{ .score = .{
            .candidate = try interviewString(ctx.arena, &issues, args, "candidate"),
            .card = .{
                .fit = try interviewRating(ctx.arena, &issues, args, "fit"),
                .depth = try interviewRating(ctx.arena, &issues, args, "depth"),
                .honesty = try interviewRating(ctx.arena, &issues, args, "honesty"),
                .notes = try taskStringArg(ctx.arena, &issues, "notes", args.get("notes"), false, 1000) orelse "",
            },
        } },
    };
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    const assigned_review = ctx.identity.hasScope("hiring_review");
    if (ctx.identity.hasScope("hiring_decide")) return .{ .is_error = true, .text = "token lacks hiring scope" };
    if (!assigned_review) if (requireScope(ctx)) |refused| return refused;
    reviewer_tools.run(ctx.app, .{
        .arena = ctx.arena,
        .io = ctx.app.io,
        .org_id = ctx.identity.org_id orelse return no_member,
        .member_id = ctx.identity.member_id orelse return no_member,
        .hire_id = hire,
        .reviewer_run_id = if (assigned_review) ctx.identity.run_id else null,
        .action = input,
    }) catch |err| return .{ .is_error = true, .text = switch (err) {
        error.UnknownHire => "unknown hire",
        error.NoLiveMember => return no_member,
        error.FollowupsClosed => "follow-ups are not open",
        error.NotReviewer => "not a reviewer of this request",
        error.UnknownCandidate => "unknown candidate",
        error.InvalidQuestion => "question must be 1 to 1000 characters",
        error.AlreadyAsked => "already asked this candidate",
        error.CandidateCannotBeScored => "candidate cannot be scored now",
        error.NotAllowedToScore => "not allowed to score this request",
        error.ReviewerUnavailable => "reviewer wake is unavailable",
        else => return err,
    } };
    return .{ .text = "ok" };
}

fn interviewAnswerResult(outcome: interview_answer.Outcome) Result {
    return switch (outcome) {
        .recorded => .{ .text = "ok" },
        .unknown_question => .{ .is_error = true, .text = "unknown question" },
        .other_candidate => .{ .is_error = true, .text = "question is for another candidate" },
        .closed => .{ .is_error = true, .text = "interview is closed" },
    };
}

fn profileCardSubmit(ctx: *Ctx) anyerror!Result {
    const value = if (ctx.args) |args| args.object.get("card") else null;
    if (value == null or value.? != .object) return invalidArguments(
        ctx.arena,
        ctx.tool.name,
        try std.fmt.allocPrint(ctx.arena, "Invalid input: expected record, received {s}", .{jsKind(value)}),
        "card",
    );
    if (requireScope(ctx)) |refused| return refused;
    return ctx.app.withLock(ctx, submitProfileCardLocked);
}

fn submitProfileCardLocked(ctx: *Ctx, state: *State) !Result {
    const db = try dbOf(state);
    if (ctx.identity.candidate_id) |candidate_id| {
        const org_id = ctx.identity.org_id orelse return .{ .is_error = true, .text = "token has no candidate" };
        return db.transaction(CandidateCard{ .ctx = ctx, .candidate_id = candidate_id, .org_id = org_id }, submitCandidateCard);
    }

    const member_id = ctx.identity.member_id orelse return no_member;
    const org_id = ctx.identity.org_id orelse return no_member;
    const not_agent: Result = .{ .is_error = true, .text = "not an agent member" };
    const member = (try orgs.memberById(db, ctx.arena, member_id)) orelse return not_agent;
    if (!std.mem.eql(u8, member.orgId, org_id)) return not_agent;
    const profile = profiles.ensure(db, ctx.arena, ctx.app.io, member) catch |err| switch (err) {
        error.NotAgentMember => return not_agent,
        error.NoProfile => return .{ .is_error = true, .text = "no profile" },
        else => return err,
    };
    var issues = profile_body.CardIssues{ .arena = ctx.arena };
    const card = try profile_body.card(ctx.args.?.object.get("card").?, &issues) orelse return invalidProfileCard(issues);
    try profiles.storeCard(db, ctx.arena, profile, card, ids.nowMs(ctx.app.io));
    return .{ .text = "ok" };
}

const CandidateCard = struct { ctx: *Ctx, candidate_id: []const u8, org_id: []const u8 };

fn submitCandidateCard(args: CandidateCard, db: sqlite.Db) !Result {
    const ctx = args.ctx;
    const target = (try interview_answer.cardTarget(db, ctx.arena, args.candidate_id, args.org_id)) orelse
        return .{ .is_error = true, .text = "interview is closed" };
    var issues = profile_body.CardIssues{ .arena = ctx.arena };
    const card = try profile_body.card(ctx.args.?.object.get("card").?, &issues) orelse return invalidProfileCard(issues);
    const now = ids.nowMs(ctx.app.io);
    const question_id = target.question_id orelse return interviewAnswerResult(.unknown_question);
    const outcome = try interview_answer.recordInTransaction(db, .{
        .question_id = question_id,
        .candidate_id = args.candidate_id,
        .org_id = args.org_id,
        .run_id = ctx.identity.run_id,
        .body = "card submitted",
    }, now);
    if (outcome != .recorded) return interviewAnswerResult(outcome);
    try profiles.storeCardInTransaction(db, ctx.arena, target.profile_id, args.org_id, card, now);
    return .{ .text = "ok" };
}

fn invalidProfileCard(issues: profile_body.CardIssues) !Result {
    const joined = try std.mem.join(issues.arena, "; ", issues.items.items);
    return .{ .text = try std.fmt.allocPrint(issues.arena, "invalid card: {s}", .{joined}), .is_error = true };
}

fn profileGet(ctx: *Ctx) anyerror!Result {
    const handle = if (ctx.args) |args| args.object.get("handle") else null;
    if (handle) |value| if (value != .string) {
        return invalidArguments(ctx.arena, ctx.tool.name, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s}", .{jsKind(value)}), "handle");
    };
    if (requireScope(ctx)) |refused| return refused;
    if (ctx.identity.member_id == null or ctx.identity.org_id == null) return .{ .is_error = true, .text = "token has no member" };
    const result = try profile_get.get(ctx.arena, ctx.app.io, ctx.app, ctx.identity.member_id, ctx.identity.org_id, if (handle) |value| value.string else null);
    return .{ .text = result.text, .is_error = result.is_error };
}

fn policyGet(ctx: *Ctx) anyerror!Result {
    const key_value = if (ctx.args) |args| args.object.get("key") else null;
    if (key_value) |value| {
        if (value != .string) return invalidArguments(ctx.arena, ctx.tool.name, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s}", .{jsKind(value)}), "key");
        if (!policy_get.isKey(value.string)) return invalidArguments(ctx.arena, ctx.tool.name, "unknown policy key", "key");
    }
    if (requireScope(ctx)) |refused| return refused;
    if (ctx.identity.member_id == null or ctx.identity.org_id == null) return .{ .is_error = true, .text = "token has no member" };
    return .{ .text = try policy_get.get(ctx.arena, ctx.app, ctx.identity.member_id.?, ctx.identity.org_id.?, if (key_value) |value| value.string else null) };
}

/// How zod words the type it got: `typeof`, with null and array told apart.
pub fn jsKind(value: ?std.json.Value) []const u8 {
    const v = value orelse return "undefined";
    return switch (v) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// What the SDK's `validateToolInput` throws, as the text of the error result.
pub fn invalidArguments(arena: std.mem.Allocator, tool: []const u8, message: []const u8, path: []const u8) !Result {
    return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s} at {s}", .{ tool, message, path }),
    };
}

// ---- whoami ----

const Member = struct { id: []const u8, handle: []const u8, org_id: []const u8, role: []const u8 };
const Position = struct { title: []const u8, is_manager: bool };
const WhoamiData = struct { member: ?Member, positions: []const Position };

fn dbOf(state: *State) !sqlite.Db {
    return .{ .handle = state.db orelse return error.NoDatabase };
}

const WhoamiArgs = struct { arena: std.mem.Allocator, member_id: ?[]const u8 };

/// `getMember` and the member's rows of `listPositions` (org order: created_at, id).
fn whoamiLocked(args: *const WhoamiArgs, state: *State) !WhoamiData {
    const member_id = args.member_id orelse return .{ .member = null, .positions = &.{} };
    const db = try dbOf(state);
    const stmt = try db.prepare("SELECT id, handle, org_id, role FROM members WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, member_id);
    if (!try stmt.step()) return .{ .member = null, .positions = &.{} };
    const member: Member = .{
        .id = (try stmt.textAlloc(args.arena, 0)).?,
        .handle = (try stmt.textAlloc(args.arena, 1)).?,
        .org_id = (try stmt.textAlloc(args.arena, 2)).?,
        .role = (try stmt.textAlloc(args.arena, 3)).?,
    };
    const rows = try db.prepare("SELECT title, is_manager FROM positions WHERE org_id = ? AND member_id = ? ORDER BY created_at, id");
    defer rows.finalize();
    try rows.bindText(1, member.org_id);
    try rows.bindText(2, member.id);
    var positions: std.ArrayList(Position) = .empty;
    while (try rows.step()) {
        try positions.append(args.arena, .{ .title = (try rows.textAlloc(args.arena, 0)).?, .is_manager = rows.int(1) != 0 });
    }
    return .{ .member = member, .positions = positions.items };
}

fn whoami(ctx: *Ctx) anyerror!Result {
    const data = try ctx.app.withLock(&WhoamiArgs{ .arena = ctx.arena, .member_id = ctx.identity.member_id }, whoamiLocked);
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try jw.beginObject();
    try jw.objectField("runId");
    try jw.write(ctx.identity.run_id);
    try jw.objectField("scopes");
    try jw.write(ctx.identity.scopes);
    if (data.member) |member| {
        try jw.objectField("member");
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(member.id);
        try jw.objectField("handle");
        try jw.write(member.handle);
        try jw.objectField("orgId");
        try jw.write(member.org_id);
        try jw.objectField("role");
        try jw.write(member.role);
        try jw.objectField("positions");
        try jw.beginArray();
        for (data.positions) |position| {
            try jw.beginObject();
            try jw.objectField("title");
            try jw.write(position.title);
            try jw.objectField("isManager");
            try jw.write(position.is_manager);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endObject();
    return .{ .text = out.written() };
}

const BoardListArgs = struct {
    arena: std.mem.Allocator,
    member_id: []const u8,
    org_id: []const u8,
    project: ?[]const u8,
    status: ?[]const u8,
    mine: bool,
    cursor: u64,
    limit: usize,
    grant: ?LocalGrant,
};

fn visibleProjects(db: sqlite.Db, arena: std.mem.Allocator, org_id: []const u8, member_id: []const u8) ![]const orgs.ProjectRow {
    const projects = try orgs.projects(db, arena, org_id);
    var visible: std.ArrayList(orgs.ProjectRow) = .empty;
    for (projects) |project| {
        if (try org_access.projectAccess(db, arena, .{ .member = member_id }, project.id) != .none) {
            try visible.append(arena, project);
        }
    }
    return visible.items;
}

const ProjectResolution = union(enum) { found: orgs.ProjectRow, refused: Result };

fn projectByReference(arena: std.mem.Allocator, visible: []const orgs.ProjectRow, ref: []const u8) !ProjectResolution {
    for (visible) |project| {
        if (std.mem.eql(u8, project.id, ref)) return .{ .found = project };
    }
    var match: ?orgs.ProjectRow = null;
    for (visible) |project| {
        if (!std.mem.eql(u8, project.key, ref)) continue;
        if (match != null) return .{ .refused = .{
            .is_error = true,
            .text = try std.fmt.allocPrint(arena, "project key {s} matches more than one project, use the project id", .{ref}),
        } };
        match = project;
    }
    if (match) |project| return .{ .found = project };
    return .{ .refused = .{ .is_error = true, .text = try std.fmt.allocPrint(arena, "project not found: {s}", .{ref}) } };
}

fn boardListLocked(args: *const BoardListArgs, state: *State) !Result {
    const db = try dbOf(state);
    if (args.grant) |grant| if (try grantRefusal(grant, db, args.arena, state.io, "board_list")) |refused| return refused;
    const visible = try visibleProjects(db, args.arena, args.org_id, args.member_id);
    var single: [1]orgs.ProjectRow = undefined;
    const selected = if (args.project) |ref| match: {
        single[0] = switch (try projectByReference(args.arena, visible, ref)) {
            .found => |project| project,
            .refused => |refusal| return refusal,
        };
        break :match &single;
    } else visible;
    if (args.grant) |grant| try grant.attribute(db, args.arena, state.io, "board_list");

    var tasks: std.ArrayList(task_get.CompactTask) = .empty;
    var remaining = args.cursor;
    var next: ?u64 = null;
    for (selected) |project| {
        const rows = try board.tasks(db, args.arena, project.id, args.status, if (args.mine) args.member_id else null);
        const skip = @min(remaining, rows.len);
        remaining -= skip;
        for (rows[@intCast(skip)..]) |row| {
            if (tasks.items.len == args.limit) {
                next = args.cursor + args.limit;
                break;
            }
            try tasks.append(args.arena, task_get.CompactTask.fromRow(row));
        }
        if (next != null) break;
    }
    const json = if (next) |cursor|
        try std.json.Stringify.valueAlloc(args.arena, .{ .tasks = tasks.items, .next = cursor }, .{})
    else
        try std.json.Stringify.valueAlloc(args.arena, .{ .tasks = tasks.items }, .{});
    return .{ .text = json };
}

const BoardStatus = enum { backlog, todo, in_progress, in_review, done, blocked, cancelled };
pub const max_safe_integer = 9007199254740991;

const IntegerMinimum = union(enum) { inclusive: u64, positive };

pub fn boundedIntegerArg(
    arena: std.mem.Allocator,
    issues: *std.ArrayList([]const u8),
    comptime field: []const u8,
    value: ?std.json.Value,
    comptime min: IntegerMinimum,
    comptime max: u64,
    default: u64,
) !u64 {
    const argument = value orelse return default;
    const number: f64 = switch (argument) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |n| try std.fmt.parseFloat(f64, n),
        else => {
            try issues.append(arena, try std.fmt.allocPrint(arena, "Invalid input: expected number, received {s} at " ++ field, .{jsKind(argument)}));
            return default;
        },
    };
    if (!std.math.isFinite(number)) {
        try issues.append(arena, if (number < 0) "Invalid input: expected number, received -Infinity at " ++ field else "Invalid input: expected number, received Infinity at " ++ field);
    } else if (number != @floor(number)) {
        try issues.append(arena, "Invalid input: expected int, received number at " ++ field);
    } else {
        if (number < -max_safe_integer) try issues.append(arena, "Too small: expected int to be >=-9007199254740991 at " ++ field);
        if (number > max_safe_integer) try issues.append(arena, "Too big: expected int to be <=9007199254740991 at " ++ field);
        const minimum: f64 = if (min == .positive) 1 else @floatFromInt(min.inclusive);
        if (number < minimum) {
            try issues.append(arena, if (min == .positive) "Too small: expected number to be >0 at " ++ field else std.fmt.comptimePrint("Too small: expected number to be >={d} at " ++ field, .{min.inclusive}));
        } else if (max < max_safe_integer and number > @as(f64, max)) {
            try issues.append(arena, std.fmt.comptimePrint("Too big: expected number to be <={d} at " ++ field, .{max}));
        } else if (number <= max_safe_integer) {
            return @intFromFloat(number);
        }
    }
    return default;
}

fn boardList(ctx: *Ctx) anyerror!Result {
    const args = ctx.args;
    const project = if (args) |value| value.object.get("project") else null;
    const status = if (args) |value| value.object.get("status") else null;
    const mine = if (args) |value| value.object.get("mine") else null;
    var issues: std.ArrayList([]const u8) = .empty;
    if (project) |value| if (value != .string) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at project", .{jsKind(value)}));
    };
    if (status) |value| if (value != .string or std.meta.stringToEnum(BoardStatus, value.string) == null) {
        try issues.append(ctx.arena, "Invalid option: expected one of \"backlog\"|\"todo\"|\"in_progress\"|\"in_review\"|\"done\"|\"blocked\"|\"cancelled\" at status");
    };
    if (mine) |value| if (value != .bool) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected boolean, received {s} at mine", .{jsKind(value)}));
    };
    const cursor = try boundedIntegerArg(ctx.arena, &issues, "cursor", if (args) |value| value.object.get("cursor") else null, .{ .inclusive = 0 }, max_safe_integer, 0);
    const limit = try boundedIntegerArg(ctx.arena, &issues, "limit", if (args) |value| value.object.get("limit") else null, .{ .inclusive = 1 }, 200, 100);
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool board_list: {s}", .{try std.mem.join(ctx.arena, "\n", issues.items)}),
    };
    if (requireScope(ctx)) |refused| return refused;
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    return ctx.app.withLock(&BoardListArgs{
        .arena = ctx.arena,
        .member_id = ctx.identity.member_id orelse return unbound,
        .org_id = ctx.identity.org_id orelse return unbound,
        .project = if (project) |value| value.string else null,
        .status = if (status) |value| value.string else null,
        .mine = if (mine) |value| value.bool else false,
        .cursor = cursor,
        .limit = @intCast(limit),
        .grant = ctx.local_grant,
    }, boardListLocked);
}

pub const TaskReference = struct {
    label: []const u8,
    numeric: bool,

    const Parsed = union(enum) { valid: TaskReference, invalid: []const u8 };

    pub fn parse(arena: std.mem.Allocator, argument: ?std.json.Value) !Parsed {
        const value = argument orelse return .{ .invalid = "Invalid input" };
        return switch (value) {
            .string => |label| .{ .valid = .{
                .label = label,
                .numeric = label.len != 0 and std.mem.findNone(u8, label, "0123456789") == null,
            } },
            .integer, .float, .number_string => number: {
                const num: f64 = switch (value) {
                    .integer => |n| @floatFromInt(n),
                    .float => |n| n,
                    .number_string => |text| std.fmt.parseFloat(f64, text) catch break :number .{ .invalid = "Invalid input" },
                    else => unreachable,
                };
                if (!std.math.isFinite(num) or num != @trunc(num)) break :number .{ .invalid = "Invalid input" };
                if (num < -max_safe_integer) break :number .{ .invalid = "Too small: expected int to be >=-9007199254740991" };
                if (num > max_safe_integer) break :number .{ .invalid = "Too big: expected int to be <=9007199254740991" };
                break :number .{ .valid = .{
                    .label = try std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(num))}),
                    .numeric = true,
                } };
            },
            else => .{ .invalid = "Invalid input" },
        };
    }
};

pub const TaskArgs = struct {
    arena: std.mem.Allocator,
    member_id: []const u8,
    org_id: []const u8,
    reference: TaskReference,
    grant: ?LocalGrant = null,

    const Resolution = union(enum) { found: board.TaskView, refused: Result };

    pub fn resolve(args: TaskArgs, db: sqlite.Db, write: bool) !Resolution {
        const id = if (args.reference.numeric) numeric: {
            const number = try std.fmt.parseFloat(f64, args.reference.label);
            break :numeric task_get.byNumber(db, args.arena, args.member_id, args.org_id, number) catch |err| switch (err) {
                error.AmbiguousTask => return .{ .refused = .{
                    .is_error = true,
                    .text = try std.fmt.allocPrint(args.arena, "task #{d} exists in more than one org, use the task id", .{number}),
                } },
                else => return err,
            };
        } else args.reference.label;
        if (id) |task_id| {
            if (try board.task(db, args.arena, task_id)) |task| {
                const level = try org_access.projectAccess(db, args.arena, .{ .member = args.member_id }, task.projectId);
                if (if (write) level == .write or level == .admin else level != .none) return .{ .found = task };
            }
        }
        return .{ .refused = .{
            .is_error = true,
            .text = try std.fmt.allocPrint(args.arena, "task not found: {s}", .{args.reference.label}),
        } };
    }

    fn authorize(args: TaskArgs, db: sqlite.Db, io: std.Io, name: []const u8) !?Result {
        const grant = args.grant orelse return null;
        if (try grantRefusal(grant, db, args.arena, io, name)) |refused| return refused;
        const task = switch (try args.resolve(db, false)) {
            .found => |task| task,
            .refused => |refused| return refused,
        };
        if (!try grant.projectInOrg(db, task.projectId)) return .{
            .is_error = true,
            .text = try std.fmt.allocPrint(args.arena, "task not found: {s}", .{args.reference.label}),
        };
        try grant.attribute(db, args.arena, io, name);
        return null;
    }

    pub fn fromContext(ctx: *const Ctx, reference: TaskReference) ?TaskArgs {
        return .{
            .arena = ctx.arena,
            .member_id = ctx.identity.member_id orelse return null,
            .org_id = ctx.identity.org_id orelse return null,
            .reference = reference,
            .grant = ctx.local_grant,
        };
    }
};

pub const no_member: Result = .{ .is_error = true, .text = "token has no member" };

fn taskGet(ctx: *Ctx) anyerror!Result {
    const argument = if (ctx.args) |args| args.object.get("task") else null;
    const reference = switch (try TaskReference.parse(ctx.arena, argument)) {
        .valid => |ref| ref,
        .invalid => |message| return invalidArguments(ctx.arena, ctx.tool.name, message, "task"),
    };
    if (requireScope(ctx)) |refused| return refused;
    const args = TaskArgs.fromContext(ctx, reference) orelse return no_member;
    return ctx.app.withLock(&args, taskGetLocked);
}

fn taskGetLocked(args: *const TaskArgs, state: *State) !Result {
    const db = try dbOf(state);
    if (try args.authorize(db, state.io, "task_get")) |refused| return refused;
    return switch (try args.resolve(db, false)) {
        .found => |task| .{ .text = try task_get.detail(db, args.arena, task) },
        .refused => |result| result,
    };
}

const Assignee = union(enum) { member_id: []const u8, refused: Result };

fn resolveAssignee(db: sqlite.Db, arena: std.mem.Allocator, project_id: []const u8, handle: []const u8) !Assignee {
    const stmt = try db.prepare("SELECT id FROM members WHERE handle = ? ORDER BY created_at, id");
    defer stmt.finalize();
    try stmt.bindText(1, if (std.mem.startsWith(u8, handle, "@")) handle[1..] else handle);
    var known = false;
    var writer: ?[]const u8 = null;
    while (try stmt.step()) {
        const id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow;
        const level = try org_access.projectAccess(db, arena, .{ .member = id }, project_id);
        if (level == .none) continue;
        known = true;
        if (level != .write and level != .admin) continue;
        if (writer != null) return .{ .refused = .{
            .is_error = true,
            .text = try std.fmt.allocPrint(arena, "@{s} matches more than one member, use a unique handle", .{handle}),
        } };
        writer = id;
    }
    if (writer) |id| return .{ .member_id = id };
    return .{ .refused = .{
        .is_error = true,
        .text = if (known)
            try std.fmt.allocPrint(arena, "@{s} cannot work on this project", .{handle})
        else
            try std.fmt.allocPrint(arena, "no member @{s}", .{handle}),
    } };
}

const TaskUpdateArgs = struct {
    task: TaskArgs,
    title: ?[]const u8,
    description: ?[]const u8,
    estimate: orgs.Opt(i64),
    assignee: orgs.Opt([]const u8),
    io: std.Io,

    fn update(args: TaskUpdateArgs, db: sqlite.Db) !TaskMutation {
        const current = switch (try args.task.resolve(db, true)) {
            .found => |task| task,
            .refused => |result| return .{ .refused = result },
        };
        const assignee: orgs.Opt([]const u8) = switch (args.assignee) {
            .unset => .unset,
            .clear => .clear,
            .set => |handle| switch (try resolveAssignee(db, args.task.arena, current.projectId, handle)) {
                .member_id => |id| .{ .set = id },
                .refused => |result| return .{ .refused = result },
            },
        };
        const changed = switch (assignee) {
            .unset => false,
            .clear => current.assigneeId != null,
            .set => |id| if (current.assigneeId) |prior| !std.mem.eql(u8, prior, id) else true,
        };
        const task = try board.updateTask(db, args.task.arena, current.id, .{
            .title = args.title,
            .description = args.description,
            .estimateMinutes = args.estimate,
            .assigneeId = assignee,
        }, ids.nowMs(args.io)) orelse return error.CorruptRow;
        return .{ .changed = .{ .kind = if (changed) .assigned else .updated, .task = task, .by = args.task.member_id } };
    }

    fn locked(args: *const TaskUpdateArgs, state: *State) !TaskMutation {
        const db = try dbOf(state);
        const result = try db.transaction(args.*, update);
        if (result == .changed and result.changed.kind == .assigned) heartbeat.recordTaskChangeLocked(db, args.task.arena, state, result.changed) catch |err| {
            std.log.err("board task effect recording failed: {t}", .{err});
        };
        return result;
    }
};

pub fn taskStringArg(
    arena: std.mem.Allocator,
    issues: *std.ArrayList([]const u8),
    comptime field: []const u8,
    value: ?std.json.Value,
    comptime required_nonempty: bool,
    comptime limit: ?usize,
) !?[]const u8 {
    const argument = value orelse return null;
    if (argument != .string) {
        try issues.append(arena, try std.fmt.allocPrint(arena, "Invalid input: expected string, received {s} at " ++ field, .{jsKind(argument)}));
        return null;
    }
    if (required_nonempty and argument.string.len == 0) {
        try issues.append(arena, "Too small: expected string to have >=1 characters at " ++ field);
    }
    if (limit) |max| {
        if (try parity.codePoints(argument.string) > max) try issues.append(arena, std.fmt.comptimePrint("Too big: expected string to have <={d} characters at " ++ field, .{max}));
    }
    return argument.string;
}

const TaskMutation = union(enum) { changed: heartbeat.TaskChange, refused: Result };

fn taskMutationResult(ctx: *Ctx, result: TaskMutation) !Result {
    return switch (result) {
        .refused => |refused| refused,
        .changed => |change| changed: {
            if (ctx.deps.on_task_change) |publish| publish(ctx.deps.task_change_ctx, change);
            break :changed .{ .text = try std.json.Stringify.valueAlloc(ctx.arena, task_get.CompactTask.fromRow(change.task), .{}) };
        },
    };
}

const TaskTransitionArgs = struct {
    task: TaskArgs,
    io: std.Io,
    action: board.Transition,

    fn transition(args: TaskTransitionArgs, db: sqlite.Db) !TaskMutation {
        const current = switch (try args.task.resolve(db, true)) {
            .found => |task| task,
            .refused => |result| return .{ .refused = result },
        };
        const result = board.transitionLocked(db, args.task.arena, current, args.task.member_id, args.action, ids.nowMs(args.io)) catch |err| switch (err) {
            error.RemoteLeaseUnavailable => return .{ .refused = .{ .is_error = true, .text = "home instance is unavailable, nothing was changed" } },
            else => return err,
        };
        return switch (result) {
            .task => |task| .{ .changed = .{
                .kind = board_routes.transitionKind(args.action),
                .task = task,
                .by = args.task.member_id,
                .from = current.status,
            } },
            else => .{ .refused = try transitionRefusal(db, .{ .arena = args.task.arena, .result = result }) },
        };
    }

    fn locked(args: *const TaskTransitionArgs, state: *State) !TaskMutation {
        const db = try dbOf(state);
        if (try args.task.authorize(db, args.io, "task_move")) |refused| return .{ .refused = refused };
        const result = try db.transaction(args.*, transition);
        if (result == .changed) heartbeat.recordTaskChangeLocked(db, args.task.arena, state, result.changed) catch |err| {
            std.log.err("board task effect recording failed: {t}", .{err});
        };
        return result;
    }
};

const TransitionRefusal = struct { arena: std.mem.Allocator, result: board.TransitionResult };

fn transitionRefusal(db: sqlite.Db, args: TransitionRefusal) !Result {
    return .{ .is_error = true, .text = switch (args.result) {
        .task => unreachable,
        .not_found => "task not found or already closed",
        .held => |id| try std.fmt.allocPrint(args.arena, "held by @{s}", .{
            if (try orgs.memberById(db, args.arena, id)) |member| member.handle else "unknown",
        }),
        .deps_open, .children_open => |open| try openTasksMessage(args.arena, @tagName(args.result), open),
    } };
}

fn readableTask(db: sqlite.Db, task: TaskArgs) !TaskArgs.Resolution {
    return task.resolve(db, false);
}

fn remoteTransition(ctx: *Ctx, task: TaskArgs, action: copy_lease.Action) !?Result {
    const current = switch (try codes.run(ctx.app, task, readableTask)) {
        .found => |current| current,
        .refused => |refusal| return refusal,
    };
    const result = try copy_lease.transition(ctx.app, ctx.deps.copy_leases, ctx.arena, .{ .member = task.member_id }, current.id, action, ctx.identity);
    return switch (result) {
        .local => null,
        .not_found, .forbidden => .{ .is_error = true, .text = try std.fmt.allocPrint(ctx.arena, "task not found: {s}", .{task.reference.label}) },
        .unavailable => .{ .is_error = true, .text = "home instance is unavailable, nothing was changed" },
        .home_refused => .{ .is_error = true, .text = "home instance refused the request" },
        .unreadable => .{ .is_error = true, .text = "home instance sent an unreadable answer" },
        .result => |answer| if (answer == .task)
            .{ .text = try std.json.Stringify.valueAlloc(ctx.arena, task_get.CompactTask.fromRow(answer.task), .{}) }
        else
            try codes.run(ctx.app, TransitionRefusal{ .arena = ctx.arena, .result = answer }, transitionRefusal),
    };
}

fn openTasksMessage(arena: std.mem.Allocator, reason: []const u8, open: []const i64) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{s}: open tasks ", .{reason});
    for (open, 0..) |number, index| {
        if (index != 0) try out.writer.writeAll(", ");
        try out.writer.print("#{d}", .{@as(f64, @floatFromInt(number))});
    }
    return out.written();
}

fn taskTransition(ctx: *Ctx, comptime kind: std.meta.Tag(board.Transition)) !Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    const reference = try TaskReference.parse(ctx.arena, args.get("task"));
    var issues: std.ArrayList([]const u8) = .empty;
    if (reference == .invalid) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} at task", .{reference.invalid}));
    const action: board.Transition = switch (kind) {
        .checkout => .checkout,
        .release => .release,
        .move => move: {
            const value = args.get("to");
            const to = if (value != null and value.? == .string) std.meta.stringToEnum(board.Status, value.?.string) else null;
            if (to == null) try issues.append(ctx.arena, "Invalid option: expected one of \"backlog\"|\"todo\"|\"in_progress\"|\"in_review\"|\"done\"|\"blocked\"|\"cancelled\" at to");
            break :move .{ .move = .{ .to = to orelse .backlog } };
        },
    };
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    if (requireScope(ctx)) |refused| return refused;
    const task = TaskArgs.fromContext(ctx, reference.valid) orelse return no_member;
    if (kind != .move) if (try remoteTransition(ctx, task, if (kind == .checkout) .checkout else .release)) |result| return result;
    const args_locked: TaskTransitionArgs = .{ .task = task, .io = ctx.app.io, .action = action };
    return taskMutationResult(ctx, try ctx.app.withLock(&args_locked, TaskTransitionArgs.locked));
}

fn taskCheckout(ctx: *Ctx) anyerror!Result {
    return taskTransition(ctx, .checkout);
}

fn taskRelease(ctx: *Ctx) anyerror!Result {
    return taskTransition(ctx, .release);
}

fn taskMove(ctx: *Ctx) anyerror!Result {
    return taskTransition(ctx, .move);
}

const TaskCreateArgs = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    member_id: []const u8,
    org_id: []const u8,
    project: []const u8,
    title: []const u8,
    description: []const u8,
    parent: ?TaskReference,
    assignee: ?[]const u8,
    estimate: ?i64,
    grant: ?LocalGrant,

    fn create(args: TaskCreateArgs, db: sqlite.Db) !TaskMutation {
        const visible = try visibleProjects(db, args.arena, args.org_id, args.member_id);
        const project = switch (try projectByReference(args.arena, visible, args.project)) {
            .found => |project| project,
            .refused => |result| return .{ .refused = result },
        };
        const access = try org_access.projectAccess(db, args.arena, .{ .member = args.member_id }, project.id);
        if (access != .write and access != .admin) return .{ .refused = .{ .is_error = true, .text = "no write access to this project" } };
        const assignee = if (args.assignee) |handle| switch (try resolveAssignee(db, args.arena, project.id, handle)) {
            .member_id => |id| id,
            .refused => |result| return .{ .refused = result },
        } else null;
        const parent_id = if (args.parent) |ref| parent: {
            const lookup = TaskArgs{ .arena = args.arena, .member_id = args.member_id, .org_id = args.org_id, .reference = ref };
            const task = switch (try lookup.resolve(db, true)) {
                .found => |task| task,
                .refused => |result| return .{ .refused = result },
            };
            if (!std.mem.eql(u8, task.projectId, project.id)) return .{ .refused = .{ .is_error = true, .text = "parent must be in the project" } };
            break :parent task.id;
        } else null;
        const id = ids.uuidV7(args.io);
        const task = try board.createTask(db, args.arena, .{
            .id = &id,
            .projectId = project.id,
            .parentId = parent_id,
            .title = args.title,
            .description = args.description,
            .status = "backlog",
            .assigneeId = assignee,
            .estimateMinutes = args.estimate,
            .createdBy = args.member_id,
            .now = ids.nowMs(args.io),
        });
        if (args.estimate) |minutes| {
            const source: estimates.Source = if (args.grant != null) .human else .agent;
            try estimates.addInTransaction(db, args.io, task.id, args.member_id, .planner, minutes, null, source);
        }
        return .{ .changed = .{ .kind = .created, .task = task, .by = args.member_id } };
    }

    fn authorize(args: TaskCreateArgs, grant: LocalGrant, db: sqlite.Db) !?Result {
        if (try grantRefusal(grant, db, args.arena, args.io, "task_create")) |refused| return refused;
        const visible = try visibleProjects(db, args.arena, args.org_id, args.member_id);
        switch (try projectByReference(args.arena, visible, args.project)) {
            .found => {},
            .refused => |refused| return refused,
        }
        if (args.parent) |ref| {
            const lookup = TaskArgs{ .arena = args.arena, .member_id = args.member_id, .org_id = args.org_id, .reference = ref, .grant = grant };
            return lookup.authorize(db, args.io, "task_create");
        }
        try grant.attribute(db, args.arena, args.io, "task_create");
        return null;
    }

    fn locked(args: *const TaskCreateArgs, state: *State) !TaskMutation {
        const db = try dbOf(state);
        if (args.grant) |grant| {
            if (try args.authorize(grant, db)) |refused| return .{ .refused = refused };
        }
        const result = try db.transaction(args.*, create);
        if (result == .changed) heartbeat.recordTaskChangeLocked(db, args.arena, state, result.changed) catch |err| {
            std.log.err("board task effect recording failed: {t}", .{err});
        };
        return result;
    }
};

fn taskCreate(ctx: *Ctx) anyerror!Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    var issues: std.ArrayList([]const u8) = .empty;
    if (!args.contains("project")) try issues.append(ctx.arena, "Invalid input: expected string, received undefined at project");
    const project = try taskStringArg(ctx.arena, &issues, "project", args.get("project"), false, null);
    if (!args.contains("title")) try issues.append(ctx.arena, "Invalid input: expected string, received undefined at title");
    const title = try taskStringArg(ctx.arena, &issues, "title", args.get("title"), true, 200);
    const description = try taskStringArg(ctx.arena, &issues, "description", args.get("description"), false, 20000);
    const parent: ?TaskReference = if (args.get("parent")) |value| switch (try TaskReference.parse(ctx.arena, value)) {
        .valid => |ref| ref,
        .invalid => |message| invalid: {
            try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} at parent", .{message}));
            break :invalid null;
        },
    } else null;
    const assignee = try taskStringArg(ctx.arena, &issues, "assignee", args.get("assignee"), false, null);
    const estimate: ?i64 = if (args.get("estimateMinutes")) |value|
        @intCast(try boundedIntegerArg(ctx.arena, &issues, "estimateMinutes", value, .positive, max_safe_integer, 0))
    else
        null;
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    if (requireScope(ctx)) |refused| return refused;
    const result = try ctx.app.withLock(&TaskCreateArgs{
        .arena = ctx.arena,
        .io = ctx.app.io,
        .member_id = ctx.identity.member_id orelse return no_member,
        .org_id = ctx.identity.org_id orelse return no_member,
        .project = project.?,
        .title = title.?,
        .description = description orelse "",
        .parent = parent,
        .assignee = assignee,
        .estimate = estimate,
        .grant = ctx.local_grant,
    }, TaskCreateArgs.locked);
    return taskMutationResult(ctx, result);
}

fn taskUpdate(ctx: *Ctx) anyerror!Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    const reference = try TaskReference.parse(ctx.arena, args.get("task"));
    var issues: std.ArrayList([]const u8) = .empty;
    if (reference == .invalid) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} at task", .{reference.invalid}));
    const title = try taskStringArg(ctx.arena, &issues, "title", args.get("title"), true, 200);
    const description = try taskStringArg(ctx.arena, &issues, "description", args.get("description"), false, 20000);
    const estimate: orgs.Opt(i64) = if (args.get("estimateMinutes")) |value| switch (value) {
        .null => .clear,
        else => .{ .set = @intCast(try boundedIntegerArg(ctx.arena, &issues, "estimateMinutes", value, .positive, max_safe_integer, 0)) },
    } else .unset;
    const assignee: orgs.Opt([]const u8) = if (args.get("assignee")) |value| switch (value) {
        .null => .clear,
        .string => assignee: {
            if (value.string.len == 0) try issues.append(ctx.arena, "Too small: expected string to have >=1 characters at assignee");
            break :assignee .{ .set = value.string };
        },
        else => invalid: {
            try issues.append(ctx.arena, "Invalid input at assignee");
            break :invalid .unset;
        },
    } else .unset;
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    if (requireScope(ctx)) |refused| return refused;
    const task = TaskArgs.fromContext(ctx, reference.valid) orelse return no_member;
    const result = try ctx.app.withLock(&TaskUpdateArgs{
        .task = task,
        .title = title,
        .description = description,
        .estimate = estimate,
        .assignee = assignee,
        .io = ctx.app.io,
    }, TaskUpdateArgs.locked);
    return taskMutationResult(ctx, result);
}

const TaskCommentArgs = struct {
    task: TaskArgs,
    body: []const u8,
    io: std.Io,

    const Outcome = union(enum) { commented: heartbeat.TaskChange, refused: Result };

    fn insert(args: TaskCommentArgs, db: sqlite.Db) !Outcome {
        const task = switch (try args.task.resolve(db, true)) {
            .found => |found| found,
            .refused => |result| return .{ .refused = result },
        };
        const comment = try board.addComment(db, args.task.arena, args.io, task.id, args.task.member_id, args.body, ids.nowMs(args.io));
        return .{ .commented = .{ .kind = .commented, .task = task, .by = args.task.member_id, .comment = comment } };
    }
};

fn taskCommentLocked(args: *const TaskCommentArgs, state: *State) !TaskCommentArgs.Outcome {
    const db = try dbOf(state);
    if (try args.task.authorize(db, args.io, "task_comment")) |refused| return .{ .refused = refused };
    const result = try db.transaction(args.*, TaskCommentArgs.insert);
    if (result == .commented) heartbeat.recordTaskChangeLocked(db, args.task.arena, state, result.commented) catch |err| {
        std.log.err("board task effect recording failed: {t}", .{err});
    };
    return result;
}

fn taskComment(ctx: *Ctx) anyerror!Result {
    const argument = if (ctx.args) |args| args.object.get("task") else null;
    const reference = try TaskReference.parse(ctx.arena, argument);
    const body = if (ctx.args) |args| args.object.get("body") else null;
    var issues: std.ArrayList([]const u8) = .empty;
    if (reference == .invalid) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} at task", .{reference.invalid}));
    if (body == null or body.? != .string) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at body", .{jsKind(body)}));
    } else {
        const len = try parity.codePoints(body.?.string);
        if (len == 0) try issues.append(ctx.arena, "Too small: expected string to have >=1 characters at body");
        if (len > 8000) try issues.append(ctx.arena, "Too big: expected string to have <=8000 characters at body");
    }
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool task_comment: {s}", .{try std.mem.join(ctx.arena, "\n", issues.items)}),
    };
    if (requireScope(ctx)) |refused| return refused;
    const task = TaskArgs.fromContext(ctx, reference.valid) orelse return no_member;
    const result = try ctx.app.withLock(&TaskCommentArgs{
        .task = task,
        .body = body.?.string,
        .io = ctx.app.io,
    }, taskCommentLocked);
    switch (result) {
        .refused => |refused| return refused,
        .commented => |change| {
            if (ctx.deps.on_task_change) |publish| publish(ctx.deps.task_change_ctx, change);
            return .{ .text = "ok" };
        },
    }
}

const TaskDependArgs = struct {
    task: TaskArgs,
    depends_on: TaskReference,

    fn insert(args: TaskDependArgs, db: sqlite.Db) !Result {
        const task = switch (try args.task.resolve(db, true)) {
            .found => |found| found,
            .refused => |result| return result,
        };
        var prerequisite = args.task;
        prerequisite.reference = args.depends_on;
        const other = switch (try prerequisite.resolve(db, true)) {
            .found => |found| found,
            .refused => |result| return result,
        };
        return switch (try board.changeDependency(db, task, other, true)) {
            .different_project => .{ .is_error = true, .text = "dependency must be in the same project" },
            .cycle => .{ .is_error = true, .text = "dependency cycle" },
            .ok => .{ .text = "ok" },
        };
    }
};

fn taskDependLocked(args: *const TaskDependArgs, state: *State) !Result {
    const db = try dbOf(state);
    return db.transaction(args.*, TaskDependArgs.insert);
}

fn taskDepend(ctx: *Ctx) anyerror!Result {
    const args = if (ctx.args) |value| value.object else null;
    const task = try TaskReference.parse(ctx.arena, if (args) |value| value.get("task") else null);
    const depends_on = try TaskReference.parse(ctx.arena, if (args) |value| value.get("dependsOn") else null);
    var issues: std.ArrayList([]const u8) = .empty;
    for ([_]TaskReference.Parsed{ task, depends_on }, [_][]const u8{ "task", "dependsOn" }) |reference, field| {
        if (reference == .invalid) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} at {s}", .{ reference.invalid, field }));
    }
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool task_depend: {s}", .{try std.mem.join(ctx.arena, "\n", issues.items)}),
    };
    if (requireScope(ctx)) |refused| return refused;
    const task_args = TaskArgs.fromContext(ctx, task.valid) orelse return no_member;
    return ctx.app.withLock(&TaskDependArgs{ .task = task_args, .depends_on = depends_on.valid }, taskDependLocked);
}

const TaskEstimateArgs = struct {
    task: TaskArgs,
    io: std.Io,
    kind: estimates.Kind,
    minutes: i64,
    rationale: []const u8,

    fn insert(args: TaskEstimateArgs, db: sqlite.Db) !Result {
        switch (try args.task.resolve(db, true)) {
            .found => |task| try estimates.addAgentInTransaction(db, args.io, task.id, args.task.member_id, args.kind, args.minutes, args.rationale),
            .refused => |result| return result,
        }
        return .{ .text = "ok" };
    }

    fn locked(args: *const TaskEstimateArgs, state: *State) !Result {
        return (try dbOf(state)).transaction(args.*, insert);
    }
};

fn taskEstimate(ctx: *Ctx) anyerror!Result {
    const args = if (ctx.args) |value| value.object else null;
    const reference = try TaskReference.parse(ctx.arena, if (args) |value| value.get("task") else null);
    const minutes_value = if (args) |value| value.get("minutes") else null;
    const kind_value = if (args) |value| value.get("kind") else null;
    const rationale_value = if (args) |value| value.get("rationale") else null;
    var issues: std.ArrayList([]const u8) = .empty;
    if (reference == .invalid) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} at task", .{reference.invalid}));
    if (minutes_value == null) try issues.append(ctx.arena, "Invalid input: expected number, received undefined at minutes");
    const minutes = try boundedIntegerArg(ctx.arena, &issues, "minutes", minutes_value, .positive, max_safe_integer, 0);
    const kind = if (kind_value != null and kind_value.? == .string) std.meta.stringToEnum(estimates.Kind, kind_value.?.string) else null;
    if (kind == null) try issues.append(ctx.arena, "Invalid option: expected one of \"planner\"|\"reviewer\" at kind");
    var rationale: []const u8 = "";
    if (rationale_value) |value| {
        if (value == .string) {
            rationale = value.string;
            if (try parity.codePoints(rationale) > 500) try issues.append(ctx.arena, "Too big: expected string to have <=500 characters at rationale");
        } else {
            try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at rationale", .{jsKind(value)}));
        }
    }
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    if (requireScope(ctx)) |refused| return refused;
    const task = TaskArgs.fromContext(ctx, reference.valid) orelse return no_member;
    return ctx.app.withLock(&TaskEstimateArgs{ .task = task, .io = ctx.app.io, .kind = kind.?, .minutes = @intCast(minutes), .rationale = rationale }, TaskEstimateArgs.locked);
}

const ApprovalsListArgs = struct {
    arena: std.mem.Allocator,
    member_id: []const u8,
    home: []const u8,
};

fn approvalsListLocked(args: *const ApprovalsListArgs, state: *State) !Result {
    const rows = try limits.decidableApprovals(args.arena, state.io, try dbOf(state), args.member_id, args.home, ids.nowMs(state.io));
    const View = struct {
        id: []const u8,
        runId: []const u8,
        command: []const u8,
        reason: ?[]const u8,
        expiresAt: i64,
    };
    const views = try args.arena.alloc(View, rows.len);
    for (rows, views) |row, *entry| {
        const view = try approvals.view(args.arena, row);
        entry.* = .{ .id = view.id, .runId = view.runId, .command = view.command, .reason = view.reason, .expiresAt = view.expiresAt };
    }
    return .{ .text = try std.json.Stringify.valueAlloc(args.arena, views, .{}) };
}

fn approvalsList(ctx: *Ctx) anyerror!Result {
    if (requireScope(ctx)) |refused| return refused;
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    const member_id = ctx.identity.member_id orelse return unbound;
    if (ctx.identity.org_id == null) return unbound;
    const home = ctx.home orelse return error.MissingHarnessHome;
    if (home.len == 0) return error.MissingHarnessHome;
    return ctx.app.withLock(&ApprovalsListArgs{ .arena = ctx.arena, .member_id = member_id, .home = home }, approvalsListLocked);
}

const ApprovalsDecideArgs = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    approval_id: []const u8,
    manager_member_id: []const u8,
    home: []const u8,
    decision: approvals.Decision,
    reason: []const u8,
};

fn decideApprovalTransaction(args: ApprovalsDecideArgs, db: sqlite.Db) !Result {
    return switch (try limits.managerDecide(args.arena, args.io, db, .{
        .approval_id = args.approval_id,
        .manager_member_id = args.manager_member_id,
        .harness_home = args.home,
        .decision = args.decision,
        .reason = args.reason,
    })) {
        .ok => .{ .text = "ok" },
        .refused => |reason| .{ .is_error = true, .text = reason },
    };
}

fn approvalsDecideLocked(args: *const ApprovalsDecideArgs, state: *State) !Result {
    return (try dbOf(state)).transaction(args.*, decideApprovalTransaction);
}

fn approvalsDecide(ctx: *Ctx) anyerror!Result {
    const args = ctx.args;
    const id = if (args) |value| value.object.get("id") else null;
    const decision_value = if (args) |value| value.object.get("decision") else null;
    const reason_value = if (args) |value| value.object.get("reason") else null;
    var issues: std.ArrayList([]const u8) = .empty;
    const id_text: ?[]const u8 = if (id) |value| switch (value) {
        .string => |text| text,
        else => blk: {
            try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at id", .{jsKind(value)}));
            break :blk null;
        },
    } else blk: {
        try issues.append(ctx.arena, "Invalid input: expected string, received undefined at id");
        break :blk null;
    };
    const decision: ?approvals.Decision = if (decision_value) |value| switch (value) {
        .string => |text| std.meta.stringToEnum(approvals.Decision, text) orelse blk: {
            try issues.append(ctx.arena, "Invalid option: expected one of \"approve\"|\"deny\" at decision");
            break :blk null;
        },
        else => blk: {
            try issues.append(ctx.arena, "Invalid option: expected one of \"approve\"|\"deny\" at decision");
            break :blk null;
        },
    } else blk: {
        try issues.append(ctx.arena, "Invalid option: expected one of \"approve\"|\"deny\" at decision");
        break :blk null;
    };
    const reason: ?[]const u8 = if (reason_value) |value| switch (value) {
        .string => |text| text,
        else => blk: {
            try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at reason", .{jsKind(value)}));
            break :blk null;
        },
    } else blk: {
        try issues.append(ctx.arena, "Invalid input: expected string, received undefined at reason");
        break :blk null;
    };
    const reason_length = if (reason) |text| try std.unicode.utf8CountCodepoints(text) else 0;
    if (reason != null and reason_length == 0) try issues.append(ctx.arena, "Too small: expected string to have >=1 characters at reason");
    if (reason != null and reason_length > 500) try issues.append(ctx.arena, "Too big: expected string to have <=500 characters at reason");
    if (issues.items.len > 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    if (requireScope(ctx)) |refused| return refused;
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    const member_id = ctx.identity.member_id orelse return unbound;
    if (ctx.identity.org_id == null) return unbound;
    const home = ctx.home orelse return error.MissingHarnessHome;
    if (home.len == 0) return error.MissingHarnessHome;
    return ctx.app.withLock(&ApprovalsDecideArgs{
        .arena = ctx.arena,
        .io = ctx.app.io,
        .approval_id = id_text.?,
        .manager_member_id = member_id,
        .home = home,
        .decision = decision.?,
        .reason = reason.?,
    }, approvalsDecideLocked);
}

// ---- chat ----

const ChatChannelsArgs = struct { arena: std.mem.Allocator, member_id: []const u8, grant: ?LocalGrant };
const ChatChannel = struct { id: []const u8, kind: chat.Kind, name: []const u8, unread: i64 };
const ChatMessage = struct { id: []const u8, author: ?[]const u8, body: []const u8, created_at: i64, replyCount: i64 };

fn visibleChatChannels(db: sqlite.Db, arena: std.mem.Allocator, member_id: []const u8) ![]chat.ChannelView {
    const member = try orgs.memberById(db, arena, member_id) orelse return &.{};
    return chat.listChannelsForMember(db, arena, member);
}

fn chatChannelsLocked(args: *const ChatChannelsArgs, state: *State) !Result {
    const db = try dbOf(state);
    if (args.grant) |grant| {
        if (try grantRefusal(grant, db, args.arena, state.io, "chat_channels")) |refused| return refused;
        try grant.attribute(db, args.arena, state.io, "chat_channels");
    }
    const channels = try visibleChatChannels(db, args.arena, args.member_id);
    const summaries = try args.arena.alloc(ChatChannel, channels.len);
    for (channels, summaries) |c, *summary| {
        summary.* = .{ .id = c.id, .kind = c.kind, .name = c.name, .unread = c.unread };
    }
    return .{ .text = try std.json.Stringify.valueAlloc(args.arena, summaries, .{}) };
}

fn chatChannels(ctx: *Ctx) anyerror!Result {
    if (requireScope(ctx)) |refused| return refused;
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    const member_id = ctx.identity.member_id orelse return unbound;
    if (ctx.identity.org_id == null) return unbound;
    return ctx.app.withLock(&ChatChannelsArgs{ .arena = ctx.arena, .member_id = member_id, .grant = ctx.local_grant }, chatChannelsLocked);
}

fn authorizeChannel(grant: LocalGrant, db: sqlite.Db, arena: std.mem.Allocator, io: std.Io, name: []const u8, channel: chat.ChannelView, reference: []const u8) !?Result {
    const in_org = std.mem.eql(u8, channel.orgId, grant.org) or if (channel.projectId) |project|
        try grant.projectInOrg(db, project)
    else
        false;
    if (!in_org) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(arena, "channel not found: {s}", .{reference}),
    };
    try grant.attribute(db, arena, io, name);
    return null;
}

const ChatReadArgs = struct {
    arena: std.mem.Allocator,
    member_id: []const u8,
    channel: []const u8,
    query: chat.MessageQuery,
    io: std.Io,
    grant: ?LocalGrant,
};

fn chatReadLocked(args: *const ChatReadArgs, state: *State) !Result {
    const db = try dbOf(state);
    if (args.grant) |grant| if (try grantRefusal(grant, db, args.arena, args.io, "chat_read")) |refused| return refused;
    const channels = try visibleChatChannels(db, args.arena, args.member_id);
    const alias = if (std.mem.startsWith(u8, args.channel, "#")) args.channel[1..] else args.channel;
    const channel = match: {
        for (channels) |c| if (std.mem.eql(u8, c.id, args.channel)) break :match c;
        var named: ?chat.ChannelView = null;
        for (channels) |c| {
            if (!std.ascii.eqlIgnoreCase(c.name, alias)) continue;
            if (named != null) return .{
                .is_error = true,
                .text = try std.fmt.allocPrint(args.arena, "several channels are named {s}, use the id", .{args.channel}),
            };
            named = c;
        }
        break :match named orelse return .{
            .is_error = true,
            .text = try std.fmt.allocPrint(args.arena, "channel not found: {s}", .{args.channel}),
        };
    };
    if (args.grant) |grant| if (try authorizeChannel(grant, db, args.arena, args.io, "chat_read", channel, args.channel)) |refused| return refused;
    const messages = try chat.queryMessages(db, args.arena, channel.id, args.member_id, args.query);
    try chat.setLastRead(db, channel.id, args.member_id, ids.nowMs(args.io));
    const summaries = try args.arena.alloc(ChatMessage, messages.len);
    for (messages, summaries) |message, *summary| {
        summary.* = .{
            .id = message.id,
            .author = if (message.author) |author| author.handle else null,
            .body = message.body,
            .created_at = message.createdAt,
            .replyCount = message.replyCount,
        };
    }
    return .{ .text = try std.json.Stringify.valueAlloc(args.arena, summaries, .{}) };
}

fn chatRead(ctx: *Ctx) anyerror!Result {
    if (requireScope(ctx)) |refused| return refused;
    const args = ctx.args;
    const channel = if (args) |value| value.object.get("channel") else null;
    const thread = if (args) |value| value.object.get("thread") else null;
    const limit = if (args) |value| value.object.get("limit") else null;
    var issues: std.ArrayList([]const u8) = .empty;
    if (channel == null or channel.? != .string) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at channel", .{jsKind(channel)}));
    }
    if (thread != null and thread.? != .string) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at thread", .{jsKind(thread)}));
    }
    var query: chat.MessageQuery = .{};
    if (limit) |value| {
        const number: ?f64 = switch (value) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => null,
        };
        if (number) |n| {
            if (!std.math.isFinite(n)) {
                try issues.append(ctx.arena, if (n < 0) "Invalid input: expected number, received -Infinity at limit" else "Invalid input: expected number, received Infinity at limit");
            } else if (n != @floor(n)) {
                try issues.append(ctx.arena, "Invalid input: expected int, received number at limit");
            } else {
                if (n < -9007199254740991) try issues.append(ctx.arena, "Too small: expected int to be >=-9007199254740991 at limit");
                if (n > 9007199254740991) try issues.append(ctx.arena, "Too big: expected int to be <=9007199254740991 at limit");
                if (n < 1) {
                    try issues.append(ctx.arena, "Too small: expected number to be >=1 at limit");
                } else if (n > 200) {
                    try issues.append(ctx.arena, "Too big: expected number to be <=200 at limit");
                } else {
                    query.limit = @intFromFloat(n);
                }
            }
        } else {
            try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected number, received {s} at limit", .{jsKind(value)}));
        }
    }
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool chat_read: {s}", .{try std.mem.join(ctx.arena, "\n", issues.items)}),
    };
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    const member_id = ctx.identity.member_id orelse return unbound;
    if (ctx.identity.org_id == null) return unbound;
    query.thread = if (thread) |value| value.string else null;
    return ctx.app.withLock(&ChatReadArgs{
        .arena = ctx.arena,
        .member_id = member_id,
        .channel = channel.?.string,
        .query = query,
        .io = ctx.app.io,
        .grant = ctx.local_grant,
    }, chatReadLocked);
}

const ChatPostArgs = struct {
    arena: std.mem.Allocator,
    member_id: []const u8,
    channel: []const u8,
    body: []const u8,
    thread: ?[]const u8,
    io: std.Io,
    event_out: *?chat.MessagePosted,
    grant: ?LocalGrant = null,
};

const ChatPostWrite = struct {
    args: *const ChatPostArgs,
    channel: chat.ChannelView,

    fn execute(input: @This(), transaction_db: sqlite.Db) anyerror!chat.MessagePosted {
        const message = try chat.postMessageInTx(transaction_db, input.args.io, input.args.arena, .{
            .channel_id = input.channel.id,
            .author_id = input.args.member_id,
            .body = input.args.body,
            .thread_root_id = input.args.thread,
        });
        return .{ .message = message, .channel = input.channel };
    }
};

fn chatPostLocked(args: *const ChatPostArgs, state: *State) !Result {
    const db = try dbOf(state);
    if (args.grant) |grant| if (try grantRefusal(grant, db, args.arena, args.io, "chat_post")) |refused| return refused;
    const channels = try visibleChatChannels(db, args.arena, args.member_id);
    const alias = if (std.mem.startsWith(u8, args.channel, "#")) args.channel[1..] else args.channel;
    const found = match: {
        for (channels) |channel| if (std.mem.eql(u8, channel.id, args.channel)) break :match channel;
        var named: ?chat.ChannelView = null;
        for (channels) |channel| {
            if (!std.ascii.eqlIgnoreCase(channel.name, alias)) continue;
            if (named != null) return .{ .is_error = true, .text = try std.fmt.allocPrint(args.arena, "several channels are named {s}, use the id", .{args.channel}) };
            named = channel;
        }
        break :match named orelse return .{ .is_error = true, .text = try std.fmt.allocPrint(args.arena, "channel not found: {s}", .{args.channel}) };
    };
    if (args.grant) |grant| if (try authorizeChannel(grant, db, args.arena, args.io, "chat_post", found, args.channel)) |refused| return refused;
    const write = ChatPostWrite{ .args = args, .channel = found };
    const event = db.transaction(write, ChatPostWrite.execute) catch |err| return switch (err) {
        error.NoWriteAccess => .{ .is_error = true, .text = "no write access" },
        error.BadThreadRoot => .{ .is_error = true, .text = "bad thread root" },
        error.ReplyToReply => .{ .is_error = true, .text = "cannot reply to a reply" },
        error.BadMessageBody => .{ .is_error = true, .text = "body must be 1 to 8000 characters" },
        error.ChannelNotFound => .{ .is_error = true, .text = "channel not found" },
        else => return err,
    };
    heartbeat.recordChatPostedLocked(db, args.arena, state, event) catch |err| {
        std.log.err("chat heartbeat effect recording failed: {t}", .{err});
    };
    args.event_out.* = event;
    return .{ .text = try std.json.Stringify.valueAlloc(args.arena, .{ .id = event.message.id }, .{}) };
}

fn chatPost(ctx: *Ctx) anyerror!Result {
    if (requireScope(ctx)) |refused| return refused;
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    const member_id = ctx.identity.member_id orelse return unbound;
    if (ctx.identity.org_id == null) return unbound;
    const args = ctx.args;
    const channel_value: ?std.json.Value = if (args) |value| (if (value == .object) value.object.get("channel") else null) else null;
    const body_value: ?std.json.Value = if (args) |value| (if (value == .object) value.object.get("body") else null) else null;
    const thread_value: ?std.json.Value = if (args) |value| (if (value == .object) value.object.get("thread") else null) else null;
    var issues: std.ArrayList([]const u8) = .empty;
    if (channel_value == null or channel_value.? != .string) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at channel", .{jsKind(channel_value)}));
    if (body_value == null or body_value.? != .string) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at body", .{jsKind(body_value)}));
    } else {
        const units = parity.utf16Len(body_value.?.string) catch return error.InvalidUtf8;
        if (units < 1) try issues.append(ctx.arena, "Too small: expected string to have >=1 characters at body");
        if (units > 8000) try issues.append(ctx.arena, "Too big: expected string to have <=8000 characters at body");
    }
    if (thread_value != null and thread_value.? != .string) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at thread", .{jsKind(thread_value)}));
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool chat_post: {s}", .{try std.mem.join(ctx.arena, "\n", issues.items)}),
    };
    var event: ?chat.MessagePosted = null;
    const result = try ctx.app.withLock(&ChatPostArgs{
        .arena = ctx.arena,
        .member_id = member_id,
        .channel = channel_value.?.string,
        .body = body_value.?.string,
        .thread = if (thread_value) |value| value.string else null,
        .io = ctx.app.io,
        .event_out = &event,
        .grant = ctx.local_grant,
    }, chatPostLocked);
    if (event) |posted| if (ctx.deps.on_chat_post) |on_chat_post| on_chat_post(ctx.deps.chat_post_ctx, posted);
    return result;
}

const ChatDmArgs = struct {
    arena: std.mem.Allocator,
    member_id: []const u8,
    org_id: []const u8,
    handle: []const u8,
    body: []const u8,
    io: std.Io,
    event_out: *?chat.MessagePosted,
};

const ChatDmOpen = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    first_id: []const u8,
    second_id: []const u8,

    fn execute(input: @This(), transaction_db: sqlite.Db) anyerror!chat.ChannelView {
        return chat.openDm(transaction_db, input.io, input.arena, input.first_id, input.second_id);
    }
};

fn chatDmLocked(args: *const ChatDmArgs, state: *State) !Result {
    const db = try dbOf(state);
    const self = try orgs.memberById(db, args.arena, args.member_id) orelse return .{ .is_error = true, .text = "token has no member" };
    if (!std.mem.eql(u8, self.orgId, args.org_id)) return .{ .is_error = true, .text = "token has no member" };
    if (self.role == .viewer) return .{ .is_error = true, .text = "viewers cannot send direct messages" };
    const handle = if (std.mem.startsWith(u8, args.handle, "@")) args.handle[1..] else args.handle;
    const recipient = try db.prepare("SELECT id FROM members WHERE org_id = ? AND handle = ?");
    defer recipient.finalize();
    try recipient.bindText(1, args.org_id);
    try recipient.bindText(2, handle);
    if (!try recipient.step()) return .{ .is_error = true, .text = try std.fmt.allocPrint(args.arena, "no member @{s}", .{args.handle}) };
    const recipient_id = (try recipient.textAlloc(args.arena, 0)).?;
    const channel = db.transaction(ChatDmOpen{
        .arena = args.arena,
        .io = args.io,
        .first_id = args.member_id,
        .second_id = recipient_id,
    }, ChatDmOpen.execute) catch |err| return switch (err) {
        error.DmNeedsTwoMembers => .{ .is_error = true, .text = "dm needs two members" },
        error.MembersDifferentOrgs => .{ .is_error = true, .text = "members in different orgs" },
        else => return err,
    };
    const post_args: ChatPostArgs = .{
        .arena = args.arena,
        .member_id = args.member_id,
        .channel = channel.id,
        .body = args.body,
        .thread = null,
        .io = args.io,
        .event_out = args.event_out,
    };
    return chatPostLocked(&post_args, state);
}

fn chatDm(ctx: *Ctx) anyerror!Result {
    if (requireScope(ctx)) |refused| return refused;
    const unbound: Result = .{ .is_error = true, .text = "token has no member" };
    const member_id = ctx.identity.member_id orelse return unbound;
    const org_id = ctx.identity.org_id orelse return unbound;
    const args = ctx.args;
    const handle_value: ?std.json.Value = if (args) |value| (if (value == .object) value.object.get("handle") else null) else null;
    const body_value: ?std.json.Value = if (args) |value| (if (value == .object) value.object.get("body") else null) else null;
    var issues: std.ArrayList([]const u8) = .empty;
    if (handle_value == null or handle_value.? != .string) try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at handle", .{jsKind(handle_value)}));
    if (body_value == null or body_value.? != .string) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s} at body", .{jsKind(body_value)}));
    } else {
        const units = parity.utf16Len(body_value.?.string) catch return error.InvalidUtf8;
        if (units < 1) try issues.append(ctx.arena, "Too small: expected string to have >=1 characters at body");
        if (units > 8000) try issues.append(ctx.arena, "Too big: expected string to have <=8000 characters at body");
    }
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool chat_dm: {s}", .{try std.mem.join(ctx.arena, "\n", issues.items)}),
    };
    var event: ?chat.MessagePosted = null;
    const result = try ctx.app.withLock(&ChatDmArgs{
        .arena = ctx.arena,
        .member_id = member_id,
        .org_id = org_id,
        .handle = handle_value.?.string,
        .body = body_value.?.string,
        .io = ctx.app.io,
        .event_out = &event,
    }, chatDmLocked);
    if (event) |posted| if (ctx.deps.on_chat_post) |on_chat_post| on_chat_post(ctx.deps.chat_post_ctx, posted);
    return result;
}

// ---- report ----

const ReportArgs = struct { app: *App, run_id: []const u8, text: []const u8, now: i64 };

fn insertReport(args: *const ReportArgs, state: *State) !void {
    const id = ids.uuidV7(args.app.io);
    try manager.insertEventPlain(try dbOf(state), .{ .kind = .message, .source = "mcp", .run_id = args.run_id, .body = args.text }, &id, args.now);
}

/// `report`: `text` is a string of at most 4000 characters. zod 4 counts code points (checked
/// against SDK 1.32.2: 4000 emoji pass, 4001 fail), not UTF-16 units. Extra keys are ignored.
fn report(ctx: *Ctx) anyerror!Result {
    // TS validates first and checks the scope in the handler, so a token without the scope sees a
    // validation error there. Checking the scope first changes nothing a scoped token sees and
    // stops the others from probing the argument rules.
    if (requireScope(ctx)) |refused| return refused;
    const text_value: ?std.json.Value = if (ctx.args) |args| (if (args == .object) args.object.get("text") else null) else null;
    const text = switch (text_value orelse return invalidArguments(ctx.arena, "report", "Invalid input: expected string, received undefined", "text")) {
        .string => |s| s,
        else => return invalidArguments(ctx.arena, "report", try std.fmt.allocPrint(ctx.arena, "Invalid input: expected string, received {s}", .{jsKind(text_value)}), "text"),
    };
    const chars = std.unicode.utf8CountCodepoints(text) catch return error.InvalidUtf8;
    if (chars > max_report_chars) {
        return invalidArguments(ctx.arena, "report", try std.fmt.allocPrint(ctx.arena, "Too big: expected string to have <={d} characters", .{max_report_chars}), "text");
    }
    if (ctx.deps.on_report) |on_report| {
        try on_report(ctx.deps.ctx, ctx.identity.run_id, text);
    } else {
        try ctx.app.withLock(&ReportArgs{ .app = ctx.app, .run_id = ctx.identity.run_id, .text = text, .now = ids.nowMs(ctx.app.io) }, insertReport);
    }
    return .{ .text = "ok" };
}

// ---- tools/list ----

fn hasDirectReports(db: sqlite.Db, identity: tokens.Identity) !bool {
    return codes.exists(db,
        \\SELECT 1 FROM positions mine
        \\JOIN positions sub ON sub.reports_to = mine.id AND sub.org_id = mine.org_id
        \\JOIN members m ON m.id = sub.member_id AND m.org_id = mine.org_id
        \\WHERE mine.member_id = ?1 AND mine.org_id = ?2 AND m.id != mine.member_id
        \\  AND m.role != 'viewer' AND NOT (m.kind = 'agent' AND m.paused = 1)
    , &.{ .{ .text = identity.member_id.? }, .{ .text = identity.org_id.? } });
}

pub fn visibleNames(arena: std.mem.Allocator, app: *App, identity: tokens.Identity) ![]const []const u8 {
    const member = identity.org_id != null and identity.member_id != null;
    const candidate = identity.org_id != null and identity.candidate_id != null;
    const has_reports = member and identity.hasScope("board") and try codes.run(app, identity, hasDirectReports);
    var names: std.ArrayList([]const u8) = .empty;
    for (table) |tool| {
        if (tool.scopeFor(identity)) |scope| {
            if (!identity.hasScope(scope)) continue;
            if (std.mem.eql(u8, scope, "interview")) {
                if (!candidate) continue;
            } else if (!member and !std.mem.eql(u8, scope, "report")) continue;
            if (tool.requires_reports and !has_reports) continue;
        }
        try names.append(arena, tool.name);
    }
    return names.items;
}

/// The embedded `contract/mcp-tools.json`, what the TS server answers `tools/list` with plus the
/// `scope` field the dump adds.
pub const dump = @embedFile("mcp_tools_json");

/// `{"tools":[...]}` in the order and shape of the SDK's ListTools handler: name, description,
/// inputSchema, execution. `scope` is the dump's own addition and never goes on the wire. The
/// schemas keep the dump's key order.
pub fn writeToolsList(arena: std.mem.Allocator, jw: *std.json.Stringify, names: ?[]const []const u8) !void {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, dump, .{});
    try jw.beginObject();
    try jw.objectField("tools");
    try jw.beginArray();
    if (names) |selected| {
        for (selected) |name| {
            for (parsed.array.items) |entry| {
                if (std.mem.eql(u8, entry.object.get("name").?.string, name)) {
                    try writeToolSchema(jw, entry);
                    break;
                }
            }
        }
    } else {
        for (parsed.array.items) |entry| try writeToolSchema(jw, entry);
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeToolSchema(jw: *std.json.Stringify, entry: std.json.Value) !void {
    try jw.beginObject();
    inline for (.{ "name", "description", "inputSchema", "execution" }) |key| {
        if (entry.object.get(key)) |field| {
            try jw.objectField(key);
            try jw.write(field);
        }
    }
    try jw.endObject();
}

// ---- tests ----

const testing = std.testing;

test "mcp: the tool table has the names and scopes of the contract dump, in order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), dump, .{});
    try testing.expectEqual(table.len, parsed.array.items.len);
    for (parsed.array.items, table) |entry, tool| {
        try testing.expectEqualStrings(entry.object.get("name").?.string, tool.name);
        const scope = entry.object.get("scope").?;
        if (tool.scope) |expected| try testing.expectEqualStrings(expected, scope.string) else try testing.expect(scope == .null);
    }
}

test "mcp: tools/list drops the dump's scope field and keeps the SDK key order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try writeToolsList(arena.allocator(), &jw, null);
    const text = out.written();
    try testing.expect(std.mem.startsWith(u8, text, "{\"tools\":[{\"name\":\"approvals_decide\",\"description\":"));
    // A tool's own argument may be called scope (memory has one), so look at the top level only.
    const listed = (try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{})).object.get("tools").?.array.items;
    for (listed) |entry| try testing.expect(entry.object.get("scope") == null);
    try testing.expect(std.mem.find(u8, text, "{\"name\":\"whoami\",\"description\":\"Identify the run and member for this token\",\"inputSchema\":{\"properties\":{},\"type\":\"object\"},\"execution\":{\"taskSupport\":\"forbidden\"}}") != null);
}

test "mcp: find resolves names and nothing else" {
    try testing.expect(find("report") != null and find("whoami") != null);
    try testing.expect(find("Report") == null and find("") == null and find("report ") == null);
}

test "mcp: text that is not a string names the type it got" {
    try testing.expectEqualStrings("undefined", jsKind(null));
    try testing.expectEqualStrings("null", jsKind(.null));
    try testing.expectEqualStrings("array", jsKind(.{ .array = .init(testing.allocator) }));
    try testing.expectEqualStrings("number", jsKind(.{ .integer = 5 }));
}
