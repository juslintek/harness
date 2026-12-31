const std = @import("std");
const app = @import("../app.zig");
const board = @import("../board/repo.zig");
const channels = @import("../chat/channels.zig");
const chat = @import("../chat/repo.zig");
const heartbeat = @import("../heartbeat/triggers.zig");
const ids = @import("../ids.zig");
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const estimates = @import("../tracking/estimates.zig");
const roster = @import("team_roster.zig");
const tools = @import("tools.zig");

const Delegation = struct {
    result: tools.Result,
    created: heartbeat.TaskChange,
    moved: ?heartbeat.TaskChange,
    announcement: chat.MessagePosted,
};

const Outcome = union(enum) { delegated: Delegation, refused: tools.Result };

fn refused(message: []const u8) Outcome {
    return .{ .refused = .{ .text = message, .is_error = true } };
}

fn projectChannel(db: sqlite.Db, io: std.Io, arena: std.mem.Allocator, project_id: []const u8) !chat.ChannelView {
    try channels.ensureProject(db, io, arena, project_id);
    const stmt = try db.prepare("SELECT id FROM channels WHERE kind = 'project' AND project_id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, project_id);
    if (!try stmt.step()) return error.CorruptRow;
    const channel_id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow;
    return try chat.getChannel(db, arena, channel_id) orelse error.CorruptRow;
}

const Request = struct {
    task: tools.TaskArgs,
    io: std.Io,
    handle: []const u8,
    title: []const u8,
    description: []const u8,
    estimate: ?i64,

    fn write(request: Request, db: sqlite.Db) !Outcome {
        const arena = request.task.arena;
        const member_id = request.task.member_id;
        const actor = try orgs.memberById(db, arena, member_id) orelse return .{ .refused = tools.no_member };
        if (!std.mem.eql(u8, actor.orgId, request.task.org_id) or (actor.kind == .agent and actor.paused)) {
            return .{ .refused = tools.no_member };
        }
        const parent = switch (try request.task.resolve(db, true)) {
            .found => |task| task,
            .refused => |result| return .{ .refused = result },
        };
        if (std.mem.eql(u8, parent.status, "done") or std.mem.eql(u8, parent.status, "cancelled")) {
            return refused("the task is closed");
        }
        const target = try roster.reportByHandle(db, arena, actor.orgId, member_id, request.handle) orelse
            return refused(try std.fmt.allocPrint(arena, "@{s} is not one of your reports", .{request.handle}));
        const permission = try access.projectAccess(db, arena, .{ .member = target }, parent.projectId);
        if (permission != .write and permission != .admin) {
            return refused(try std.fmt.allocPrint(arena, "@{s} cannot work on this project", .{request.handle}));
        }

        const now = ids.nowMs(request.io);
        const id = ids.uuidV7(request.io);
        const child = try board.createTask(db, arena, .{
            .id = &id,
            .projectId = parent.projectId,
            .parentId = parent.id,
            .title = request.title,
            .description = request.description,
            .status = "backlog",
            .assigneeId = target,
            .estimateMinutes = request.estimate,
            .createdBy = member_id,
            .now = now,
        });
        if (request.estimate) |minutes| {
            try estimates.addAgentInTransaction(db, request.io, child.id, member_id, .planner, minutes, null);
        }

        var moved: ?heartbeat.TaskChange = null;
        var reason: ?[]const u8 = null;
        if (!std.mem.eql(u8, parent.status, "in_progress")) {
            const result = try board.transitionLocked(db, arena, parent, member_id, .{ .move = .{ .to = .in_progress } }, now);
            switch (result) {
                .task => |task| moved = .{ .kind = .moved, .task = task, .by = member_id, .from = parent.status },
                else => reason = @tagName(result),
            }
        }

        const channel = try projectChannel(db, request.io, arena, parent.projectId);
        const body = try std.fmt.allocPrint(arena, "@{s}: #{d} {s}", .{ request.handle, child.number, request.title });
        const message = try chat.postMessageInTx(db, request.io, arena, .{
            .channel_id = channel.id,
            .author_id = member_id,
            .body = body,
        });
        const result = if (reason) |why|
            try std.fmt.allocPrint(arena, "#{d} (the parent stays {s}: {s})", .{ child.number, parent.status, why })
        else
            try std.fmt.allocPrint(arena, "#{d}", .{child.number});
        return .{ .delegated = .{
            .result = .{ .text = result },
            .created = .{ .kind = .created, .task = child, .by = member_id },
            .moved = moved,
            .announcement = .{ .channel = channel, .message = message },
        } };
    }

    fn locked(request: *const Request, state: *app.State) !Outcome {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        const outcome = db.transaction(request.*, write) catch |err| switch (err) {
            error.RemoteLeaseUnavailable => return refused("home instance is unavailable, nothing was changed"),
            else => return err,
        };
        if (outcome == .delegated) {
            const delegation = outcome.delegated;
            observeTask(db, request.task.arena, state, delegation.created);
            if (delegation.moved) |change| observeTask(db, request.task.arena, state, change);
            heartbeat.recordChatPostedLocked(db, request.task.arena, state, delegation.announcement) catch |err| {
                std.log.err("chat heartbeat effect recording failed: {t}", .{err});
            };
        }
        return outcome;
    }
};

fn observeTask(db: sqlite.Db, arena: std.mem.Allocator, state: *app.State, change: heartbeat.TaskChange) void {
    heartbeat.recordTaskChangeLocked(db, arena, state, change) catch |err| {
        std.log.err("board task effect recording failed: {t}", .{err});
    };
}

pub fn run(ctx: *tools.Ctx) anyerror!tools.Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    const reference = try tools.TaskReference.parse(ctx.arena, args.get("task"));
    var issues: std.ArrayList([]const u8) = .empty;
    if (reference == .invalid) {
        try issues.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} at task", .{reference.invalid}));
    }
    if (!args.contains("to")) try issues.append(ctx.arena, "Invalid input: expected string, received undefined at to");
    const target = try tools.taskStringArg(ctx.arena, &issues, "to", args.get("to"), false, null);
    if (!args.contains("title")) try issues.append(ctx.arena, "Invalid input: expected string, received undefined at title");
    const title = try tools.taskStringArg(ctx.arena, &issues, "title", args.get("title"), true, 200);
    const description = try tools.taskStringArg(ctx.arena, &issues, "description", args.get("description"), false, 20000);
    const estimate: ?i64 = if (args.get("estimateMinutes")) |value|
        @intCast(try tools.boundedIntegerArg(ctx.arena, &issues, "estimateMinutes", value, .positive, tools.max_safe_integer, 0))
    else
        null;
    if (issues.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) }),
    };
    if (tools.requireScope(ctx)) |refusal| return refusal;
    const task = tools.TaskArgs.fromContext(ctx, reference.valid) orelse return tools.no_member;
    const handle = target.?;
    const outcome = try ctx.app.withLock(&Request{
        .task = task,
        .io = ctx.app.io,
        .handle = if (std.mem.startsWith(u8, handle, "@")) handle[1..] else handle,
        .title = title.?,
        .description = description orelse "",
        .estimate = estimate,
    }, Request.locked);
    switch (outcome) {
        .refused => |result| return result,
        .delegated => |delegation| {
            if (ctx.deps.on_task_change) |publish| {
                publish(ctx.deps.task_change_ctx, delegation.created);
                if (delegation.moved) |change| publish(ctx.deps.task_change_ctx, change);
            }
            if (ctx.deps.on_chat_post) |publish| publish(ctx.deps.chat_post_ctx, delegation.announcement);
            return delegation.result;
        },
    }
}
