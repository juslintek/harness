const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const Call = @import("../http/routes.zig").Call;
const Actor = @import("../http/policy.zig").Actor;

const requests = @import("requests.zig");
const Allocator = std.mem.Allocator;
const Update = requests.Update;

const Request = struct {
    arena: Allocator,
    id: []const u8,
    actor: Actor,
    now: i64,

    fn fromCall(call: *Call) !Request {
        return .{
            .arena = call.res.arena,
            .id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse ""),
            .actor = call.actor orelse return error.Unauthorized,
            .now = ids.nowMs(call.services.app.io),
        };
    }

    fn read(db: sqlite.Db, args: Request) !?Update {
        return requests.getRequest(db, args.arena, args.id);
    }

    fn deny(db: sqlite.Db, args: Request) !Update {
        const admin = try sessions.currentInstanceAdmin(db, args.actor, args.now) orelse return error.Unauthorized;
        if (!admin) return error.Forbidden;
        if (!try codes.exists(db, "SELECT 1 FROM update_requests WHERE id = ?", &.{.{ .text = args.id }})) return error.NotFound;
        return requests.deny(db, args.arena, args.id, args.actor.user_id, args.now);
    }
};

pub fn get(call: *Call) anyerror!void {
    const update = try codes.run(call.services.app, try Request.fromCall(call), Request.read);
    try headers.sendJson(call.res, update orelse return headers.sendNotFoundJson(call.res));
}

pub fn deny(call: *Call) anyerror!void {
    const args = try Request.fromCall(call);
    if (!try middleware.requireStepUp(call.res, args.actor, args.now)) return;
    const denied = codes.runTx(call.services.app, args, Request.deny) catch |err| switch (err) {
        error.NotFound => return headers.sendNotFoundJson(call.res),
        error.NotAwaitingApproval => return headers.sendError(call.res, 409, "not_awaiting_approval"),
        else => return err,
    };
    try headers.sendJson(call.res, denied);
}
