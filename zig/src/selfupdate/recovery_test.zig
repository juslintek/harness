const std = @import("std");
const app_mod = @import("../app.zig");
const sqlite = @import("../db/sqlite.zig");
const codes = @import("../auth/codes.zig");
const requests = @import("requests.zig");
const recovery = @import("recovery.zig");
const testing = std.testing;
const io = testing.io;

const Fixture = struct {
    temporary: testing.TmpDir,
    root: [:0]u8,
    app: app_mod.App,
    db: sqlite.Db,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var temporary = testing.tmpDir(.{});
        errdefer temporary.cleanup();
        try temporary.dir.createDir(io, "snapshots", .default_dir);
        const root = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
        errdefer testing.allocator.free(root);
        const path = try std.fs.path.join(testing.allocator, &.{ root, "recovery.db" });
        defer testing.allocator.free(path);
        const db = try sqlite.Db.open(testing.allocator, path);
        errdefer db.close();
        try db.exec("CREATE TABLE update_requests (id TEXT PRIMARY KEY, repo TEXT NOT NULL, branch TEXT NOT NULL, commit_sha TEXT NOT NULL, status TEXT NOT NULL, reason TEXT, flagged_paths TEXT NOT NULL DEFAULT '[]', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT NOT NULL DEFAULT '') STRICT");
        var app = app_mod.App.init(testing.allocator, io);
        app.withLock(db.handle, install);
        return .{ .temporary = temporary, .root = root, .app = app, .db = db, .arena = .init(testing.allocator) };
    }

    fn install(handle: *@import("../db/c.zig").Db, state: *app_mod.State) void {
        state.db = handle;
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.db.close();
        self.arena.deinit();
        testing.allocator.free(self.root);
        self.temporary.cleanup();
    }

    const Row = struct { id: []const u8, status: []const u8 };

    fn insert(db: sqlite.Db, row: Row) !void {
        try codes.execute(db, "INSERT INTO update_requests (id, repo, branch, commit_sha, created_by, created_at, status, reason) VALUES (?, '/repo', 'main', 'pin', 'admin', 1, ?, 'original')", &.{ .{ .text = row.id }, .{ .text = row.status } });
    }

    fn add(self: *Fixture, id: []const u8, status: []const u8) !void {
        try codes.run(&self.app, Row{ .id = id, .status = status }, insert);
    }

    const Lookup = struct { allocator: std.mem.Allocator, id: []const u8 };

    fn read(db: sqlite.Db, lookup: Lookup) !?requests.Update {
        return requests.getRequest(db, lookup.allocator, lookup.id);
    }

    fn expect(self: *Fixture, id: []const u8, status: []const u8, reason: []const u8) !void {
        const row = (try codes.run(&self.app, Lookup{ .allocator = self.arena.allocator(), .id = id }, read)).?;
        try testing.expectEqualStrings(status, row.status);
        try testing.expectEqualStrings(reason, row.reason.?);
    }

    fn marker(self: *Fixture, id: []const u8, content: []const u8) !void {
        const path = try std.fmt.allocPrint(self.arena.allocator(), "snapshots/{s}-swap.pid", .{id});
        try self.temporary.dir.writeFile(io, .{ .sub_path = path, .data = content });
    }
};

test "selfupdate recovery: interrupted pipeline and preserved approval terminal states" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const interrupted = [_][]const u8{ "queued", "checking", "building", "verifying" };
    const preserved = [_][]const u8{ "awaiting_approval", "done", "failed", "denied", "rolled_back" };
    for (interrupted) |status| try fixture.add(status, status);
    for (preserved) |status| try fixture.add(status, status);
    try recovery.recover(&fixture.app, fixture.root);
    for (interrupted) |status| try fixture.expect(status, "failed", "server stopped during the pipeline");
    for (preserved) |status| try fixture.expect(status, status, "original");
}

test "selfupdate recovery: live helper retained and reaped child or missing marker failed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.add("live", "swapping");
    try fixture.add("dead", "swapping");
    try fixture.add("missing", "swapping");
    var pid_buffer: [64]u8 = undefined;
    try fixture.marker("live", try std.fmt.bufPrint(&pid_buffer, "{d}\n", .{std.c.getpid()}));
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" } });
    defer child.kill(io);
    const dead_pid = child.id.?;
    _ = try child.wait(io);
    try fixture.marker("dead", try std.fmt.bufPrint(&pid_buffer, "{d}", .{dead_pid}));
    try recovery.recover(&fixture.app, fixture.root);
    try fixture.expect("live", "swapping", "original");
    try fixture.expect("dead", "failed", "swap_interrupted");
    try fixture.expect("missing", "failed", "swap_interrupted");
}

test "selfupdate recovery: invalid oversize and symlink markers retain swapping" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const invalid = [_][]const u8{ "", "0", "-1", "+1", "1x", " 1", "2147483648", "9999999999999999999999999999", "1\x00" };
    for (invalid, 0..) |content, index| {
        const id = try std.fmt.allocPrint(fixture.arena.allocator(), "invalid-{d}", .{index});
        try fixture.add(id, "swapping");
        try fixture.marker(id, content);
    }
    try fixture.add("oversize", "swapping");
    try fixture.marker("oversize", &@as([65]u8, @splat('1')));
    try fixture.add("symlink", "swapping");
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "outside", .data = "99999999" });
    try fixture.temporary.dir.symLink(io, "../outside", "snapshots/symlink-swap.pid", .{});
    try fixture.add("directory", "swapping");
    try fixture.temporary.dir.createDir(io, "snapshots/directory-swap.pid", .default_dir);
    try fixture.add("../escape", "swapping");
    try recovery.recover(&fixture.app, fixture.root);
    for (invalid, 0..) |_, index| {
        const id = try std.fmt.allocPrint(fixture.arena.allocator(), "invalid-{d}", .{index});
        try fixture.expect(id, "swapping", "original");
    }
    for ([_][]const u8{ "oversize", "symlink", "directory", "../escape" }) |id| try fixture.expect(id, "swapping", "original");
}

test "selfupdate recovery: unavailable home and symlink snapshot directory retain swapping" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.add("swap", "swapping");
    const missing = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.root, "missing" });
    try recovery.recover(&fixture.app, missing);
    try fixture.expect("swap", "swapping", "original");
    try fixture.temporary.dir.deleteDir(io, "snapshots");
    try fixture.temporary.dir.symLink(io, ".", "snapshots", .{ .is_directory = true });
    try recovery.recover(&fixture.app, fixture.root);
    try fixture.expect("swap", "swapping", "original");
}

test "selfupdate recovery: cancellation preserves state and lock is released" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.add("queued", "queued");
    try fixture.add("swap", "swapping");
    var canceled_vtable = io.vtable.*;
    canceled_vtable.checkCancel = struct {
        fn check(_: ?*anyopaque) std.Io.Cancelable!void {
            return error.Canceled;
        }
    }.check;
    fixture.app.io = .{ .userdata = io.userdata, .vtable = &canceled_vtable };
    try testing.expectError(error.Canceled, recovery.recover(&fixture.app, fixture.root));
    fixture.app.io = io;
    try fixture.expect("queued", "queued", "original");
    try fixture.expect("swap", "swapping", "original");
    try testing.expect(fixture.app.mutex.tryLock());
    fixture.app.mutex.unlock(io);
}

test "selfupdate recovery: status changed during marker lookup survives final CAS" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.add("swap", "swapping");
    const Context = struct {
        var active: *Fixture = undefined;
        fn open(userdata: ?*anyopaque, directory: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            active.app.io = io;
            codes.run(&active.app, {}, change) catch return error.Unexpected;
            return io.vtable.dirOpenDir(userdata, directory, path, options);
        }
        fn change(db: sqlite.Db, _: void) !void {
            try requests.setStatus(db, "swap", "done", "completed concurrently", 2);
        }
    };
    Context.active = &fixture;
    var recheck_vtable = io.vtable.*;
    recheck_vtable.dirOpenDir = Context.open;
    const recheck_io: std.Io = .{ .userdata = io.userdata, .vtable = &recheck_vtable };
    fixture.app.io = recheck_io;
    try recovery.recover(&fixture.app, fixture.root);
    fixture.app.io = io;
    try fixture.expect("swap", "done", "completed concurrently");
}

test "selfupdate recovery: canceled or unreadable lookup never proves helper dead" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.add("swap", "swapping");
    var blocked_vtable = io.vtable.*;
    blocked_vtable.dirOpenDir = struct {
        fn open(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            return error.Canceled;
        }
    }.open;
    fixture.app.io = .{ .userdata = io.userdata, .vtable = &blocked_vtable };
    try testing.expectError(error.Canceled, recovery.recover(&fixture.app, fixture.root));
    fixture.app.io = io;
    try fixture.expect("swap", "swapping", "original");
    blocked_vtable.dirOpenDir = struct {
        fn open(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            return error.AccessDenied;
        }
    }.open;
    fixture.app.io = .{ .userdata = io.userdata, .vtable = &blocked_vtable };
    try recovery.recover(&fixture.app, fixture.root);
    fixture.app.io = io;
    try fixture.expect("swap", "swapping", "original");
}
