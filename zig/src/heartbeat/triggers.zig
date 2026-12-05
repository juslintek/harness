const std = @import("std");
const access = @import("../orgs/access.zig");
const app_mod = @import("../app.zig");
const board = @import("../board/repo.zig");
const ids = @import("../ids.zig");
const logs = @import("../logs/api.zig");
const log_text = @import("../logs/text.zig");
const orgs = @import("../orgs/repo.zig");
const policies = @import("../policies/resolve.zig");
const sqlite = @import("../db/sqlite.zig");
const repo = @import("repo.zig");

const Allocator = std.mem.Allocator;
const hour_ms: i64 = 3_600_000;

pub const ChangeKind = enum { created, assigned, updated, commented };

pub const TaskChange = struct {
    kind: ChangeKind,
    task: board.TaskView,
    by: []const u8,
    comment: ?board.CommentView = null,
};

pub fn recordTaskChangeLocked(db: sqlite.Db, arena: Allocator, state: *app_mod.State, change: TaskChange) !void {
    switch (change.kind) {
        .created, .assigned => {
            const member_id = change.task.assigneeId orelse return;
            if (std.mem.eql(u8, member_id, change.by)) return;
            try recordWake(db, arena, state, change, member_id, .assignment, null);
        },
        .commented => {
            const comment = change.comment orelse return error.MissingComment;
            const targets = [_]?[]const u8{ change.task.assigneeId, change.task.holderId };
            for (targets, 0..) |maybe_id, i| {
                const member_id = maybe_id orelse continue;
                if (i == 1 and targets[0] != null and std.mem.eql(u8, targets[0].?, member_id)) continue;
                try recordWake(db, arena, state, change, member_id, .comment, comment.body);
            }
        },
        .updated => {},
    }
}

fn recordWake(
    db: sqlite.Db,
    arena: Allocator,
    state: *app_mod.State,
    change: TaskChange,
    member_id: []const u8,
    reason: repo.Reason,
    excerpt: ?[]const u8,
) !void {
    var pending_key: ?[]u8 = null;
    errdefer if (pending_key) |key| state.gpa.free(key);
    var context: RecipientContext = .{
        .arena = arena,
        .state = state,
        .change = change,
        .member_id = member_id,
        .reason = reason,
        .excerpt = excerpt,
        .pending_key = &pending_key,
    };
    try db.transaction(&context, recordRecipient);
    if (!context.eligible) return;
    if (context.capped) try logCap(db, context.arena, state, context.member_id, context.member_handle, context.cap, context.now, &pending_key);
    if (context.capped or context.excerpt != null) context.detail = try detailJson(context.arena, context.excerpt, if (context.capped) "hourly" else null);
    try repo.insertWake(db, state.io, .{
        .member_id = context.member_id,
        .reason = reason,
        .task_id = change.task.id,
        .caused_by = change.by,
        .detail = context.detail,
        .status = if (context.capped) .skipped else .pending,
        .now = context.now,
    });
}

const RecipientContext = struct {
    arena: Allocator,
    state: *app_mod.State,
    change: TaskChange,
    member_id: []const u8,
    reason: repo.Reason,
    excerpt: ?[]const u8,
    pending_key: *?[]u8,
    member_handle: []const u8 = "",
    cap: i64 = 0,
    eligible: bool = false,
    capped: bool = false,
    now: i64 = 0,
    detail: ?[]const u8 = null,
};

fn recordRecipient(context: *RecipientContext, db: sqlite.Db) !void {
    const member = try orgs.memberById(db, context.arena, context.member_id) orelse return;
    if (member.kind != .agent or member.paused or std.mem.eql(u8, context.change.by, member.id)) return;
    const permission = try access.projectAccess(db, context.arena, .{ .member = member.id }, context.change.task.projectId);
    if (permission != .write and permission != .admin) return;

    const now = ids.nowMs(context.state.io);
    const started = try repo.startedRunsSince(db, member.id, now - hour_ms);
    const cap = try policies.maxRunsPerHour(db, context.arena, member.id);
    const capped = started >= cap;
    context.eligible = true;
    context.capped = capped;
    context.now = now;
    context.member_handle = member.handle;
    context.cap = cap;
}

fn publishCapMemo(state: *app_mod.State, key: []const u8, now: i64, pending_key: *?[]u8) void {
    if (state.cap_logged.getPtr(key)) |last| {
        last.* = now;
    } else {
        state.cap_logged.putAssumeCapacity(pending_key.*.?, now);
        pending_key.* = null;
    }
}

fn capLogDue(state: *app_mod.State, key: []const u8, now: i64) bool {
    if (state.cap_logged.get(key)) |last| return now - last >= hour_ms;
    return true;
}

fn detailJson(arena: Allocator, excerpt: ?[]const u8, cap: ?[]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte('{');
    if (excerpt) |body| {
        const units = try log_text.toUtf16(arena, body);
        try out.writer.writeAll("\"excerpt\":");
        try log_text.writeJsonString(&out.writer, units[0..@min(units.len, 500)]);
    }
    if (cap) |value| {
        if (excerpt != null) try out.writer.writeByte(',');
        try out.writer.writeAll("\"cap\":");
        try out.writer.writeAll(try std.json.Stringify.valueAlloc(arena, value, .{}));
    }
    try out.writer.writeByte('}');
    return out.written();
}

fn logCap(db: sqlite.Db, arena: Allocator, state: *app_mod.State, member_id: []const u8, member_handle: []const u8, cap: i64, now: i64, pending_key: *?[]u8) !void {
    const key = try std.fmt.allocPrint(arena, "cap:{s}", .{member_id});
    if (!capLogDue(state, key, now)) return;

    if (state.cap_logged.getPtr(key) == null) {
        try state.cap_logged.ensureTotalCapacity(state.gpa, state.cap_logged.count() + 1);
        pending_key.* = try state.gpa.dupe(u8, key);
    }

    const body = try std.fmt.allocPrint(arena, "wake cap reached: @{s} already had {d} runs in the last hour", .{ member_handle, cap });
    const event_id = ids.uuidV7(state.io);
    _ = try logs.appendEvent(state.gpa, db, &event_id, now, .{
        .kind = .@"error",
        .source = "heartbeat",
        .body = body,
    });
    publishCapMemo(state, key, now, pending_key);
}

test "heartbeat cap logs use a rolling hour per app state" {
    var app = app_mod.App.init(std.testing.allocator, std.testing.io);
    defer app.deinit();
    const key = "cap:agent";
    const second_key = "cap:other";
    try app.guarded.cap_logged.ensureTotalCapacity(app.gpa, 1);
    var pending_key: ?[]u8 = try app.gpa.dupe(u8, key);
    publishCapMemo(&app.guarded, key, 10_000, &pending_key);
    try std.testing.expect(capLogDue(&app.guarded, second_key, 10_001));
    pending_key = try app.gpa.dupe(u8, second_key);
    publishCapMemo(&app.guarded, second_key, 10_001, &pending_key);
    try std.testing.expectEqual(@as(?i64, 10_000), app.guarded.cap_logged.get(key));
    try std.testing.expectEqual(@as(?i64, 10_001), app.guarded.cap_logged.get(second_key));
    try std.testing.expect(pending_key == null);
    try std.testing.expect(!capLogDue(&app.guarded, key, 3_609_999));
    try std.testing.expect(capLogDue(&app.guarded, key, 3_610_000));
    publishCapMemo(&app.guarded, key, 3_610_000, &pending_key);
    try std.testing.expectEqual(@as(?i64, 3_610_000), app.guarded.cap_logged.get(key));
}
