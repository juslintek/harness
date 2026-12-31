const std = @import("std");
const agents = @import("../agents/routes.zig");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const orgs = @import("../orgs/repo.zig");
const policies = @import("../policies/explain.zig");
const policy_context = @import("../policies/resolve.zig");
const profiles = @import("../profiles/repo.zig");
const JsNum = @import("../usage/routes.zig").JsNum;
const accounts = @import("preview_accounts.zig");
const registry = @import("registry.zig");
const triage = @import("triage.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;
const learn_window_ms = 30 * 24 * 60 * 60 * 1000;

const Engine = struct {
    runtime: []const u8,
    model: ?[]const u8,
    accountId: ?[]const u8 = null,

    pub fn jsonStringify(self: Engine, jw: anytype) !void {
        if (self.accountId) |id| {
            try jw.write(.{ .runtime = self.runtime, .model = self.model, .accountId = id });
        } else {
            try jw.write(.{ .runtime = self.runtime, .model = self.model });
        }
    }

    fn same(a: Engine, b: Engine) bool {
        if (!eql(u8, a.runtime, b.runtime)) return false;
        if (a.model) |model| return b.model != null and eql(u8, model, b.model.?);
        return b.model == null;
    }
};

const Profile = struct {
    org_id: []const u8,
    primary: Engine,
    fallbacks: []const Engine,
};

const Request = struct { arena: Allocator, io: std.Io, member: []const u8 };

fn fallbackEngine(value: Value) !Engine {
    if (value != .object) return error.CorruptProfile;
    const runtime = value.object.get("runtime") orelse return error.CorruptProfile;
    if (runtime != .string) return error.CorruptProfile;
    const model = value.object.get("model") orelse .null;
    const account = value.object.get("accountId") orelse .null;
    if ((model != .string and model != .null) or (account != .string and account != .null)) return error.CorruptProfile;
    return .{
        .runtime = runtime.string,
        .model = if (model == .string) model.string else null,
        .accountId = if (account == .string) account.string else null,
    };
}

fn ensureProfile(db: sqlite.Db, request: Request) !Profile {
    const member = try orgs.memberById(db, request.arena, request.member) orelse return error.NotAgentMember;
    const view = try profiles.ensure(db, request.arena, request.io, member);
    if (view.fallbacks != .array) return error.CorruptProfile;
    const engines = try request.arena.alloc(Engine, view.fallbacks.array.items.len);
    for (engines, view.fallbacks.array.items) |*engine, value| engine.* = try fallbackEngine(value);
    return .{ .org_id = member.orgId, .primary = .{ .runtime = view.runtime, .model = view.model }, .fallbacks = engines };
}

const Task = struct { difficulty: triage.Difficulty, kind: []const u8 };

fn triageOf(db: sqlite.Db, arena: Allocator, task_id: []const u8) !?Task {
    const stmt = try codes.prepared(db, "SELECT difficulty, task_type, detail FROM task_triage WHERE task_id = ?", &.{.{ .text = task_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const difficulty = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptTriage;
    const detail = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptTriage;
    _ = try std.json.parseFromSliceLeaky(Value, arena, detail, .{ .duplicate_field_behavior = .use_last });
    return .{
        .difficulty = std.meta.stringToEnum(triage.Difficulty, difficulty) orelse return error.CorruptTriage,
        .kind = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptTriage,
    };
}

const Stat = struct { runs: i64, completed: i64 };

fn statOf(db: sqlite.Db, engine: Engine, task: ?Task, since: i64) !?Stat {
    const stmt = try codes.prepared(db,
        \\SELECT COUNT(*), SUM(r.state = 'completed')
        \\FROM runs r LEFT JOIN task_triage t ON t.task_id = r.task_id
        \\WHERE r.ended_at IS NOT NULL AND r.created_at >= ?1
        \\  AND r.agent_id = ?2 AND r.model IS ?3 AND t.task_type IS ?4
    , &.{
        .{ .int = since },                               .{ .text = engine.runtime }, codes.Param.opt(engine.model),
        codes.Param.opt(if (task) |t| t.kind else null),
    });
    defer stmt.finalize();
    if (!try stmt.step() or stmt.int(0) == 0) return null;
    return .{ .runs = stmt.int(0), .completed = stmt.int(1) };
}

const Choice = struct { engine: Engine, score: JsNum, reasons: []const []const u8 };
const Ranked = struct { choice: Choice, last_used: i64 };

fn rankBefore(_: void, a: Ranked, b: Ranked) bool {
    if (a.choice.score.value != b.choice.score.value) return a.choice.score.value > b.choice.score.value;
    return a.last_used < b.last_used;
}

fn buildChoice(arena: Allocator, engine: Engine, primary: bool, task: ?Task, price: ?registry.Price, stat: ?Stat, picked: accounts.Pick) !Ranked {
    const tier: f64 = if (price) |p| (if (p.output >= 30) 3 else if (p.output >= 8) 2 else 1) else 2;
    const need: f64 = if (task) |t| (switch (t.difficulty) {
        .easy => 1,
        .medium => 2,
        .hard => 3,
    }) else 2;
    const fit = if (tier >= need) 1 - 0.15 * (tier - need) else 1 - 0.5 * (need - tier);
    const cost = if (price) |p| 1 - @min(1, (0.75 * p.input + 0.25 * p.output) / 60) else 0.5;
    const learned = if (stat) |s| @as(f64, @floatFromInt(s.completed + 1)) / @as(f64, @floatFromInt(s.runs + 2)) else 0.5;
    const primary_bonus: f64 = if (primary) 0.05 else 0;
    const score = 0.35 * fit + 0.25 * (picked.headroom orelse 0.5) + 0.15 * cost + 0.2 * learned + primary_bonus;

    const reasons = try arena.alloc([]const u8, if (primary) 4 else 3);
    const offset: usize = if (primary) 1 else 0;
    if (primary) reasons[0] = "profile primary";
    reasons[offset] = try std.fmt.allocPrint(arena, "tier {d}{s} for {s} difficulty", .{
        @as(u8, @intFromFloat(tier)),
        if (price == null) " (no price)" else "",
        if (task) |t| @tagName(t.difficulty) else "unknown",
    });
    reasons[offset + 1] = if (picked.headroom) |head| try std.fmt.allocPrint(arena, "{d}% quota left", .{
        @as(i64, @intFromFloat(@floor(head * 100 + 0.5))),
    }) else "no quota data";
    reasons[offset + 2] = if (stat) |s| try std.fmt.allocPrint(arena, "{d}/{d} completed recently", .{ s.completed, s.runs }) else "no history";
    return .{
        .choice = .{
            .engine = .{ .runtime = engine.runtime, .model = engine.model, .accountId = picked.id },
            .score = .{ .value = score },
            .reasons = reasons,
        },
        .last_used = picked.last_used,
    };
}

const RankRequest = struct {
    request: Request,
    profile: Profile,
    task_id: ?[]const u8,
    agents: []const agents.View,
};

fn allowedRuntime(allowed: Value, runtime: []const u8) !bool {
    switch (allowed) {
        .null => return true,
        .array => |items| {
            for (items.items) |item| if (item == .string and eql(u8, item.string, runtime)) return true;
            return false;
        },
        .string => |text| return std.mem.find(u8, text, runtime) != null,
        else => return error.CorruptPolicy,
    }
}

fn rank(db: sqlite.Db, args: RankRequest) ![]Choice {
    const arena = args.request.arena;
    const org_id = args.profile.org_id;
    const team_of_task = if (args.task_id) |id| try policy_context.teamOfTask(db, arena, id, org_id) else null;
    const context: policies.Context = .{
        .org_id = org_id,
        .team_id = team_of_task orelse try policy_context.teamOfMember(db, arena, args.request.member, org_id),
        .member_id = args.request.member,
        .task_id = args.task_id,
    };
    const allowed = (try policies.list(db, arena, context, .{ .key = "router.allowedRuntimes" }))[0].value;
    const configured = (try policies.list(db, arena, context, .{ .key = "router.accountPolicy" }))[0].value;
    const account_policy = if (configured == .string) std.meta.stringToEnum(accounts.Policy, configured.string) orelse .spread else .spread;
    const now = ids.nowMs(args.request.io);
    const task = if (args.task_id) |id| try triageOf(db, arena, id) else null;
    const account_context = try accounts.Context.load(db, arena, now);
    const primary = args.profile.primary;
    var usable: std.ArrayList([]const u8) = .empty;
    for (args.agents) |agent| {
        if (agent.enabled and (agent.loggedIn orelse true)) try usable.append(arena, agent.id);
    }
    var engines: std.ArrayList(Engine) = .empty;
    try engines.append(arena, primary);
    if (args.profile.fallbacks.len != 0) {
        try engines.appendSlice(arena, args.profile.fallbacks);
    } else {
        for (usable.items) |runtime| {
            if (!eql(u8, runtime, primary.runtime)) try engines.append(arena, .{ .runtime = runtime, .model = null });
        }
    }
    var ranked: std.ArrayList(Ranked) = .empty;
    for (engines.items) |engine| {
        const ready = for (usable.items) |runtime| {
            if (eql(u8, engine.runtime, runtime)) break true;
        } else false;
        if (!ready or !try allowedRuntime(allowed, engine.runtime)) continue;
        const picked = try accounts.pick(db, arena, engine.runtime, engine.accountId, account_policy, account_context) orelse continue;
        const price = try registry.priceOf(db, engine.runtime, engine.model);
        const stat = try statOf(db, engine, task, now - learn_window_ms);
        try ranked.append(arena, try buildChoice(arena, engine, engine.same(primary), task, price, stat, picked));
    }
    std.mem.sort(Ranked, ranked.items, {}, rankBefore);
    const choices = try arena.alloc(Choice, ranked.items.len);
    for (choices, ranked.items) |*choice, row| choice.* = row.choice;
    return choices;
}

fn nonempty(text: ?[]const u8) ?[]const u8 {
    if (text) |value| if (value.len != 0) return value;
    return null;
}

pub fn get(call: *routes.Call) !void {
    const arena = call.res.arena;
    const raw = call.req.url.query;
    const member = nonempty(try query.first(arena, raw, "member")) orelse return error.InvalidQuery;
    const task = nonempty(try query.first(arena, raw, "task"));
    const app = call.services.app;
    const request: Request = .{ .arena = arena, .io = app.io, .member = member };
    const profile = codes.run(app, request, ensureProfile) catch |err| switch (err) {
        error.NotAgentMember, error.NoProfile, error.CorruptProfile, error.InvalidCard => {
            if (!@import("builtin").is_test and (err == error.CorruptProfile or err == error.InvalidCard))
                std.log.err("router preview failed to read profile: {t}", .{err});
            call.res.status = 500;
            call.res.header("content-type", "text/plain; charset=UTF-8");
            call.res.body = "Internal Server Error";
            return;
        },
        else => return err,
    };
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    const discovered = try agents.listViews(ctx, app, arena);
    return headers.sendJson(call.res, try codes.run(app, RankRequest{
        .request = request,
        .profile = profile,
        .task_id = task,
        .agents = discovered,
    }, rank));
}
