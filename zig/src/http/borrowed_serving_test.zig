const std = @import("std");
const boot = @import("boot.zig");
const server = @import("server.zig");
const lock = @import("../db/lock.zig");
const Triage = @import("../router/service.zig").Service;

const StartupFailure = struct {
    service: std.atomic.Value(?*Triage) = .init(null),
    allocated: std.atomic.Value(usize) = .init(0),
    freed: std.atomic.Value(usize) = .init(0),
    triage_started: std.atomic.Value(bool) = .init(false),
    triage_freed: std.atomic.Value(bool) = .init(false),
    joined_before_free: std.atomic.Value(bool) = .init(false),
    home: *boot.Home,
    injected: bool = false,
    actual_owner: bool = false,
    listening: bool = false,

    threadlocal var active: ?*StartupFailure = null;

    fn allocator(self: *StartupFailure) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *StartupFailure = @ptrCast(@alignCast(ctx));
        const memory = std.testing.allocator.rawAlloc(len, alignment, address) orelse return null;
        _ = self.allocated.fetchAdd(len, .monotonic);
        if (len == @sizeOf(Triage) and alignment == std.mem.Alignment.of(Triage)) {
            _ = self.service.cmpxchgStrong(null, @ptrCast(@alignCast(memory)), .release, .monotonic);
        }
        return memory;
    }

    fn resized(self: *StartupFailure, old_len: usize, new_len: usize) void {
        if (new_len >= old_len) {
            _ = self.allocated.fetchAdd(new_len - old_len, .monotonic);
        } else {
            _ = self.freed.fetchAdd(old_len - new_len, .monotonic);
        }
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) bool {
        const self: *StartupFailure = @ptrCast(@alignCast(ctx));
        if (!std.testing.allocator.rawResize(memory, alignment, new_len, address)) return false;
        self.resized(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) ?[*]u8 {
        const self: *StartupFailure = @ptrCast(@alignCast(ctx));
        const moved = std.testing.allocator.rawRemap(memory, alignment, new_len, address) orelse return null;
        self.resized(memory.len, new_len);
        return moved;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *StartupFailure = @ptrCast(@alignCast(ctx));
        if (self.service.load(.acquire)) |service| {
            if (@intFromPtr(service) == @intFromPtr(memory.ptr)) {
                if (self.triage_started.load(.acquire)) {
                    self.joined_before_free.store(service.stopping and service.joined and service.worker.token.load(.acquire) == null, .release);
                    self.triage_freed.store(true, .release);
                }
                self.service.store(null, .release);
            }
        }
        _ = self.freed.fetchAdd(memory.len, .monotonic);
        std.testing.allocator.rawFree(memory, alignment, address);
    }

    fn concurrent(userdata: ?*anyopaque, group: *std.Io.Group, context: []const u8, alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) std.Io.ConcurrentError!void {
        if (active) |self| {
            if (self.triage_started.load(.acquire) and !self.injected) {
                self.injected = true;
                return error.ConcurrencyUnavailable;
            }
            if (self.service.load(.acquire)) |service| {
                if (@intFromPtr(group) == @intFromPtr(service) + @offsetOf(Triage, "worker")) {
                    try std.testing.io.vtable.groupConcurrent(userdata, group, context, alignment, start);
                    self.actual_owner = service.app == &self.home.app and service.client.gpa.ptr == @as(*anyopaque, @ptrCast(self)) and group.token.load(.acquire) != null;
                    self.triage_started.store(true, .release);
                    return;
                }
            }
        }
        return std.testing.io.vtable.groupConcurrent(userdata, group, context, alignment, start);
    }

    fn ready(ctx: *anyopaque, _: u16, _: *std.Io.Writer) !void {
        const self: *StartupFailure = @ptrCast(@alignCast(ctx));
        self.listening = true;
        server.requestStop();
    }
};

test "borrowed_startup_failure: post-triage failure joins before freeing and retains Home" {
    const testing = std.testing;
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try temporary.dir.realPath(io, &path_buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{path_buffer[0..path_len]});
    defer testing.allocator.free(path);
    var held: lock.Held = .{};
    const home = try boot.Home.open(testing.allocator, io, path, &held);
    defer home.close();
    try home.db.exec("CREATE TABLE startup_failure_marker(value INTEGER); INSERT INTO update_requests(id,repo,branch,commit_sha,status,created_by,created_at,swapping_at) VALUES('startup-failure','/fixture','main','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','swapping','fixture',1,123)");
    var failure: StartupFailure = .{ .home = home };
    try testing.expect(StartupFailure.active == null);
    StartupFailure.active = &failure;
    defer StartupFailure.active = null;
    var vtable = io.vtable.*;
    vtable.groupConcurrent = StartupFailure.concurrent;
    const startup_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try testing.expectError(error.ConcurrencyUnavailable, boot.serveActivatedHome(failure.allocator(), startup_io, path, home, .{
        .host = "127.0.0.1",
        .port = 0,
        .on_listening = .{ .ctx = &failure, .call = StartupFailure.ready },
    }, &output.writer));
    try testing.expect(failure.triage_started.load(.acquire));
    try testing.expect(failure.actual_owner);
    try testing.expect(failure.injected);
    try testing.expect(!failure.listening);
    try testing.expect(failure.triage_freed.load(.acquire));
    try testing.expect(failure.joined_before_free.load(.acquire));
    try testing.expectEqual(failure.allocated.load(.acquire), failure.freed.load(.acquire));
    try home.home_lock.assertHeld();
    try testing.expectError(error.AlreadyLocked, lock.acquire(io, home.dir, &held));
    try home.db.exec("INSERT INTO startup_failure_marker VALUES(42)");
    const marker = try home.db.prepare("SELECT value FROM startup_failure_marker");
    defer marker.finalize();
    try testing.expect(try marker.step());
    try testing.expectEqual(@as(i64, 42), marker.int(0));
    const update = try home.db.prepare("SELECT status,swapping_at FROM update_requests WHERE id='startup-failure'");
    defer update.finalize();
    try testing.expect(try update.step());
    try testing.expectEqualStrings("swapping", (try update.text(0)).?);
    try testing.expectEqual(@as(i64, 123), update.int(1));
}
