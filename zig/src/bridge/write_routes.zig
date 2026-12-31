const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const access = @import("../orgs/access.zig");
const parity = @import("../parity.zig");

const Kind = enum { slack, telegram };
const Body = struct {
    channel_id: []const u8,
    kind: Kind,
    external_id: []const u8,
};

fn fieldString(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.InvalidBody;
    return if (value == .string) value.string else error.InvalidBody;
}

fn parseBody(call: *Call) !Body {
    const arena = call.res.arena;
    const raw = call.req.body() orelse return error.InvalidBody;
    const text = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    const normalized = try parity.normalizeJsonSurrogates(arena, text);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (value != .object) return error.InvalidBody;
    const channel_id = try fieldString(value.object, "channelId");
    const external_id = parity.jsTrim(try fieldString(value.object, "externalId"));
    const kind = std.meta.stringToEnum(Kind, try fieldString(value.object, "kind")) orelse return error.InvalidBody;
    for ([_][]const u8{ channel_id, external_id }) |field| {
        const len = parity.codePoints(field) catch return error.InvalidBody;
        if (len == 0 or len > 64) return error.InvalidBody;
    }
    return .{ .channel_id = channel_id, .kind = kind, .external_id = external_id };
}

const Caller = struct {
    arena: std.mem.Allocator,
    user_id: []const u8,

    fn isAdmin(caller: Caller, db: sqlite.Db, org_id: []const u8) !bool {
        const role = try access.orgAccess(db, caller.arena, caller.user_id, org_id) orelse return false;
        return role == .admin or role == .owner;
    }
};

const Create = struct {
    caller: Caller,
    id: []const u8,
    now: i64,
    body: Body,

    fn run(db: sqlite.Db, args: Create) !void {
        const channel_id = args.body.channel_id;
        const channel = try codes.prepared(db, "SELECT org_id, kind FROM channels WHERE id = ?", &.{.{ .text = channel_id }});
        defer channel.finalize();
        if (!try channel.step()) return error.NotFound;
        const org_id = try channel.text(0) orelse return error.CorruptRow;
        if (!try args.caller.isAdmin(db, org_id)) return error.Forbidden;
        const kind = try channel.text(1) orelse return error.CorruptRow;
        if (std.mem.eql(u8, kind, "dm") or std.mem.eql(u8, kind, "group")) return error.PrivateChannel;

        const insert = try codes.prepared(db,
            \\INSERT INTO bridges (id, org_id, channel_id, kind, external_id, created_at)
            \\VALUES (?, ?, ?, ?, ?, ?)
        , &.{
            .{ .text = args.id },                  .{ .text = org_id },                .{ .text = channel_id },
            .{ .text = @tagName(args.body.kind) }, .{ .text = args.body.external_id }, .{ .int = args.now },
        });
        defer insert.finalize();
        _ = insert.step() catch |err| {
            if (err == error.Constraint and std.mem.indexOf(u8, db.errmsg(), "UNIQUE") != null) return error.AlreadyLinked;
            return err;
        };
    }
};

pub fn createLink(call: *Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const app = call.services.app;
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(app.io))) return;
    const body = try parseBody(call);
    const id = ids.uuidV7(app.io);
    codes.runTx(app, Create{
        .caller = .{ .arena = call.res.arena, .user_id = actor.user_id },
        .id = &id,
        .now = ids.nowMs(app.io),
        .body = body,
    }, Create.run) catch |err| switch (err) {
        error.PrivateChannel => return headers.sendError(call.res, 400, "only org, team and project channels can be bridged"),
        error.AlreadyLinked => return headers.sendError(call.res, 409, "already linked"),
        else => return err,
    };
    call.res.status = 201;
    try headers.sendJson(call.res, .{ .id = @as([]const u8, &id) });
}

const Delete = struct {
    caller: Caller,
    id: []const u8,

    fn run(db: sqlite.Db, args: Delete) !void {
        const bridge = try codes.prepared(db, "SELECT org_id FROM bridges WHERE id = ?", &.{.{ .text = args.id }});
        defer bridge.finalize();
        if (!try bridge.step()) return error.NotFound;
        const org_id = try bridge.text(0) orelse return error.CorruptRow;
        if (!try args.caller.isAdmin(db, org_id)) return error.NotFound;
        const remove = try codes.prepared(db, "DELETE FROM bridges WHERE id = ?", &.{.{ .text = args.id }});
        defer remove.finalize();
        _ = try remove.step();
    }
};

pub fn deleteLink(call: *Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("id") orelse return error.NotFound);
    try codes.runTx(call.services.app, Delete{ .caller = .{ .arena = arena, .user_id = actor.user_id }, .id = id }, Delete.run);
    try headers.sendJson(call.res, .{ .ok = true });
}

pub fn linkUser(call: *Call) !void {
    try headers.sendError(call.res, 410, "link_code_required");
}
