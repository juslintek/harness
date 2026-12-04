//! Read-only board routes. Scope is checked while holding the database lock before query parsing.
const std = @import("std");
const httpz = @import("httpz");
const access = @import("../orgs/access.zig");
const codes = @import("../auth/codes.zig");
const headers = @import("../http/headers.zig");
const middleware = @import("../auth/middleware.zig");
const parity = @import("../parity.zig");
const repo = @import("repo.zig");
const routes = @import("../http/routes.zig");

const Allocator = std.mem.Allocator;
const Query = struct { status: ?[]const u8, assignee_id: ?[]const u8 };
const ReadResult = union(enum) { not_found, invalid_query, tasks: []repo.TaskView, members: []repo.ProjectMemberView, deps: []repo.Dependency, detail: repo.TaskDetail };
const Args = struct { arena: Allocator, user_id: []const u8, id: []const u8, query: ?*httpz.Request = null };

fn decodeQueryPart(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const spaced = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    return middleware.percentDecode(arena, spaced);
}

fn parseQuery(req: *httpz.Request, arena: Allocator) (error{InvalidQuery} || Allocator.Error)!Query {
    var status: ?[]const u8 = null;
    var assignee_id: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, req.url.query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=');
        const key = try decodeQueryPart(arena, pair[0 .. eq orelse pair.len]);
        if (key.len == 0) continue;
        const value = try decodeQueryPart(arena, if (eq) |index| pair[index + 1 ..] else "");
        if (std.mem.eql(u8, key, "status")) {
            if (status == null) status = value;
        } else if (std.mem.eql(u8, key, "assigneeId")) {
            if (assignee_id == null) assignee_id = value;
        } else return error.InvalidQuery;
    }
    if (status) |value| if (std.meta.stringToEnum(Status, value) == null) return error.InvalidQuery;
    if (assignee_id) |value| {
        const length = parity.codePoints(value) catch return error.InvalidQuery;
        if (length == 0 or length > 64) return error.InvalidQuery;
    }
    return .{ .status = status, .assignee_id = assignee_id };
}

const Status = enum { backlog, todo, in_progress, in_review, done, blocked, cancelled };

fn listLocked(db: anytype, request: Args) anyerror!ReadResult {
    if (try access.projectMember(db, request.arena, request.user_id, request.id) == null) return .not_found;
    const query = parseQuery(request.query orelse return error.InvalidQuery, request.arena) catch |err| switch (err) {
        error.InvalidQuery => return .invalid_query,
        else => return err,
    };
    return .{ .tasks = try repo.tasks(db, request.arena, request.id, query.status, query.assignee_id) };
}

fn membersLocked(db: anytype, request: Args) anyerror!ReadResult {
    if (try access.projectMember(db, request.arena, request.user_id, request.id) == null) return .not_found;
    return .{ .members = try repo.projectWriters(db, request.arena, request.id) };
}

fn depsLocked(db: anytype, request: Args) anyerror!ReadResult {
    if (try access.projectMember(db, request.arena, request.user_id, request.id) == null) return .not_found;
    return .{ .deps = try repo.dependencies(db, request.arena, request.id) };
}

fn detailLocked(db: anytype, request: Args) anyerror!ReadResult {
    const task = try repo.task(db, request.arena, request.id) orelse return .not_found;
    if (try access.projectMember(db, request.arena, request.user_id, task.projectId) == null) return .not_found;
    return .{ .detail = (try repo.detail(db, request.arena, request.id)) orelse return .not_found };
}

fn result(call: *routes.Call, answer: anyerror!ReadResult) !void {
    const value = answer catch |err| {
        const mapped = headers.mapError(err);
        return headers.sendError(call.res, mapped.status, mapped.message);
    };
    switch (value) {
        .not_found => return headers.sendNotFoundJson(call.res),
        .invalid_query => return headers.sendError(call.res, 400, "invalid query"),
        .tasks => |rows| try headers.sendJson(call.res, rows),
        .members => |rows| try headers.sendJson(call.res, rows),
        .deps => |rows| try headers.sendJson(call.res, rows),
        .detail => |row| try headers.sendJson(call.res, row),
    }
}

fn args(call: *routes.Call, query: bool) anyerror!Args {
    const actor = call.actor orelse return error.Unauthorized;
    return .{
        .arena = call.res.arena,
        .user_id = actor.user_id,
        .id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse ""),
        .query = if (query) call.req else null,
    };
}

pub fn listTasks(call: *routes.Call) anyerror!void {
    const a = try args(call, true);
    try result(call, codes.run(call.services.app, a, listLocked));
}

pub fn listMembers(call: *routes.Call) anyerror!void {
    const a = try args(call, false);
    try result(call, codes.run(call.services.app, a, membersLocked));
}

pub fn listDeps(call: *routes.Call) anyerror!void {
    const a = try args(call, false);
    try result(call, codes.run(call.services.app, a, depsLocked));
}

pub fn taskDetail(call: *routes.Call) anyerror!void {
    const a = try args(call, false);
    try result(call, codes.run(call.services.app, a, detailLocked));
}

test {
    _ = @import("routes_test.zig");
}
