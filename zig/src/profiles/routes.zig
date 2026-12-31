const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const orgs = @import("../orgs/repo.zig");
const repo = @import("repo.zig");

const Request = struct {
    arena: std.mem.Allocator,
    slug: []const u8,
    user_id: []const u8,
    member_id: []const u8,
};

fn readLocked(db: sqlite.Db, request: Request) !?repo.View {
    const org = try orgs.orgBySlug(db, request.arena, request.slug) orelse return null;
    const actor = try orgs.memberForUser(db, request.arena, org.id, request.user_id) orelse return null;
    if (!actor.role.atLeast(.viewer)) return error.Forbidden;
    return repo.viewOfMember(db, request.arena, request.member_id, org.id);
}

pub fn get(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const arena = call.res.arena;
    const profile = codes.run(call.services.app, Request{
        .arena = arena,
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .user_id = actor.user_id,
        .member_id = try middleware.percentDecode(arena, call.req.param("id") orelse ""),
    }, readLocked) catch |err| switch (err) {
        error.InvalidCard => return headers.sendError(call.res, 400, "invalid"),
        else => return err,
    };
    try headers.sendJson(call.res, profile orelse return headers.sendNotFoundJson(call.res));
}

const specs = @import("../agents/specs.zig");
const fail = @import("../orgs/fail.zig");
const guard = @import("../orgs/guard.zig");
const ids = @import("../ids.zig");
const body = @import("body.zig");

const Write = struct {
    ctx: guard.Ctx,
    slug: []const u8,
    member_id: []const u8,
    raw: ?[]const u8,
    agents: []const specs.Spec,

    fn fromCall(call: *routes.Call, actor: routes.Actor, now: i64) !Write {
        const arena = call.res.arena;
        return .{
            .ctx = .{ .arena = arena, .io = call.services.app.io, .actor = actor, .now = now },
            .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
            .member_id = try middleware.percentDecode(arena, call.req.param("id") orelse ""),
            .raw = call.req.body(),
            .agents = if (call.services.agents) |agents| agents.specs else &.{},
        };
    }

    fn target(request: Write, db: sqlite.Db) !orgs.MemberRow {
        const context = try guard.resolveOrg(db, request.ctx, request.slug, .admin);
        return try guard.memberInOrg(db, request.ctx, context.org.id, request.member_id) orelse error.NotFound;
    }
};

fn writeProfile(db: sqlite.Db, request: Write) !repo.View {
    const member = try request.target(db);
    const arena = request.ctx.arena;
    const input = try body.profile(try body.requestJson(arena, request.raw));
    if (specs.find(request.agents, input.runtime) == null) return error.UnknownAgent;
    for (input.fallbacks.array.items) |fallback| {
        if (specs.find(request.agents, fallback.object.get("runtime").?.string) == null) return error.UnknownAgent;
    }
    const profile = try repo.ensure(db, arena, request.ctx.io, member);
    try repo.update(db, arena, profile, input, ids.nowMs(request.ctx.io));
    return try repo.viewOfMember(db, arena, member.id, member.orgId) orelse error.NoProfile;
}

const CardResult = union(enum) { card: body.Card, issues: [][]const u8 };

fn writeCard(db: sqlite.Db, request: Write) !CardResult {
    const member = try request.target(db);
    const arena = request.ctx.arena;
    const raw = try body.requestJson(arena, request.raw);
    const profile = try repo.ensure(db, arena, request.ctx.io, member);
    var issues = body.CardIssues{ .arena = arena };
    const card = try body.card(raw, &issues) orelse return .{ .issues = issues.items.items };
    try repo.storeCard(db, arena, profile, card, ids.nowMs(request.ctx.io));
    return .{ .card = card };
}

fn writeFailure(call: *routes.Call, err: anyerror) !void {
    return switch (err) {
        error.NotAgentMember => headers.sendError(call.res, 400, "not an agent member"),
        error.NoProfile => headers.sendError(call.res, 400, "no profile"),
        error.ProfileAttachFailed => headers.sendError(call.res, 400, "profile and agent member must belong to the same org"),
        error.InvalidCard, error.Constraint => headers.sendError(call.res, 400, "invalid"),
        error.Forbidden, error.NotFound, error.InvalidBody, error.UnknownAgent, error.Conflict, error.Invalid => fail.send(call.res, err),
        else => err,
    };
}

pub fn put(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const now = ids.nowMs(call.services.app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const request = try Write.fromCall(call, actor, now);
    const profile = codes.run(call.services.app, request, writeProfile) catch |err| return writeFailure(call, err);
    try headers.sendJson(call.res, profile);
}

pub fn putCard(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const request = try Write.fromCall(call, actor, ids.nowMs(call.services.app.io));
    const result = codes.run(call.services.app, request, writeCard) catch |err| return writeFailure(call, err);
    switch (result) {
        .card => |card| try headers.sendJson(call.res, card),
        .issues => |issues| {
            call.res.status = 400;
            try headers.sendJson(call.res, .{ .@"error" = "invalid card", .issues = issues });
        },
    }
}
