const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");

const Revocation = struct { id: []const u8, now: i64 };

fn revokePeer(db: sqlite.Db, args: Revocation) codes.Error!bool {
    const touched = try codes.touched(
        db,
        "UPDATE peers SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL RETURNING id",
        &.{ .{ .int = args.now }, .{ .text = args.id } },
    );
    return touched == 1;
}

pub fn revoke(call: *Call) !void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    if (std.mem.endsWith(u8, call.req.url.path, "/")) return headers.sendHonoNotFound(call.res);
    const app = call.services.app;
    const now = ids.nowMs(app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const raw_id = call.req.param("id") orelse return headers.sendError(call.res, 404, "not_found");
    const id = try middleware.percentDecode(call.res.arena, raw_id);
    if (!try codes.run(app, Revocation{ .id = id, .now = now }, revokePeer))
        return headers.sendError(call.res, 404, "not_found");
    try headers.sendJson(call.res, .{ .ok = true });
}
