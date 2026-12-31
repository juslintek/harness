const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const fail = @import("../orgs/fail.zig");
const guard = @import("../orgs/guard.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const policies = @import("explain.zig");
const resolve = @import("resolve.zig");
const write = @import("write.zig");

const Allocator = std.mem.Allocator;
const Query = struct { team: ?[]const u8 = null, member: ?[]const u8 = null, task: ?[]const u8 = null };
const DeleteQuery = struct { layer: ?[]const u8 = null, targetId: ?[]const u8 = null, key: ?[]const u8 = null };
const Request = struct { arena: Allocator, slug: []const u8, user_id: []const u8, query: []const u8 };

fn decode(arena: Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, raw, '+') == null) return middleware.percentDecode(arena, raw);
    const spaced = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    return middleware.percentDecode(arena, spaced);
}

fn parseQuery(comptime T: type, arena: Allocator, raw: []const u8) !T {
    const query_end = std.mem.findScalar(u8, raw, '#') orelse raw.len;
    var query: T = .{};
    var pairs = std.mem.splitScalar(u8, raw[0..query_end], '&');
    while (pairs.next()) |pair| {
        var key_value = std.mem.splitScalar(u8, pair, '=');
        const key = try decode(arena, key_value.next().?);
        if (key.len == 0) continue;
        const field = std.meta.stringToEnum(std.meta.FieldEnum(T), key) orelse return error.InvalidQuery;
        switch (field) {
            inline else => |tag| {
                const slot = &@field(query, @tagName(tag));
                if (slot.* != null) continue;
                const value = try decode(arena, key_value.rest());
                if (value.len == 0) return error.InvalidQuery;
                slot.* = value;
            },
        }
    }
    return query;
}

fn inOrg(db: sqlite.Db, comptime table: []const u8, id: []const u8, org_id: []const u8) !bool {
    return codes.exists(db, "SELECT 1 FROM " ++ table ++ " WHERE id = ?1 AND org_id = ?2", &.{ .{ .text = id }, .{ .text = org_id } });
}

fn context(db: sqlite.Db, arena: Allocator, org_id: []const u8, query: Query) !?policies.Context {
    if (query.team) |team| {
        if (!try inOrg(db, "teams", team, org_id)) return null;
    }
    if (query.task) |task| {
        if (!try inOrg(db, "tasks", task, org_id)) return null;
    }
    var ctx: policies.Context = .{ .org_id = org_id, .team_id = query.team, .member_id = query.member, .task_id = query.task };
    if (query.member) |member| {
        if (!try inOrg(db, "members", member, org_id)) return null;
        if (ctx.team_id == null) {
            if (query.task) |task| ctx.team_id = try resolve.teamOfTask(db, arena, task, org_id);
            if (ctx.team_id == null) ctx.team_id = try resolve.teamOfMember(db, arena, member, org_id);
        }
    }
    return ctx;
}

fn listLocked(db: sqlite.Db, request: Request) !?[]policies.Effective {
    const org = try orgs.orgBySlug(db, request.arena, request.slug) orelse return null;
    const member = try orgs.memberForUser(db, request.arena, org.id, request.user_id) orelse return null;
    if (!member.role.atLeast(.admin)) return error.Forbidden;
    const query = try parseQuery(Query, request.arena, request.query);
    const ctx = try context(db, request.arena, org.id, query) orelse return null;
    return try policies.list(db, request.arena, ctx, .{});
}

pub fn list(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const rows = codes.run(call.services.app, Request{
        .arena = call.res.arena,
        .slug = try middleware.percentDecode(call.res.arena, call.req.param("org") orelse ""),
        .user_id = actor.user_id,
        .query = call.req.url.query,
    }, listLocked) catch |err| switch (err) {
        error.InvalidQuery => return headers.sendError(call.res, 400, "invalid query"),
        error.Forbidden => return headers.sendError(call.res, 403, "forbidden"),
        else => return err,
    };
    try headers.sendJson(call.res, rows orelse return headers.sendNotFoundJson(call.res));
}

const WriteBody = struct { target: write.Target, value: std.json.Value };

fn orgTarget(layer: ?[]const u8, target_id: ?[]const u8, key: ?[]const u8) ?write.Target {
    const layer_tag = std.meta.stringToEnum(policies.Layer, layer orelse return null) orelse return null;
    const id = target_id orelse return null;
    const key_tag = std.meta.stringToEnum(policies.Key, key orelse return null) orelse return null;
    if (layer_tag == .harness or id.len == 0) return null;
    return .{ .layer = layer_tag, .id = id, .key = key_tag };
}

fn stringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (obj.get(name) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn parseWrite(arena: Allocator, raw: []const u8, harness: bool) !WriteBody {
    const normalized = try parity.normalizeJsonSurrogates(arena, raw);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    const obj = switch (value) {
        .object => |map| map,
        else => return error.InvalidBody,
    };
    const payload = obj.get("value") orelse return error.InvalidBody;
    const key = stringField(obj, "key");
    const expected: usize = if (harness) 2 else 4;
    if (obj.count() != expected) return error.InvalidBody;
    const target: write.Target = if (harness) .{
        .layer = .harness,
        .id = "",
        .key = std.meta.stringToEnum(policies.Key, key orelse return error.InvalidBody) orelse return error.InvalidBody,
    } else orgTarget(stringField(obj, "layer"), stringField(obj, "targetId"), key) orelse return error.InvalidBody;
    return .{ .target = target, .value = payload };
}

fn upsertLocked(db: sqlite.Db, args: guard.Args([]const u8)) !?[]const u8 {
    const scope = try guard.resolveOrg(db, args.ctx, args.slug, .admin);
    try guard.needStepUp(args.ctx);
    const body = try parseWrite(args.ctx.arena, try guard.bodyOf([]const u8, args), false);
    const target_ctx = try write.orgContext(db, args.ctx.arena, scope.org.id, body.target) orelse return error.NotFound;
    return write.set(db, args.ctx.arena, args.ctx.io, args.ctx.now, body.target, target_ctx, body.value, scope.member.id);
}

fn deleteLocked(db: sqlite.Db, args: guard.Args([]const u8)) !guard.Ok {
    const scope = try guard.resolveOrg(db, args.ctx, args.slug, .admin);
    try guard.needStepUp(args.ctx);
    const query = try parseQuery(DeleteQuery, args.ctx.arena, try guard.bodyOf([]const u8, args));
    const target = orgTarget(query.layer, query.targetId, query.key) orelse return error.InvalidQuery;
    _ = try write.orgContext(db, args.ctx.arena, scope.org.id, target) orelse return error.NotFound;
    try write.clear(db, target);
    return .{};
}

fn upsertHarnessLocked(db: sqlite.Db, args: guard.Args([]const u8)) !?[]const u8 {
    try guard.needStepUp(args.ctx);
    const body = try parseWrite(args.ctx.arena, try guard.bodyOf([]const u8, args), true);
    return write.set(db, args.ctx.arena, args.ctx.io, args.ctx.now, body.target, null, body.value, args.ctx.actor.user_id);
}

fn writeArgs(call: *routes.Call, body: ?[]const u8) !guard.Args([]const u8) {
    const arena = call.res.arena;
    const io = call.services.app.io;
    return .{
        .ctx = .{
            .arena = arena,
            .io = io,
            .actor = call.actor orelse return error.Unauthorized,
            .now = ids.nowMs(io),
        },
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .body = body,
    };
}

pub fn upsert(call: *routes.Call) anyerror!void {
    const result = fail.inTx(call.services.app, try writeArgs(call, call.req.body()), upsertLocked) catch |err| return fail.send(call.res, err);
    if (result) |reason| return headers.sendError(call.res, 400, reason);
    try headers.sendJson(call.res, guard.Ok{});
}

pub fn delete(call: *routes.Call) anyerror!void {
    const result = fail.inTx(call.services.app, try writeArgs(call, call.req.url.query), deleteLocked) catch |err| return fail.send(call.res, err);
    try headers.sendJson(call.res, result);
}

pub fn upsertHarness(call: *routes.Call) anyerror!void {
    const result = fail.inTx(call.services.app, try writeArgs(call, call.req.body()), upsertHarnessLocked) catch |err| return fail.send(call.res, err);
    if (result) |reason| return headers.sendError(call.res, 400, reason);
    try headers.sendJson(call.res, guard.Ok{});
}
