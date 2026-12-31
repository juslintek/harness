const std = @import("std");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const process = @import("../runtimes/process.zig");
const requests = @import("requests.zig");

const marker_limit = 64;

fn interrupted(db: sqlite.Db, allocator: std.mem.Allocator) ![]const []const u8 {
    try requests.failInterrupted(db);
    return requests.swappingIds(db, allocator);
}

fn failSwap(db: sqlite.Db, id: []const u8) !void {
    try requests.failSwap(db, id);
}

fn validateId(id: []const u8) !void {
    if (id.len == 0 or id.len > 200) return error.InvalidUpdateId;
    for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidUpdateId;
}

fn helperRunning(io: std.Io, home_path: []const u8, id: []const u8) !bool {
    try validateId(id);
    const home = try std.Io.Dir.cwd().openDir(io, home_path, .{ .follow_symlinks = false });
    defer home.close(io);
    const snapshots = home.openDir(io, "snapshots", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer snapshots.close(io);
    var name_buffer: [210]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}-swap.pid", .{id});
    const before = snapshots.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (before.kind != .file or before.size > marker_limit) return error.InvalidSwapMarker;
    try io.checkCancel();
    const descriptor = try std.posix.openat(snapshots.handle, name, .{
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0);
    const file: std.Io.File = .{ .handle = descriptor, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.size > marker_limit or before.inode != opened.inode) return error.InvalidSwapMarker;
    var buffer: [marker_limit + 1]u8 = undefined;
    const count = try file.readPositionalAll(io, &buffer, 0);
    if (count > marker_limit or count != opened.size) return error.InvalidSwapMarker;
    const after = try file.stat(io);
    const named = try snapshots.statFile(io, name, .{ .follow_symlinks = false });
    if (after.size != opened.size or !std.meta.eql(after.mtime, opened.mtime) or
        named.kind != .file or named.inode != opened.inode) return error.InvalidSwapMarker;
    const digits = std.mem.trimEnd(u8, buffer[0..count], " \t\r\n\x0b\x0c");
    if (digits.len == 0) return error.InvalidSwapPid;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidSwapPid;
    const pid = std.fmt.parseInt(std.c.pid_t, digits, 10) catch return error.InvalidSwapPid;
    if (pid <= 0) return error.InvalidSwapPid;
    if (process.pidExists(pid)) return true;
    std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return error.SwapHelperLivenessUnknown,
    };
    return true;
}

pub fn recover(app: *App, home: []const u8) !void {
    try app.io.checkCancel();
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const swapping = try codes.run(app, arena.allocator(), interrupted);
    for (swapping) |id| {
        try app.io.checkCancel();
        const running = helperRunning(app.io, home, id) catch |err| {
            if (err == error.Canceled) return err;
            std.log.warn("selfupdate recovery retained swapping request {s}: {t}", .{ id, err });
            continue;
        };
        if (!running) try codes.run(app, id, failSwap);
    }
}
