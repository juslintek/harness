const std = @import("std");
const builtin = @import("builtin");

pub const DirectoryIdentity = struct {
    device: u64,
    inode: u64,
};

pub fn descriptorIdentity(directory: std.Io.Dir) !DirectoryIdentity {
    return fromDescriptor(directory.handle);
}

pub fn fileIdentity(file: std.Io.File) !DirectoryIdentity {
    return fromDescriptor(file.handle);
}

fn fromDescriptor(handle: std.Io.File.Handle) !DirectoryIdentity {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &stat)) != .SUCCESS or !stat.mask.INO)
            return error.DirectoryIdentityUnknown;
        return .{ .device = (@as(u64, stat.dev_major) << 32) | stat.dev_minor, .inode = stat.ino };
    }
    var stat: std.c.Stat = undefined;
    if (std.c.fstat(handle, &stat) != 0) return error.DirectoryIdentityUnknown;
    return .{ .device = @as(@Int(.unsigned, @bitSizeOf(std.c.dev_t)), @bitCast(stat.dev)), .inode = stat.ino };
}

test "descriptor identity: duplicate and renamed handles retain identity while replacement differs" {
    const testing = std.testing;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDir(io, "owned", .default_dir);
    const owned = try home.dir.openDir(io, "owned", .{});
    defer owned.close(io);
    const original = try descriptorIdentity(owned);
    const duplicate = try owned.openDir(io, ".", .{});
    defer duplicate.close(io);
    try testing.expectEqual(original, try descriptorIdentity(duplicate));
    try home.dir.rename("owned", home.dir, "relocated", io);
    const relocated = try home.dir.openDir(io, "relocated", .{});
    defer relocated.close(io);
    try testing.expectEqual(original, try descriptorIdentity(relocated));
    try home.dir.createDir(io, "owned", .default_dir);
    const replacement = try home.dir.openDir(io, "owned", .{});
    defer replacement.close(io);
    const foreign = try descriptorIdentity(replacement);
    try testing.expect(original.device != foreign.device or original.inode != foreign.inode);
    try testing.expectEqual(original, try descriptorIdentity(owned));
}

test "file identity: retained descriptor survives unlink and refuses a replacement or invalid handle" {
    const testing = std.testing;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    const retained = try home.dir.createFile(io, "snapshot", .{ .read = true });
    defer retained.close(io);
    const original = try fileIdentity(retained);
    const duplicate = try home.dir.openFile(io, "snapshot", .{});
    defer duplicate.close(io);
    try testing.expectEqual(original, try fileIdentity(duplicate));
    try home.dir.rename("snapshot", home.dir, "retired", io);
    const replacement = try home.dir.createFile(io, "snapshot", .{ .read = true });
    defer replacement.close(io);
    const foreign = try fileIdentity(replacement);
    try testing.expect(original.device != foreign.device or original.inode != foreign.inode);
    try home.dir.deleteFile(io, "retired");
    try testing.expectEqual(original, try fileIdentity(retained));
    try testing.expectEqual(original, try fileIdentity(duplicate));
    var invalid = retained;
    invalid.handle = -1;
    try testing.expectError(error.DirectoryIdentityUnknown, fileIdentity(invalid));
}
