const std = @import("std");
const app = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const board = @import("../board/repo.zig");
const board_routes = @import("../board/routes.zig");
const sqlite = @import("../db/sqlite.zig");
const http_routes = @import("../http/routes.zig");
const tokens = @import("../mcp/tokens.zig");
const Manager = @import("../runtimes/manager.zig").Manager;
const orgs = @import("repo.zig");

pub const Effects = struct {
    run_ids: []const []const u8 = &.{},
    task_ids: []const []const u8 = &.{},
};

pub fn restrict(db: sqlite.Db, arena: std.mem.Allocator, project_id: []const u8, org_id: []const u8, now: i64) orgs.Error!Effects {
    const stmt = try codes.prepared(db,
        \\SELECT r.id FROM runs r JOIN members m ON m.id = r.member_id
        \\WHERE r.project_id = ? AND m.org_id = ? AND r.ended_at IS NULL
    , &.{ .{ .text = project_id }, .{ .text = org_id } });
    defer stmt.finalize();
    var run_ids: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) {
        const run_id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow;
        try tokens.revokeIn(db, run_id);
        try run_ids.append(arena, run_id);
    }
    return .{
        .run_ids = run_ids.items,
        .task_ids = try board.releaseHeldBy(db, arena, project_id, org_id, now),
    };
}

pub fn commit(services: *const http_routes.Services, args: anytype, comptime mutate: anytype) !Effects {
    const Args = @TypeOf(args);
    const Transaction = struct {
        const Context = struct { args: Args, manager: ?*Manager };

        fn apply(input: Args, db: sqlite.Db) !Effects {
            return mutate(db, input);
        }

        fn locked(ctx: Context, state: *app.State) !Effects {
            const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
            const effects = try db.transaction(ctx.args, apply);
            if (ctx.manager) |manager| for (effects.run_ids) |run_id| manager.signalGrantLoss(run_id);
            return effects;
        }
    };
    return services.app.withLock(Transaction.Context{ .args = args, .manager = services.manager }, Transaction.locked);
}

pub fn publish(call: *http_routes.Call, project_id: []const u8, effects: Effects) void {
    const services = call.services;
    for (effects.task_ids) |id| board_routes.publishTask(services.app, call.res.arena, services.hub, project_id, id, "released");
}
