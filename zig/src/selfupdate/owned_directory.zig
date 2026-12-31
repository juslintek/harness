const std = @import("std");
const Allocator = std.mem.Allocator;
const fs_identity = @import("../fs_identity.zig");

pub const DirectoryIdentity = fs_identity.DirectoryIdentity;

pub fn descriptorIdentity(directory: std.Io.Dir) !DirectoryIdentity {
    return fs_identity.descriptorIdentity(directory) catch return error.WorktreeIdentityUnknown;
}

pub fn directoryIdentity(io: std.Io, path: []const u8) !DirectoryIdentity {
    const directory = try std.Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false });
    defer directory.close(io);
    return descriptorIdentity(directory);
}

pub fn sameIdentity(first: DirectoryIdentity, second: DirectoryIdentity) bool {
    return first.device == second.device and first.inode == second.inode;
}

pub const CleanupStage = struct {
    name: []const u8,
    directory: ?std.Io.Dir = null,
    moved: bool = false,
    verified: bool = false,
};

pub const OwnedDirectory = struct {
    parent: std.Io.Dir,
    directory: std.Io.Dir,
    name: []const u8,
    identity: DirectoryIdentity,
    stage: ?CleanupStage = null,
    removed: bool = false,

    pub fn deinit(owned: OwnedDirectory, allocator: Allocator, io: std.Io) void {
        if (owned.stage) |stage| {
            if (stage.directory) |directory| directory.close(io);
            allocator.free(stage.name);
        }
        owned.directory.close(io);
        owned.parent.close(io);
        allocator.free(owned.name);
    }
};

pub fn openOwned(allocator: Allocator, io: std.Io, path: []const u8) !OwnedDirectory {
    const parent_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const parent = try std.Io.Dir.openDirAbsolute(io, parent_path, .{ .follow_symlinks = false });
    errdefer parent.close(io);
    const name = try allocator.dupe(u8, std.fs.path.basename(path));
    errdefer allocator.free(name);
    const directory = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    errdefer directory.close(io);
    return .{ .parent = parent, .directory = directory, .name = name, .identity = try descriptorIdentity(directory) };
}

fn clearDirectory(io: std.Io, directory: std.Io.Dir, depth: usize) anyerror!void {
    if (depth > 256) return error.WorktreeCleanupDepth;
    var entries = directory.iterate();
    while (try entries.next(io)) |entry| {
        const child = directory.openDir(io, entry.name, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
            error.NotDir, error.SymLinkLoop => {
                try directory.deleteFile(io, entry.name);
                continue;
            },
            error.FileNotFound => continue,
            else => return err,
        };
        defer child.close(io);
        try clearDirectory(io, child, depth + 1);
        try directory.deleteDir(io, entry.name);
    }
}

pub fn stageOwned(allocator: Allocator, io: std.Io, owned: *OwnedDirectory) !void {
    if (owned.removed) return;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    if (owned.stage == null) {
        var random: [16]u8 = undefined;
        io.random(&random);
        const stage_name = try std.fmt.allocPrint(allocator, ".harness-cleanup-{x}", .{random});
        errdefer allocator.free(stage_name);
        try owned.parent.createDir(io, stage_name, .fromMode(0o700));
        owned.stage = .{ .name = stage_name };
    }
    const stage = &owned.stage.?;
    if (stage.directory == null) stage.directory = try owned.parent.openDir(io, stage.name, .{ .follow_symlinks = false });
    const holder = stage.directory.?;
    if (!stage.moved) {
        owned.parent.renamePreserve(owned.name, holder, "tree", io) catch |err| {
            if (err == error.FileNotFound) {
                const stat = owned.directory.stat(io) catch return err;
                if (stat.nlink == 0) {
                    owned.removed = true;
                    try finishStage(allocator, io, owned);
                    return;
                }
            }
            return err;
        };
        stage.moved = true;
    }
    const staged = holder.openDir(io, "tree", .{ .follow_symlinks = false }) catch |err| {
        try restoreStage(allocator, io, owned);
        return switch (err) {
            error.NotDir, error.SymLinkLoop => error.WorktreeIdentityChanged,
            else => err,
        };
    };
    defer staged.close(io);
    if (!sameIdentity(try descriptorIdentity(staged), owned.identity)) {
        try restoreStage(allocator, io, owned);
        return error.WorktreeIdentityChanged;
    }
    stage.verified = true;
}

fn restoreStage(allocator: Allocator, io: std.Io, owned: *OwnedDirectory) !void {
    const stage = &owned.stage.?;
    stage.directory.?.renamePreserve("tree", owned.parent, owned.name, io) catch return error.WorktreeCleanupConflict;
    stage.moved = false;
    try finishStage(allocator, io, owned);
}

fn finishStage(allocator: Allocator, io: std.Io, owned: *OwnedDirectory) !void {
    const stage = owned.stage orelse return;
    const holder = stage.directory orelse return error.WorktreeCleanupConflict;
    const linked = try owned.parent.openDir(io, stage.name, .{ .follow_symlinks = false });
    defer linked.close(io);
    if (!sameIdentity(try descriptorIdentity(linked), try descriptorIdentity(holder))) return error.WorktreeCleanupConflict;
    try owned.parent.deleteDir(io, stage.name);
    holder.close(io);
    allocator.free(stage.name);
    owned.stage = null;
}

pub fn removeOwned(allocator: Allocator, io: std.Io, owned: *OwnedDirectory) !void {
    if (owned.removed) {
        try finishStage(allocator, io, owned);
        return;
    }
    try stageOwned(allocator, io, owned);
    if (owned.removed) return;
    const stage = &owned.stage.?;
    if (!stage.verified) return error.WorktreeCleanupConflict;
    try clearDirectory(io, owned.directory, 0);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const linked = try stage.directory.?.openDir(io, "tree", .{ .follow_symlinks = false });
    defer linked.close(io);
    if (!sameIdentity(try descriptorIdentity(linked), owned.identity)) return error.WorktreeCleanupConflict;
    try stage.directory.?.deleteDir(io, "tree");
    owned.removed = true;
    try finishStage(allocator, io, owned);
}

test "owned directory: missing path only completes cleanup for an unlinked descriptor" {
    const testing = std.testing;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDir(io, "owned", .default_dir);
    const path = try home.dir.realPathFileAlloc(io, "owned", testing.allocator);
    defer testing.allocator.free(path);
    var owned = try openOwned(testing.allocator, io, path);
    defer owned.deinit(testing.allocator, io);
    try home.dir.deleteDir(io, "owned");
    if ((try owned.directory.stat(io)).nlink == 0) {
        try removeOwned(testing.allocator, io, &owned);
        try testing.expect(owned.removed);
        try testing.expect(owned.stage == null);
    } else {
        try testing.expectError(error.FileNotFound, removeOwned(testing.allocator, io, &owned));
        try testing.expect(!owned.removed);
        try testing.expect(owned.stage != null);
    }
}

test "owned directory: replacement is restored and never cleared during quarantine" {
    const testing = std.testing;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    try home.dir.createDir(io, "owned", .default_dir);
    const path = try home.dir.realPathFileAlloc(io, "owned", testing.allocator);
    defer testing.allocator.free(path);
    var owned = try openOwned(testing.allocator, io, path);
    defer owned.deinit(testing.allocator, io);
    try home.dir.rename("owned", home.dir, "relocated", io);
    try home.dir.createDir(io, "owned", .default_dir);
    try home.dir.writeFile(io, .{ .sub_path = "owned/foreign", .data = "preserve" });
    try testing.expectError(error.WorktreeIdentityChanged, removeOwned(testing.allocator, io, &owned));
    try testing.expect(!owned.removed);
    try testing.expect(owned.stage == null);
    var bytes: [8]u8 = undefined;
    const foreign = try home.dir.openFile(io, "owned/foreign", .{});
    defer foreign.close(io);
    const length = try foreign.readPositionalAll(io, &bytes, 0);
    try testing.expectEqualStrings("preserve", bytes[0..length]);
    try home.dir.deleteTree(io, "owned");
    try home.dir.rename("relocated", home.dir, "owned", io);
    try removeOwned(testing.allocator, io, &owned);
    try testing.expect(owned.removed);
}
