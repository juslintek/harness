const std = @import("std");
const builtin = @import("builtin");
const vault = @import("vault.zig");

const Io = std.Io;

pub const Destination = enum { absent, file, unsafe };

const Parent = struct {
    dir: Io.Dir,
    leaf: []const u8,
};

pub fn syncDirectory(io: Io, dir: Io.Dir) !void {
    const file: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

fn openChild(io: Io, dir: Io.Dir, name: []const u8, create: bool, root: bool) !Io.Dir {
    if (create) dir.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const child = dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => return error.UnsafePath,
        else => return err,
    };
    errdefer child.close(io);
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var ownership: linux.Statx = undefined;
        const status = linux.statx(child.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &ownership);
        if (linux.errno(status) != .SUCCESS or !ownership.mask.UID or ownership.uid != std.c.geteuid()) return error.UnsafePath;
    } else if (comptime builtin.os.tag.isDarwin()) {
        var ownership: std.c.Stat = undefined;
        if (std.c.fstat(child.handle, &ownership) != 0 or ownership.uid != std.c.geteuid()) return error.UnsafePath;
    }
    const mode = (try child.stat(io)).permissions.toMode();
    if (root and mode & 0o777 != 0o700) {
        if (!create) return error.UnsafePath;
        try child.setFilePermissions(io, ".", .fromMode(0o700), .{});
        if ((try child.stat(io)).permissions.toMode() & 0o777 != 0o700) return error.UnsafePath;
        try syncDirectory(io, child);
    } else if (mode & 0o022 != 0) return error.UnsafePath;
    if (create) try syncDirectory(io, dir);
    return child;
}

pub fn openParent(io: Io, trusted_home: Io.Dir, disk: []const u8, create: bool) !Parent {
    if (vault.locate(disk) == null) return error.InvalidNotePath;
    var dir = try trusted_home.openDir(io, ".", .{ .iterate = true });
    errdefer dir.close(io);
    var name: []const u8 = "memory";
    var root = true;
    var parts = std.mem.splitScalar(u8, disk, '/');
    while (parts.next()) |part| {
        const child = try openChild(io, dir, name, create, root);
        root = false;
        dir.close(io);
        dir = child;
        name = part;
    }
    return .{ .dir = dir, .leaf = name };
}

fn probeLeaf(io: Io, parent: Parent) !Destination {
    const stat = parent.dir.statFile(io, parent.leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return err,
    };
    return if (stat.kind == .file) .file else .unsafe;
}

pub fn probe(io: Io, trusted_home: Io.Dir, disk: []const u8) !Destination {
    const parent = openParent(io, trusted_home, disk, false) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        error.UnsafePath => return .unsafe,
        else => return err,
    };
    defer parent.dir.close(io);
    return probeLeaf(io, parent);
}

const temp_prefix = ".note-";
const temp_suffix = ".tmp";
pub const StagedId = [32]u8;
const temp_name_len = temp_prefix.len + @sizeOf(StagedId) + temp_suffix.len;

pub fn newStagedId(io: Io) !StagedId {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    return std.fmt.bytesToHex(random, .lower);
}

fn tempName(staged_id: StagedId) ![temp_name_len]u8 {
    for (staged_id) |ch| {
        if (!std.ascii.isDigit(ch) and (ch < 'a' or ch > 'f')) return error.InvalidStagedId;
    }
    return temp_prefix.* ++ staged_id ++ temp_suffix.*;
}

pub const RecoveryState = enum { absent, matches, conflict };

fn inspect(io: Io, arena: std.mem.Allocator, dir: Io.Dir, name: []const u8, size: usize, hash: []const u8) !RecoveryState {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return err,
    };
    if (stat.kind != .file or stat.size != size) return .conflict;
    const file = vault.openNote(io, dir, name) orelse return .conflict;
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.inode != stat.inode or opened.size != size) return .conflict;

    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const limit: Io.Limit = .limited(std.math.add(usize, size, 1) catch return .conflict);
    const data = reader.interface.allocRemaining(arena, limit) catch |err| switch (err) {
        error.StreamTooLong => return .conflict,
        else => return err,
    };
    defer arena.free(data);
    return if (data.len == size and vault.matchesHash(data, hash)) .matches else .conflict;
}

pub fn inspectPublished(io: Io, arena: std.mem.Allocator, trusted_home: Io.Dir, disk: []const u8, size: usize, hash: []const u8) !RecoveryState {
    const parent = openParent(io, trusted_home, disk, false) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        error.UnsafePath => return .conflict,
        else => return err,
    };
    defer parent.dir.close(io);
    const state = try inspect(io, arena, parent.dir, parent.leaf, size, hash);
    if (state == .matches) try syncDirectory(io, parent.dir);
    return state;
}

pub fn discardStaged(io: Io, arena: std.mem.Allocator, trusted_home: Io.Dir, disk: []const u8, staged_id: StagedId, size: usize, hash: []const u8) !bool {
    const temp = try tempName(staged_id);
    const parent = openParent(io, trusted_home, disk, false) catch |err| switch (err) {
        error.FileNotFound => return true,
        error.UnsafePath => return false,
        else => return err,
    };
    defer parent.dir.close(io);
    switch (try inspect(io, arena, parent.dir, &temp, size, hash)) {
        .absent => return true,
        .conflict => return false,
        .matches => {},
    }
    try parent.dir.deleteFile(io, &temp);
    try syncDirectory(io, parent.dir);
    return true;
}

pub const Staged = struct {
    dir: Io.Dir,
    file: Io.File,
    temp: [temp_name_len]u8,
    leaf: [200]u8,
    leaf_len: usize,
    published: bool = false,

    fn ownsTemp(self: *const Staged, io: Io) !bool {
        const path_stat = self.dir.statFile(io, &self.temp, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        const own_stat = try self.file.stat(io);
        return path_stat.kind == .file and path_stat.inode == own_stat.inode;
    }

    pub fn publishName(self: *Staged, io: Io) !void {
        if (self.published) return;
        if (!try self.ownsTemp(io)) return error.StagingFileChanged;
        try self.dir.renamePreserve(&self.temp, self.dir, self.leaf[0..self.leaf_len], io);
        self.published = true;
    }

    pub fn syncPublication(self: *const Staged, io: Io) !void {
        std.debug.assert(self.published);
        syncDirectory(io, self.dir) catch return error.PostPublicationSyncFailure;
    }

    fn publish(self: *Staged, io: Io) !void {
        try self.publishName(io);
        try self.syncPublication(io);
    }

    pub fn deinit(self: *Staged, io: Io) !void {
        defer self.dir.close(io);
        defer self.file.close(io);
        if (!self.published and try self.ownsTemp(io)) {
            try self.dir.deleteFile(io, &self.temp);
            try syncDirectory(io, self.dir);
        }
    }
};

fn stage(io: Io, trusted_home: Io.Dir, disk: []const u8, bytes: []const u8) !Staged {
    return stageFor(io, trusted_home, disk, bytes, try newStagedId(io));
}

pub fn stageFor(io: Io, trusted_home: Io.Dir, disk: []const u8, bytes: []const u8, staged_id: StagedId) !Staged {
    const temp = try tempName(staged_id);
    const parent = try openParent(io, trusted_home, disk, true);
    var keep_dir = false;
    defer if (!keep_dir) parent.dir.close(io);
    switch (try probeLeaf(io, parent)) {
        .absent => {},
        .file => return error.PathAlreadyExists,
        .unsafe => return error.UnsafePath,
    }
    const file = try parent.dir.createFile(io, &temp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    keep_dir = true;
    var staged: Staged = .{
        .dir = parent.dir,
        .file = file,
        .temp = temp,
        .leaf = undefined,
        .leaf_len = parent.leaf.len,
    };
    @memcpy(staged.leaf[0..parent.leaf.len], parent.leaf);
    errdefer staged.deinit(io) catch {};
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    try syncDirectory(io, parent.dir);
    return staged;
}

const testing = std.testing;

test "vault create stages private bytes without exposing the destination" {
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const disk = "orgs/Example/projects/Project/notes/new.md";
    try testing.expectEqual(Destination.absent, try probe(io, fixture.dir, disk));
    try testing.expectError(error.InvalidNotePath, probe(io, fixture.dir, "global/../outside.md"));
    {
        var pending = try stage(io, fixture.dir, disk, "first");
        defer pending.deinit(io) catch unreachable;
        try testing.expectEqual(Destination.absent, try probe(io, fixture.dir, disk));
        const stat = try pending.file.stat(io);
        try testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o077);
    }
    const dir = try fixture.dir.openDir(io, "memory/orgs/Example/projects/Project/notes", .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    try testing.expectEqual(null, try iter.next(io));
    var pending = try stage(io, fixture.dir, disk, "published");
    defer pending.deinit(io) catch unreachable;
    try pending.publish(io);
    try testing.expectEqual(Destination.file, try probe(io, fixture.dir, disk));
    const contents = try dir.readFileAlloc(io, "new.md", testing.allocator, .limited(100));
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("published", contents);
    try testing.expectError(error.PathAlreadyExists, stage(io, fixture.dir, disk, "replacement"));
}

test "vault create rejects linked parents and occupied leaves without outside writes" {
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const dir = fixture.dir;
    try dir.createDirPath(io, "outside/global");
    try dir.writeFile(io, .{ .sub_path = "outside/canary.md", .data = "outside" });
    try dir.symLink(io, "outside", "memory", .{ .is_directory = true });
    try testing.expectEqual(Destination.unsafe, try probe(io, dir, "global/escaped.md"));
    try testing.expectError(error.UnsafePath, stage(io, dir, "global/escaped.md", "escape"));
    try dir.deleteFile(io, "memory");
    try dir.createDirPath(io, "memory/global");
    try dir.symLink(io, "../../outside", "memory/global/linked", .{ .is_directory = true });
    try dir.symLink(io, "../../outside/canary.md", "memory/global/file.md", .{});
    try dir.symLink(io, "../../outside/missing.md", "memory/global/dangling.md", .{});
    try dir.createDirPath(io, "memory/global/occupied.md");
    for ([_][]const u8{ "global/linked/escaped.md", "global/file.md", "global/dangling.md", "global/occupied.md" }) |disk| {
        try testing.expectEqual(Destination.unsafe, try probe(io, dir, disk));
        try testing.expectError(error.UnsafePath, stage(io, dir, disk, "escape"));
    }
    try testing.expectError(error.FileNotFound, dir.access(io, "outside/global/escaped.md", .{}));
    try testing.expectError(error.FileNotFound, dir.access(io, "outside/escaped.md", .{}));
    try testing.expectError(error.FileNotFound, dir.access(io, "outside/missing.md", .{}));
    const contents = try dir.readFileAlloc(io, "outside/canary.md", testing.allocator, .limited(100));
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("outside", contents);
}

test "vault create rejects a writable vault parent" {
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const disk = "global/new.md";
    try fixture.dir.createDirPath(io, "memory/global");
    try fixture.dir.setFilePermissions(io, "memory/global", .fromMode(0o770), .{});
    try testing.expectEqual(Destination.unsafe, try probe(io, fixture.dir, disk));
    try testing.expectError(error.UnsafePath, stage(io, fixture.dir, disk, "private"));
    try testing.expectError(error.FileNotFound, fixture.dir.access(io, "memory/" ++ disk, .{}));
}

const PublishAttempt = struct {
    pending: *Staged,
    failure: ?anyerror = null,

    fn run(self: *PublishAttempt) void {
        self.pending.publish(testing.io) catch |err| {
            self.failure = err;
        };
    }
};

test "vault create allows only one concurrent publication" {
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const disk = "global/race.md";
    {
        var first = try stage(io, fixture.dir, disk, "first");
        defer first.deinit(io) catch unreachable;
        var second = try stage(io, fixture.dir, disk, "second");
        defer second.deinit(io) catch unreachable;
        var first_attempt: PublishAttempt = .{ .pending = &first };
        var second_attempt: PublishAttempt = .{ .pending = &second };
        const thread = try std.Thread.spawn(.{}, PublishAttempt.run, .{&first_attempt});
        second_attempt.run();
        thread.join();
        const first_won = first_attempt.failure == null;
        try testing.expectEqual(@as(?anyerror, if (first_won) error.PathAlreadyExists else null), second_attempt.failure);
        if (!first_won) try testing.expectEqual(@as(?anyerror, error.PathAlreadyExists), first_attempt.failure);
        const contents = try fixture.dir.readFileAlloc(io, "memory/" ++ disk, testing.allocator, .limited(100));
        defer testing.allocator.free(contents);
        try testing.expectEqualStrings(if (first_won) "first" else "second", contents);
    }
    const dir = try fixture.dir.openDir(io, "memory/global", .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    try testing.expectEqualStrings("race.md", (try iter.next(io)).?.name);
    try testing.expectEqual(null, try iter.next(io));
}

test "vault create preserves a replaced temporary path and a late symlink" {
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const disk = "global/late.md";
    {
        var pending = try stage(io, fixture.dir, disk, "first");
        defer pending.deinit(io) catch unreachable;
        try pending.dir.symLink(io, "missing.md", "late.md", .{});
        try testing.expectError(error.PathAlreadyExists, pending.publish(io));
    }
    try testing.expectEqual(Destination.unsafe, try probe(io, fixture.dir, disk));
    const next = "global/next.md";
    const parent = try fixture.dir.openDir(io, "memory/global", .{});
    defer parent.close(io);
    var temp: [temp_name_len]u8 = undefined;
    {
        var pending = try stage(io, fixture.dir, next, "first");
        defer pending.deinit(io) catch unreachable;
        temp = pending.temp;
        try parent.deleteFile(io, &temp);
        try parent.writeFile(io, .{ .sub_path = &temp, .data = "someone else's file" });
        try testing.expectError(error.StagingFileChanged, pending.publish(io));
    }
    try testing.expectEqual(Destination.absent, try probe(io, fixture.dir, next));
    const contents = try parent.readFileAlloc(io, &temp, testing.allocator, .limited(100));
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("someone else's file", contents);
}

test "vault create recovery clears verified staging and preserves changed bytes" {
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const disk = "global/recovery.md";
    const value = "content after redaction";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const staged_id = try newStagedId(io);
    var staged = try stageFor(io, fixture.dir, disk, value, staged_id);
    defer staged.deinit(io) catch unreachable;
    try testing.expectEqual(RecoveryState.absent, try inspectPublished(io, testing.allocator, fixture.dir, disk, value.len, &hash));
    const wrong_hash: [64]u8 = @splat('0');
    try testing.expect(!try discardStaged(io, testing.allocator, fixture.dir, disk, staged_id, value.len, &wrong_hash));
    try testing.expect(try staged.ownsTemp(io));
    try testing.expect(try discardStaged(io, testing.allocator, fixture.dir, disk, staged_id, value.len, &hash));
    try testing.expect(!try staged.ownsTemp(io));

    var next = try stageFor(io, fixture.dir, disk, value, staged_id);
    defer next.deinit(io) catch unreachable;
    try next.publish(io);
    try testing.expectEqual(RecoveryState.matches, try inspectPublished(io, testing.allocator, fixture.dir, disk, value.len, &hash));
    try testing.expectEqual(RecoveryState.conflict, try inspectPublished(io, testing.allocator, fixture.dir, disk, value.len, &wrong_hash));
}
