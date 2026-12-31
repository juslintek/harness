const std = @import("std");
const access = @import("../orgs/access.zig");
const app_mod = @import("../app.zig");
const board = @import("../board/repo.zig");
const codes = @import("../auth/codes.zig");
const chat = @import("../chat/repo.zig");
const ids = @import("../ids.zig");
const logs = @import("../logs/api.zig");
const log_text = @import("../logs/text.zig");
const orgs = @import("../orgs/repo.zig");
const policies = @import("../policies/resolve.zig");
const sqlite = @import("../db/sqlite.zig");
const repo = @import("repo.zig");

const Allocator = std.mem.Allocator;
const hour_ms: i64 = 3_600_000;

pub fn runNowLocked(db: sqlite.Db, arena: Allocator, state: *app_mod.State, member: orgs.MemberRow, user_id: []const u8, task_id: ?[]const u8, now: i64) ![ids.uuid_len]u8 {
    if (member.kind != .agent) return error.NotAnAgent;
    if (member.paused) return error.AgentPaused;
    if (member.role == .viewer) return error.ViewerAgent;
    const cap = try policies.maxRunsPerHour(db, arena, member.id);
    if (try repo.startedRunsSince(db, member.id, now - hour_ms) >= cap) {
        var pending_key: ?[]u8 = null;
        defer if (pending_key) |key| state.gpa.free(key);
        try logCap(db, arena, state, member.id, member.handle, cap, now, &pending_key);
        return error.WakeCap;
    }

    const id = ids.uuidV7(state.io);
    try repo.insertWakeWithId(db, &id, .{
        .member_id = member.id,
        .reason = .run_now,
        .task_id = task_id,
        .caused_by = try std.fmt.allocPrint(arena, "user:{s}", .{user_id}),
        .detail = null,
        .status = .pending,
        .now = now,
    });
    return id;
}

pub const ChangeKind = enum { created, assigned, updated, commented, checked_out, released, moved };

pub const TaskChange = struct {
    kind: ChangeKind,
    task: board.TaskView,
    by: []const u8,
    comment: ?board.CommentView = null,
    from: ?[]const u8 = null,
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
        .moved => {
            if (change.from) |from| {
                if (std.mem.eql(u8, from, change.task.status)) return;
            }
            const subtask: anyerror!void = wakeParentAssignee(db, arena, state, change);
            try wakeRetroAssignee(db, arena, state, change);
            return subtask;
        },
        .updated, .checked_out, .released => {},
    }
}

fn wakeParentAssignee(db: sqlite.Db, arena: Allocator, state: *app_mod.State, change: TaskChange) !void {
    const parent_id = change.task.parentId orelse return;
    const status = std.meta.stringToEnum(board.Status, change.task.status) orelse return;
    if (status != .in_review and status != .done and status != .cancelled) return;
    const parent = try board.task(db, arena, parent_id) orelse return;
    const assignee = parent.assigneeId orelse return;
    const excerpt = try std.fmt.allocPrint(arena, "#{d} {s} moved to {s}", .{ change.task.number, change.task.title, change.task.status });
    var parent_change = change;
    parent_change.task = parent;
    try recordWake(db, arena, state, parent_change, assignee, .subtask, excerpt);
}

fn wakeRetroAssignee(db: sqlite.Db, arena: Allocator, state: *app_mod.State, change: TaskChange) !void {
    if (!std.mem.eql(u8, change.task.status, "done")) return;
    const assignee_id = change.task.assigneeId orelse return;
    const assignee = try orgs.memberById(db, arena, assignee_id) orelse return;
    const project = try orgs.projectById(db, arena, change.task.projectId) orelse return;
    if (!std.mem.eql(u8, assignee.orgId, project.orgId)) return;
    if (try codes.exists(db, "SELECT 1 FROM wakeups WHERE task_id = ? AND reason = 'retro' LIMIT 1", &.{.{ .text = change.task.id }})) return;
    try recordWake(db, arena, state, change, assignee_id, .retro, null);
}

fn retroDetailJson(arena: Allocator, task: board.TaskView, capped: bool) ![]const u8 {
    const detail = .{ .taskId = task.id, .number = task.number, .title = task.title };
    if (capped) return std.json.Stringify.valueAlloc(arena, .{
        .taskId = detail.taskId,
        .number = detail.number,
        .title = detail.title,
        .cap = "hourly",
    }, .{});
    return std.json.Stringify.valueAlloc(arena, detail, .{});
}

/// The message must already be committed. The app lock protects cap bookkeeping.
pub fn recordChatPostedLocked(db: sqlite.Db, arena: Allocator, state: *app_mod.State, event: chat.MessagePosted) !void {
    for (event.message.mentions) |member_id| {
        if (event.message.authorId) |author_id| {
            if (std.mem.eql(u8, author_id, member_id)) continue;
        }
        var mention: ChatMention = .{ .arena = arena, .state = state, .event = event, .member_id = member_id };
        defer if (mention.pending_key) |key| state.gpa.free(key);
        try db.transaction(&mention, recordChatMention);
        if (mention.log_key) |key| publishCapMemo(state, key, mention.now, &mention.pending_key);
    }
}

const ChatMention = struct {
    arena: Allocator,
    state: *app_mod.State,
    event: chat.MessagePosted,
    member_id: []const u8,
    pending_key: ?[]u8 = null,
    log_key: ?[]const u8 = null,
    now: i64 = 0,
};

fn recordChatMention(mention: *ChatMention, db: sqlite.Db) !void {
    const arena = mention.arena;
    const state = mention.state;
    const channel_id = mention.event.channel.id;
    const member = try orgs.memberById(db, arena, mention.member_id) orelse return;
    if (member.kind != .agent or member.paused) return;
    const channel = try chat.getChannel(db, arena, channel_id) orelse return;
    const permission = try chat.channelAccess(db, arena, member.id, channel.id);
    if (permission == .none or (channel.projectId != null and permission != .write)) return;

    mention.now = ids.nowMs(state.io);
    const started = try repo.startedRunsSince(db, member.id, mention.now - hour_ms);
    const cap = try policies.maxRunsPerHour(db, arena, member.id);
    const capped = started >= cap;
    if (capped) mention.log_key = try appendCapLog(db, arena, state, member.id, member.handle, cap, mention.now, &mention.pending_key);
    try repo.insertWake(db, state.io, .{
        .member_id = member.id,
        .reason = .mention,
        .channel_id = channel.id,
        .message_id = mention.event.message.id,
        .caused_by = mention.event.message.authorId,
        .detail = try detailJson(arena, mention.event.message.body, if (capped) "hourly" else null),
        .status = if (capped) .skipped else .pending,
        .now = mention.now,
    });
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
    const caused_by = if (reason == .retro) null else change.by;
    var context: RecipientContext = .{
        .arena = arena,
        .state = state,
        .project_id = change.task.projectId,
        .member_id = member_id,
        .caused_by = caused_by,
        .pending_key = &pending_key,
    };
    try db.transaction(&context, recordRecipient);
    if (!context.eligible) return;
    if (context.capped) try logCap(db, context.arena, state, context.member_id, context.member_handle, context.cap, context.now, &pending_key);
    const detail = if (reason == .retro)
        try retroDetailJson(arena, change.task, context.capped)
    else if (context.capped or excerpt != null)
        try detailJson(arena, excerpt, if (context.capped) "hourly" else null)
    else
        null;
    try repo.insertWake(db, state.io, .{
        .member_id = context.member_id,
        .reason = reason,
        .task_id = change.task.id,
        .caused_by = caused_by,
        .detail = detail,
        .status = if (context.capped) .skipped else .pending,
        .now = context.now,
    });
}

const RecipientContext = struct {
    arena: Allocator,
    state: *app_mod.State,
    project_id: []const u8,
    member_id: []const u8,
    caused_by: ?[]const u8,
    pending_key: *?[]u8,
    member_handle: []const u8 = "",
    cap: i64 = 0,
    eligible: bool = false,
    capped: bool = false,
    now: i64 = 0,
};

fn recordRecipient(context: *RecipientContext, db: sqlite.Db) !void {
    const member = try orgs.memberById(db, context.arena, context.member_id) orelse return;
    if (member.kind != .agent or member.paused) return;
    if (context.caused_by) |by| {
        if (std.mem.eql(u8, by, member.id)) return;
    }
    const permission = try access.projectAccess(db, context.arena, .{ .member = member.id }, context.project_id);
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
    if (try appendCapLog(db, arena, state, member_id, member_handle, cap, now, pending_key)) |key| {
        publishCapMemo(state, key, now, pending_key);
    }
}

pub const CapNotice = struct {
    arena: Allocator,
    member_id: []const u8,
    handle: []const u8,
    cap: i64,
    now: i64,

    pub fn report(notice: CapNotice, app: *app_mod.App) !void {
        try app.withLock(notice, reportLocked);
    }

    fn reportLocked(notice: CapNotice, state: *app_mod.State) !void {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        var pending_key: ?[]u8 = null;
        defer if (pending_key) |key| state.gpa.free(key);
        try logCap(db, notice.arena, state, notice.member_id, notice.handle, notice.cap, notice.now, &pending_key);
    }
};

fn appendCapLog(db: sqlite.Db, arena: Allocator, state: *app_mod.State, member_id: []const u8, member_handle: []const u8, cap: i64, now: i64, pending_key: *?[]u8) !?[]const u8 {
    const key = try std.fmt.allocPrint(arena, "cap:{s}", .{member_id});
    if (!capLogDue(state, key, now)) return null;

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
    return key;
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

test "heartbeat: chat mentions recheck access and keep the hourly skip and log atomic" {
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, paused, created_at) VALUES
        \\('author', 'org', 'agent', 'author', 'author', 'Author', 'member', 0, 1),
        \\('reader', 'org', 'agent', 'reader', 'reader', 'Reader', 'viewer', 0, 1),
        \\('paused', 'org', 'agent', 'paused', 'paused', 'Paused', 'member', 1, 1),
        \\('removed', 'org', 'agent', 'removed', 'removed', 'Removed', 'member', 0, 1);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('human', 'org', 'human', 'human', 'human', 'Human', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('p', 'org', 'P', 'Project', 1);
        \\INSERT INTO channels (id, org_id, kind, name, project_id, created_at) VALUES
        \\('group', 'org', 'group', 'Group', NULL, 1), ('project', 'org', 'project', 'Project', 'p', 1);
        \\INSERT INTO channel_members (channel_id, member_id) VALUES
        \\('group', 'author'), ('group', 'reader'), ('group', 'paused'), ('group', 'removed'), ('group', 'human');
        \\INSERT INTO messages (id, channel_id, author_id, body, created_at) VALUES
        \\('first', 'group', 'author', 'hello', 1), ('second', 'group', 'author', 'hello', 1),
        \\('third', 'group', 'author', 'hello', 1), ('project-msg', 'project', 'author', 'hello', 1);
        \\DELETE FROM channel_members WHERE channel_id = 'group' AND member_id = 'removed';
    );
    const db = fixture.db;
    const Context = struct {
        db: sqlite.Db,
        arena: Allocator,
        event: chat.MessagePosted,
        fn record(ctx: @This(), state: *app_mod.State) !void {
            try recordChatPostedLocked(ctx.db, ctx.arena, state, ctx.event);
        }
    };
    const prefix = comptime blk: {
        var chars: [499]u8 = undefined;
        @memset(&chars, 'a');
        break :blk chars;
    };
    const body = prefix ++ "😀";
    const mentions: []const []const u8 = &.{ "author", "reader", "paused", "removed", "human" };
    var ctx = Context{ .db = db, .arena = a, .event = .{
        .channel = (try chat.getChannel(db, a, "group")).?,
        .message = .{
            .id = "first",
            .channelId = "group",
            .threadRootId = null,
            .authorId = "author",
            .author = null,
            .body = body,
            .createdAt = 1,
            .editedAt = null,
            .replyCount = 0,
            .mentions = mentions,
            .taskIds = &.{},
            .tasks = &.{},
        },
    } };
    try fixture.app.withLock(ctx, Context.record);
    {
        const wake = try db.prepare("SELECT status FROM wakeups WHERE message_id = 'first'");
        defer wake.finalize();
        try testing.expect(try wake.step());
        try testing.expectEqualStrings("pending", (try wake.text(0)).?);
    }
    const group = ctx.event.channel;
    ctx.event.channel = (try chat.getChannel(db, a, "project")).?;
    ctx.event.message.channelId = "project";
    ctx.event.message.id = "project-msg";
    ctx.event.message.mentions = &.{"reader"};
    try fixture.app.withLock(ctx, Context.record);

    try db.exec(
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
        \\VALUES ('cap', 'agent', 'reader', 'heartbeat.maxRunsPerHour', '1', 'human', 1);
        \\UPDATE wakeups SET status = 'started', run_id = 'run', started_at = unixepoch() * 1000 WHERE message_id = 'first';
        \\CREATE TRIGGER reject_test_wake BEFORE INSERT ON wakeups BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END;
    );
    ctx.event.channel = group;
    ctx.event.message.channelId = group.id;
    ctx.event.message.id = "second";
    try testing.expectError(error.Constraint, fixture.app.withLock(ctx, Context.record));
    {
        const cap_log = try db.prepare("SELECT 1 FROM events WHERE source = 'heartbeat'");
        defer cap_log.finalize();
        try testing.expect(!try cap_log.step());
    }
    try db.exec("DROP TRIGGER reject_test_wake");
    try fixture.app.withLock(ctx, Context.record);
    ctx.event.message.id = "third";
    try fixture.app.withLock(ctx, Context.record);

    const wakes = try db.prepare("SELECT member_id, status, detail FROM wakeups WHERE reason = 'mention' AND channel_id = 'group' AND caused_by = 'author' ORDER BY message_id");
    defer wakes.finalize();
    const excerpt = "{\"excerpt\":\"" ++ prefix ++ "\\ud83d\"";
    try testing.expect(try wakes.step());
    try testing.expectEqualStrings("reader", (try wakes.text(0)).?);
    try testing.expectEqualStrings("started", (try wakes.text(1)).?);
    try testing.expectEqualStrings(excerpt ++ "}", (try wakes.text(2)).?);
    for (0..2) |_| {
        try testing.expect(try wakes.step());
        try testing.expectEqualStrings("reader", (try wakes.text(0)).?);
        try testing.expectEqualStrings("skipped", (try wakes.text(1)).?);
        try testing.expectEqualStrings(excerpt ++ ",\"cap\":\"hourly\"}", (try wakes.text(2)).?);
    }
    try testing.expect(!try wakes.step());
    const counts = try db.prepare("SELECT (SELECT COUNT(*) FROM wakeups), (SELECT COUNT(*) FROM events WHERE source = 'heartbeat')");
    defer counts.finalize();
    try testing.expect(try counts.step());
    try testing.expectEqual(@as(i64, 3), counts.int(0));
    try testing.expectEqual(@as(i64, 1), counts.int(1));
}
