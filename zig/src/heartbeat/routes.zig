const std = @import("std");
const httpz = @import("httpz");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const app = @import("../app.zig");
const board = @import("../board/repo.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const repo = @import("repo.zig");
const sqlite = @import("../db/sqlite.zig");
const triggers = @import("triggers.zig");

const Request = struct {
    arena: std.mem.Allocator,
    req: *httpz.Request,
    slug: []const u8,
    user_id: []const u8,
};

fn queryLimit(request: Request) !i64 {
    var pairs = std.mem.splitScalar(u8, request.req.url.query, '&');
    while (pairs.next()) |pair| {
        const separator = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        const key = try middleware.percentDecode(request.arena, pair[0..separator]);
        if (!std.mem.eql(u8, key, "limit")) continue;
        const raw_limit = if (separator < pair.len) pair[separator + 1 ..] else "";
        const spaced = try request.arena.dupe(u8, raw_limit);
        std.mem.replaceScalar(u8, spaced, '+', ' ');
        const limit = parity.jsNumber(try middleware.percentDecode(request.arena, spaced));
        if (!std.math.isFinite(limit) or limit < 1 or limit > 200 or limit != @floor(limit)) return error.InvalidQuery;
        return @intFromFloat(limit);
    }
    return 50;
}

fn listLocked(db: sqlite.Db, request: Request) anyerror!?[]repo.WakeupView {
    const org = try orgs.orgBySlug(db, request.arena, request.slug) orelse return null;
    const viewer = try orgs.memberForUser(db, request.arena, org.id, request.user_id) orelse return null;
    return try repo.listWakeups(db, request.arena, org.id, viewer.id, try queryLimit(request));
}

pub fn list(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const wakeups = codes.run(call.services.app, Request{
        .arena = call.res.arena,
        .req = call.req,
        .slug = try middleware.percentDecode(call.res.arena, call.req.param("org") orelse ""),
        .user_id = actor.user_id,
    }, listLocked) catch |err| switch (err) {
        error.InvalidQuery => return headers.sendError(call.res, 400, "invalid query"),
        else => return err,
    };
    try headers.sendJson(call.res, wakeups orelse return headers.sendNotFoundJson(call.res));
}

const ManualWake = struct {
    arena: std.mem.Allocator,
    actor: routes.Actor,
    member_id: []const u8,
    body: []const u8,
};

fn taskIdFromBody(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    if (raw.len == 0) return null;
    const normalized = try parity.normalizeJsonSurrogates(arena, raw);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (value != .object) return error.InvalidBody;
    const task = value.object.get("taskId") orelse return null;
    if (task != .string or task.string.len == 0) return error.InvalidBody;
    return task.string;
}

fn manualWakeLocked(request: *const ManualWake, state: *app.State) anyerror![ids.uuid_len]u8 {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    const arena = request.arena;
    const member = try orgs.memberById(db, arena, request.member_id) orelse return error.NotFound;
    const role = try access.orgAccess(db, arena, request.actor.user_id, member.orgId) orelse return error.NotFound;
    if (!role.atLeast(.admin)) return error.Forbidden;
    const now = ids.nowMs(state.io);
    if (!sessions.hasFreshStepUp(request.actor.step_up_at, now)) return error.StepUpRequired;
    const task_id = try taskIdFromBody(arena, request.body);
    if (task_id) |id| {
        const task = try board.task(db, arena, id) orelse return error.InvalidTask;
        if (try access.projectAccess(db, arena, .{ .user = request.actor.user_id }, task.projectId) == .none) return error.InvalidTask;
        const agent_access = try access.projectAccess(db, arena, .{ .member = member.id }, task.projectId);
        if (agent_access != .write and agent_access != .admin) return error.Forbidden;
    }
    return triggers.runNowLocked(db, arena, state, member, request.actor.user_id, task_id, now);
}

pub fn manualWake(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const request: ManualWake = .{
        .arena = call.res.arena,
        .actor = actor,
        .member_id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse ""),
        .body = call.req.body() orelse "",
    };
    const id = call.services.app.withLock(&request, manualWakeLocked) catch |err| switch (err) {
        error.NotFound => return headers.sendNotFoundJson(call.res),
        error.Forbidden => return headers.sendError(call.res, 403, "forbidden"),
        error.StepUpRequired => return middleware.sendStepUpRequired(call.res),
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        error.InvalidTask => return headers.sendError(call.res, 400, "invalid task"),
        error.NotAnAgent => return headers.sendError(call.res, 400, "not an agent member"),
        error.AgentPaused => return headers.sendError(call.res, 400, "member is paused"),
        error.ViewerAgent => return headers.sendError(call.res, 409, "viewer"),
        error.WakeCap => return headers.sendError(call.res, 429, "wake_cap"),
        else => return err,
    };
    call.res.status = 202;
    try headers.sendJson(call.res, .{ .id = id[0..] });
}
