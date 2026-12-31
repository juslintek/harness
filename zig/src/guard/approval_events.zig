const std = @import("std");
const app_mod = @import("../app.zig");
const c = @import("../db/c.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const sessions = @import("../auth/sessions.zig");
const topics = @import("../realtime/topics.zig");
const approvals = @import("approvals.zig");

const Allocator = std.mem.Allocator;
const Audience = std.StringHashMapUnmanaged(i64);
const queue = "harness_approval_events";
const record = "INSERT INTO " ++ queue ++ " (" ++ approvals.row_columns ++ ") VALUES (" ++
    "NEW.id, NEW.run_id, NEW.action, NEW.l1, NULL, NEW.status, NEW.decided_by, NEW.created_at, NEW.expires_at, NEW.decided_at);";

pub const Stream = struct {
    app: *app_mod.App,
    registry: *topics.Registry,
    pending: ?Pending = null,
    ready: std.Io.Event = .unset,
    worker: std.Io.Group = .init,
    stop_lock: std.Io.Mutex = .init,
    stop_result: ?anyerror!void = null,
    installed: bool = false,

    pub const Pending = struct {
        ctx: *anyopaque,
        send: *const fn (*anyopaque, Allocator, approvals.View) void,
    };

    pub fn start(self: *Stream) !void {
        self.stop_lock.lockUncancelable(self.app.io);
        defer self.stop_lock.unlock(self.app.io);
        if (self.stop_result != null) return error.ApprovalStreamStopped;
        try self.app.withLock(self, installLocked);
        errdefer self.app.withLock(self, uninstallLocked) catch |err| std.log.warn("approval event queue teardown: {t}", .{err});
        try self.worker.concurrent(self.app.io, run, .{self});
    }

    pub fn stop(self: *Stream) void {
        self.stop_lock.lockUncancelable(self.app.io);
        defer self.stop_lock.unlock(self.app.io);
        if (self.stop_result != null) return;
        self.worker.cancel(self.app.io);
        self.app.withLock(self, uninstallLocked) catch |err| std.log.warn("approval event queue teardown: {t}", .{err});
    }

    pub fn stopChecked(self: *Stream) !void {
        self.stop_lock.lockUncancelable(self.app.io);
        defer self.stop_lock.unlock(self.app.io);
        if (self.stop_result) |result| return result;
        self.worker.cancel(self.app.io);
        const result = self.app.withLock(self, uninstallLocked);
        self.stop_result = result;
        return result;
    }

    fn installLocked(self: *Stream, state: *app_mod.State) !void {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        try db.transaction("CREATE TEMP TABLE " ++ queue ++ " AS SELECT " ++ approvals.row_columns ++ " FROM main.approvals WHERE 0;" ++
            "CREATE TEMP TRIGGER harness_approval_created AFTER INSERT ON main.approvals BEGIN " ++ record ++ " END;" ++
            "CREATE TEMP TRIGGER harness_approval_changed AFTER UPDATE OF status ON main.approvals " ++
            "WHEN NEW.status <> OLD.status BEGIN " ++ record ++ " END;", execSql);
        _ = c.sqlite3_update_hook(db.handle, onUpdate, self);
        self.installed = true;
    }

    fn uninstallLocked(self: *Stream, state: *app_mod.State) !void {
        if (!self.installed) return;
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        _ = c.sqlite3_update_hook(db.handle, null, null);
        try db.transaction(
            "DROP TRIGGER temp.harness_approval_created; DROP TRIGGER temp.harness_approval_changed; DROP TABLE temp." ++ queue,
            execSql,
        );
        self.installed = false;
    }

    fn execSql(sql: [:0]const u8, db: sqlite.Db) sqlite.Error!void {
        return db.exec(sql);
    }

    fn onUpdate(ctx: ?*anyopaque, operation: c_int, schema: [*:0]const u8, table: [*:0]const u8, _: i64) callconv(.c) void {
        if (operation != c.insert or !std.mem.eql(u8, std.mem.span(schema), "temp") or
            !std.mem.eql(u8, std.mem.span(table), queue)) return;
        const self: *Stream = @ptrCast(@alignCast(ctx.?));
        self.ready.set(self.app.io);
    }

    const Drain = struct { stream: *Stream, arena: Allocator };
    const Batch = struct { rows: []const approvals.Row, last: i64 };

    fn drainLocked(args: Drain, state: *app_mod.State) !Batch {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        if (db.inTransaction()) return error.OpenApprovalTransaction;
        var rows: std.ArrayList(approvals.Row) = .empty;
        var last: i64 = 0;
        {
            const read = try db.prepare("SELECT " ++ approvals.row_columns ++ ", rowid FROM temp." ++ queue ++ " ORDER BY rowid LIMIT 32");
            defer read.finalize();
            while (try read.step()) {
                try rows.append(args.arena, try approvals.readRow(read, args.arena));
                last = read.int(10);
            }
        }
        if (rows.items.len == 0) {
            args.stream.ready.reset();
            return .{ .rows = &.{}, .last = 0 };
        }
        return .{ .rows = rows.items, .last = last };
    }

    const Ack = struct { arena: Allocator, last: i64 };

    fn acknowledgeLocked(args: Ack, state: *app_mod.State) !Audience {
        const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
        if (db.inTransaction()) return error.OpenApprovalTransaction;
        const audience = try sessions.activeAdminSessions(db, args.arena, ids.nowMs(state.io));
        const remove = try db.prepare("DELETE FROM temp." ++ queue ++ " WHERE rowid <= ?");
        defer remove.finalize();
        try remove.bindInt(1, args.last);
        _ = try remove.step();
        return audience;
    }

    fn run(self: *Stream) void {
        const io = self.app.io;
        while (true) {
            io.checkCancel() catch return;
            self.ready.wait(io) catch return;
            var arena: std.heap.ArenaAllocator = .init(self.app.gpa);
            defer arena.deinit();
            self.dispatch(arena.allocator()) catch |err| {
                std.log.warn("approval event queue: {t}", .{err});
                io.sleep(.fromMilliseconds(100), .awake) catch return;
            };
        }
    }

    const Recipient = struct { io: std.Io, topic: []const u8, audience: *const Audience };

    fn matches(recipient: Recipient, info: topics.Info) bool {
        if (!std.mem.eql(u8, recipient.topic, info.topic)) return false;
        const expires = recipient.audience.get(info.session_id) orelse return false;
        return expires > ids.nowMs(recipient.io);
    }

    const Frames = struct {
        run_topic: []const u8,
        inbox: []const u8,
        run: []const u8,
        pending: ?approvals.View = null,
    };

    fn frame(arena: Allocator, nudge: topics.Nudge) ![]const u8 {
        var builder = try topics.FrameBuilder.init(arena);
        return topics.nudgeFrame(&builder, nudge);
    }

    fn dispatch(self: *Stream, arena: Allocator) !void {
        const batch = try self.app.withLock(Drain{ .stream = self, .arena = arena }, drainLocked);
        if (batch.rows.len == 0) return;
        const frames = try arena.alloc(Frames, batch.rows.len);
        for (batch.rows, frames) |row, *prepared| {
            const view = try approvals.view(arena, row);
            const body = try std.json.Stringify.valueAlloc(arena, view, .{});
            prepared.* = .{
                .run_topic = try std.fmt.allocPrint(arena, "run:{s}", .{row.run_id}),
                .inbox = try frame(arena, .{ .approval = .{ .view_json = body } }),
                .run = try frame(arena, .{ .event = .{ .run_id = row.run_id, .kind = "approval", .ts = null } }),
                .pending = if (view.status == .pending) view else null,
            };
        }
        try self.publish(arena, batch.last, frames);
        if (self.pending) |notify| {
            for (frames) |prepared| {
                if (prepared.pending) |view| notify.send(notify.ctx, arena, view);
            }
        }
    }

    fn publish(self: *Stream, arena: Allocator, last: i64, frames: []const Frames) !void {
        const io = self.app.io;
        self.app.session_revocation.lockUncancelable(io);
        defer self.app.session_revocation.unlock(io);
        const audience = try self.app.withLock(Ack{ .arena = arena, .last = last }, acknowledgeLocked);
        if (audience.count() == 0) return;
        for (frames) |prepared| {
            _ = self.registry.publishPreparedWhere(Recipient{ .topic = "approvals", .audience = &audience, .io = io }, matches, prepared.inbox);
            _ = self.registry.publishPreparedWhere(Recipient{ .topic = prepared.run_topic, .audience = &audience, .io = io }, matches, prepared.run);
        }
    }
};

test "approval stream records committed snapshots in order and discards rollback" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var registry = topics.Registry.init(testing.allocator, testing.io);
    defer registry.deinit();
    var stream: Stream = .{ .app = &fixture.app, .registry = &registry };
    try fixture.app.withLock(&stream, Stream.installLocked);
    defer stream.stop();

    const db = fixture.db;
    const created = try approvals.create(db, testing.io, .{ .run_id = "run", .action = "{}", .l1 = "{}", .timeout_ms = 60_000 });
    try testing.expect(stream.ready.isSet());
    const now = ids.nowMs(testing.io);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const drain: Stream.Drain = .{ .stream = &stream, .arena = arena.allocator() };
    try db.begin();
    try testing.expect(try approvals.decide(db, &created.id, .deny, "user:rolled-back", now));
    try testing.expectError(error.OpenApprovalTransaction, fixture.app.withLock(drain, Stream.drainLocked));
    try db.rollback();
    try db.begin();
    try testing.expect(try approvals.decide(db, &created.id, .approve, "user:admin", now));
    try db.commit();
    try db.exec("UPDATE approvals SET status = status");

    const batch = try fixture.app.withLock(drain, Stream.drainLocked);
    try testing.expectEqual(@as(usize, 2), batch.rows.len);
    try testing.expectEqual(approvals.Status.pending, batch.rows[0].status);
    try testing.expectEqual(approvals.Status.approved, batch.rows[1].status);
    try testing.expectEqualStrings(&created.id, batch.rows[0].id);
    try testing.expectEqualStrings(&created.id, batch.rows[1].id);
    try testing.expectEqualStrings("user:admin", batch.rows[1].decided_by.?);
    _ = try fixture.app.withLock(Stream.Ack{ .arena = arena.allocator(), .last = batch.last }, Stream.acknowledgeLocked);
    try testing.expectEqual(@as(usize, 0), (try fixture.app.withLock(drain, Stream.drainLocked)).rows.len);
    try testing.expect(!stream.ready.isSet());
}

test "approval stream checks revocation after dequeue and serializes authorization through send" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var registry = topics.Registry.init(testing.allocator, testing.io);
    defer registry.deinit();
    var stream: Stream = .{ .app = &fixture.app, .registry = &registry };
    try fixture.app.withLock(&stream, Stream.installLocked);
    defer stream.stop();

    const Sink = struct {
        app: *app_mod.App,
        sent: usize = 0,

        fn frame(ctx: *anyopaque, _: []const u8) topics.SendResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.app.session_revocation.tryLock()) {
                self.app.session_revocation.unlock(self.app.io);
                return .failed;
            }
            self.sent += 1;
            return .sent;
        }

        fn close(_: *anyopaque, _: u16, _: []const u8) void {}
    };
    const now = ids.nowMs(testing.io);
    try fixture.addUser("admin", true);
    var live_sink: Sink = .{ .app = &fixture.app };
    var revoked_sink: Sink = .{ .app = &fixture.app };
    const live = try sessions.create(&fixture.app, .{ .user_id = "admin", .method = .passkey, .user_agent = null }, now);
    const revoked = try sessions.create(&fixture.app, .{ .user_id = "admin", .method = .passkey, .user_agent = null }, now);
    for ([_][]const u8{ &live.id, &revoked.id }, [_]*Sink{ &live_sink, &revoked_sink }) |sid, sink| {
        _ = try registry.add(.{
            .topic = topics.Topic.parse("approvals").?,
            .session_id = sid,
            .user_id = "admin",
            .expires_at_ms = now + 60_000,
            .now_ms = 0,
            .sink = .{ .ctx = sink, .send = Sink.frame, .close = Sink.close },
        });
    }
    _ = try approvals.create(fixture.db, testing.io, .{ .run_id = "run", .action = "{}", .l1 = "{}", .timeout_ms = 60_000 });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const batch = try fixture.app.withLock(Stream.Drain{ .stream = &stream, .arena = arena.allocator() }, Stream.drainLocked);
    try testing.expectEqual(@as(usize, 1), batch.rows.len);
    try testing.expect(try sessions.revoke(&fixture.app, "admin", &revoked.id, now));
    try stream.publish(arena.allocator(), batch.last, &.{.{ .run_topic = "run:run", .inbox = "fixture", .run = "fixture" }});
    try testing.expectEqual(@as(usize, 1), live_sink.sent);
    try testing.expectEqual(@as(usize, 0), revoked_sink.sent);
}

test "approval stream checked stop joins worker and is idempotent" {
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var registry = topics.Registry.init(testing.allocator, testing.io);
    defer registry.deinit();
    var stream: Stream = .{ .app = &fixture.app, .registry = &registry };
    try stream.start();
    try stream.stopChecked();
    try stream.stopChecked();
    try testing.expectError(error.ApprovalStreamStopped, stream.start());
    try testing.expectError(error.Prepare, fixture.db.prepare("SELECT * FROM temp." ++ queue));
    try testing.expect(c.sqlite3_update_hook(fixture.db.handle, null, null) == null);
}

test "approval stream checked stop retains real SQL teardown failure after hook detachment" {
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var registry = topics.Registry.init(testing.allocator, testing.io);
    defer registry.deinit();
    var stream: Stream = .{ .app = &fixture.app, .registry = &registry };
    try stream.start();
    try fixture.db.exec("PRAGMA query_only = ON");
    try testing.expectError(error.Exec, stream.stopChecked());
    try testing.expect(c.sqlite3_update_hook(fixture.db.handle, null, null) == null);
    try fixture.db.exec("PRAGMA query_only = OFF");
    stream.stop();
    try testing.expectError(error.Exec, stream.stopChecked());
    const retained = try fixture.db.prepare("SELECT * FROM temp." ++ queue);
    retained.finalize();
    try fixture.db.exec("DROP TRIGGER temp.harness_approval_created; DROP TRIGGER temp.harness_approval_changed; DROP TABLE temp." ++ queue);
}

test "approval stream legacy stop permits restart before checked final stop" {
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var registry = topics.Registry.init(testing.allocator, testing.io);
    defer registry.deinit();
    var stream: Stream = .{ .app = &fixture.app, .registry = &registry };
    try stream.start();
    stream.stop();
    try stream.start();
    try stream.stopChecked();
}
