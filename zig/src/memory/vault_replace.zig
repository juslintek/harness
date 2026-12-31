const std = @import("std");
const builtin = @import("builtin");
const vault = @import("vault.zig");
const vault_write = @import("vault_write.zig");

const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const supported = builtin.os.tag == .linux or builtin.os.tag.isDarwin();

pub const StagedId = vault_write.StagedId;
pub const newStagedId = vault_write.newStagedId;

pub const Version = struct {
    size: u64,
    hash: [Sha256.digest_length * 2]u8,

    pub fn fromBytes(bytes: []const u8) Version {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &digest, .{});
        return .{ .size = bytes.len, .hash = std.fmt.bytesToHex(digest, .lower) };
    }

    fn eql(a: Version, b: Version) bool {
        return a.size == b.size and std.mem.eql(u8, &a.hash, &b.hash);
    }
};

pub const State = enum { unstaged, staged, published, conflict };
pub const RemovalState = enum { unpublished, removed, conflict };

const prefix = ".note-replace-";
const suffix = ".tmp";
const StagedName = [prefix.len + @sizeOf(StagedId) + suffix.len:0]u8;

pub fn siblingName(id: StagedId) !StagedName {
    for (id) |ch| {
        if (!std.ascii.isDigit(ch) and (ch < 'a' or ch > 'f')) return error.InvalidStagedId;
    }
    return prefix.* ++ id ++ suffix.*;
}

const Snapshot = struct {
    file: Io.File,
    stat: Io.File.Stat,
    version: Version,

    fn stillNamed(self: Snapshot, io: Io, dir: Io.Dir, name: []const u8) !bool {
        const current = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return sameRevision(self.stat, current);
    }
};

fn sameRevision(a: Io.File.Stat, b: Io.File.Stat) bool {
    return b.kind == .file and b.nlink == 1 and a.inode == b.inode and a.size == b.size and
        a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
}

fn readSnapshot(io: Io, dir: Io.Dir, name: []const u8, maximum_size: u64) !?Snapshot {
    const named = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (named.kind != .file or named.nlink != 1 or named.size > maximum_size) return error.ReplacementConflict;
    const file = vault.openNoteChecked(io, dir, name) catch |err| switch (err) {
        error.FileNotFound, error.UnsafePath, error.SymLinkLoop, error.NotDir, error.IsDir, error.FileTooBig => return error.ReplacementConflict,
        error.NoDevice, error.AccessDenied, error.PermissionDenied => {
            const current = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |stat_err| switch (stat_err) {
                error.FileNotFound => return error.ReplacementConflict,
                else => return stat_err,
            };
            if (!sameRevision(named, current)) return error.ReplacementConflict;
            return err;
        },
        else => return err,
    };
    errdefer file.close(io);
    const opened = file.stat(io) catch |err| switch (err) {
        error.Streaming => return error.ReplacementConflict,
        else => return err,
    };
    if (!sameRevision(named, opened)) return error.ReplacementConflict;

    var hasher = Sha256.init(.{});
    var buffer: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (offset < named.size) {
        const chunk = buffer[0..@min(buffer.len, named.size - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len) return error.ReplacementConflict;
        hasher.update(chunk);
        offset += chunk.len;
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const snapshot: Snapshot = .{
        .file = file,
        .stat = named,
        .version = .{ .size = offset, .hash = std.fmt.bytesToHex(digest, .lower) },
    };
    if (!sameRevision(named, try file.stat(io)) or !try snapshot.stillNamed(io, dir, name)) {
        return error.ReplacementConflict;
    }
    return snapshot;
}

fn parentStillReachable(io: Io, home: Io.Dir, disk: []const u8, opened: Io.Dir) !bool {
    const current = vault_write.openParent(io, home, disk, false) catch |err| switch (err) {
        error.FileNotFound, error.UnsafePath => return false,
        else => return err,
    };
    defer current.dir.close(io);
    return (try opened.stat(io)).inode == (try current.dir.stat(io)).inode;
}

pub fn stageFor(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, before: Version, bytes: []const u8) !void {
    if (!supported) return error.AtomicExchangeUnavailable;
    const after = Version.fromBytes(bytes);
    if (before.eql(after)) return error.UnchangedVersion;
    const temp = try siblingName(id);
    const parent = try vault_write.openParent(io, home, disk, false);
    defer parent.dir.close(io);
    const original = try readSnapshot(io, parent.dir, parent.leaf, before.size) orelse return error.ReplacementConflict;
    defer original.file.close(io);
    if (!before.eql(original.version)) return error.ReplacementConflict;

    const work: [prefix.len + @sizeOf(StagedId) + ".part".len:0]u8 = prefix.* ++ id ++ ".part".*;
    const pending = try parent.dir.createFile(io, &work, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer pending.close(io);
    const staged_inode = (try pending.stat(io)).inode;
    errdefer {
        if (parent.dir.statFile(io, &work, .{ .follow_symlinks = false })) |stat| {
            if (stat.inode == staged_inode) parent.dir.deleteFile(io, &work) catch {};
        } else |_| {}
    }
    try pending.writeStreamingAll(io, bytes);
    try pending.sync(io);
    const named = try parent.dir.statFile(io, &work, .{ .follow_symlinks = false });
    if (named.kind != .file or named.nlink != 1 or named.inode != staged_inode) return error.ReplacementConflict;
    try rename(parent.dir, &work, &temp, false);
    try vault_write.syncDirectory(io, parent.dir);
    const staged = try readSnapshot(io, parent.dir, &temp, after.size) orelse return error.ReplacementConflict;
    defer staged.file.close(io);
    if (staged.stat.inode != staged_inode or !after.eql(staged.version) or
        !try original.stillNamed(io, parent.dir, parent.leaf) or !try parentStillReachable(io, home, disk, parent.dir))
    {
        return error.ReplacementConflict;
    }
}

pub fn inspect(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, before: Version, after: Version) !State {
    if (!supported) return error.AtomicExchangeUnavailable;
    if (before.eql(after)) return error.UnchangedVersion;
    const temp = try siblingName(id);
    const parent = vault_write.openParent(io, home, disk, false) catch |err| switch (err) {
        error.FileNotFound, error.UnsafePath => return .conflict,
        else => return err,
    };
    defer parent.dir.close(io);
    const state = inspectPair(io, parent.dir, parent.leaf, &temp, before, after) catch |err| switch (err) {
        error.ReplacementConflict => return .conflict,
        else => return err,
    };
    return if (state != .conflict and try parentStillReachable(io, home, disk, parent.dir)) state else .conflict;
}

pub fn discardSibling(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, version: Version) !void {
    const temp = try siblingName(id);
    const parent = try vault_write.openParent(io, home, disk, false);
    defer parent.dir.close(io);
    if (try readSnapshot(io, parent.dir, &temp, version.size)) |sibling| {
        defer sibling.file.close(io);
        if (!version.eql(sibling.version) or !try parentStillReachable(io, home, disk, parent.dir) or
            !try sibling.stillNamed(io, parent.dir, &temp)) return error.ReplacementConflict;
        try parent.dir.deleteFile(io, &temp);
    }
    try vault_write.syncDirectory(io, parent.dir);
}

pub fn currentVersion(io: Io, home: Io.Dir, disk: []const u8, maximum_size: u64) !?Version {
    const parent = vault_write.openParent(io, home, disk, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.UnsafePath, error.InvalidNotePath => return error.ReplacementConflict,
        else => return err,
    };
    defer parent.dir.close(io);
    const current = try readSnapshot(io, parent.dir, parent.leaf, maximum_size) orelse {
        if (!try parentStillReachable(io, home, disk, parent.dir) or !try nameAbsent(io, parent.dir, parent.leaf))
            return error.ReplacementConflict;
        return null;
    };
    defer current.file.close(io);
    if (!try parentStillReachable(io, home, disk, parent.dir) or !try current.stillNamed(io, parent.dir, parent.leaf))
        return error.ReplacementConflict;
    return current.version;
}

pub fn checkCurrent(io: Io, home: Io.Dir, disk: []const u8, version: Version) !void {
    const parent = try vault_write.openParent(io, home, disk, false);
    defer parent.dir.close(io);
    const current = try readSnapshot(io, parent.dir, parent.leaf, version.size) orelse return error.ReplacementConflict;
    defer current.file.close(io);
    if (!version.eql(current.version) or !try parentStillReachable(io, home, disk, parent.dir) or
        !try current.stillNamed(io, parent.dir, parent.leaf)) return error.ReplacementConflict;
}

fn inspectPair(io: Io, dir: Io.Dir, leaf: []const u8, temp: []const u8, before: Version, after: Version) !State {
    const limit = @max(before.size, after.size);
    const destination = try readSnapshot(io, dir, leaf, limit) orelse return .conflict;
    defer destination.file.close(io);
    const sibling = try readSnapshot(io, dir, temp, limit) orelse return if (before.eql(destination.version) and
        try destination.stillNamed(io, dir, leaf)) .unstaged else .conflict;
    defer sibling.file.close(io);

    const state: State = if (before.eql(destination.version) and after.eql(sibling.version))
        .staged
    else if (after.eql(destination.version) and before.eql(sibling.version))
        .published
    else
        return .conflict;
    try destination.file.sync(io);
    try sibling.file.sync(io);
    try vault_write.syncDirectory(io, dir);
    if (!try destination.stillNamed(io, dir, leaf) or !try sibling.stillNamed(io, dir, temp)) return .conflict;
    return state;
}

pub fn inspectRemoval(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, before: Version) !RemovalState {
    if (!supported) return error.AtomicExchangeUnavailable;
    const temp = try siblingName(id);
    const parent = vault_write.openParent(io, home, disk, false) catch |err| switch (err) {
        error.FileNotFound, error.UnsafePath => return .conflict,
        else => return err,
    };
    defer parent.dir.close(io);
    const state = inspectRemovalPair(io, parent.dir, parent.leaf, &temp, before) catch |err| switch (err) {
        error.ReplacementConflict => return .conflict,
        else => return err,
    };
    return if (state != .conflict and try parentStillReachable(io, home, disk, parent.dir)) state else .conflict;
}

fn inspectRemovalPair(io: Io, dir: Io.Dir, leaf: []const u8, temp: []const u8, before: Version) !RemovalState {
    const displaced = try readSnapshot(io, dir, temp, before.size) orelse return .unpublished;
    defer displaced.file.close(io);
    if (!before.eql(displaced.version) or !try nameAbsent(io, dir, leaf)) return .conflict;
    try displaced.file.sync(io);
    try vault_write.syncDirectory(io, dir);
    return if (try displaced.stillNamed(io, dir, temp) and try nameAbsent(io, dir, leaf)) .removed else .conflict;
}

fn nameAbsent(io: Io, dir: Io.Dir, name: []const u8) !bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    return false;
}

pub fn remove(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, before: Version) !void {
    try moveRemoval(io, home, disk, id, before, false);
}

pub fn restoreRemoved(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, before: Version) !void {
    try moveRemoval(io, home, disk, id, before, true);
}

fn moveRemoval(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, before: Version, restore: bool) !void {
    if (!supported) return error.AtomicExchangeUnavailable;
    const temp = try siblingName(id);
    const parent = try vault_write.openParent(io, home, disk, false);
    defer parent.dir.close(io);

    var leaf_z: [201:0]u8 = undefined;
    @memcpy(leaf_z[0..parent.leaf.len], parent.leaf);
    leaf_z[parent.leaf.len] = 0;
    const leaf = leaf_z[0..parent.leaf.len :0];
    const source = if (restore) &temp else leaf;
    const target = if (restore) leaf else &temp;
    const original = try readSnapshot(io, parent.dir, source, before.size) orelse return error.ReplacementConflict;
    defer original.file.close(io);
    if (!before.eql(original.version)) return error.ReplacementConflict;
    try original.file.sync(io);
    if (!try parentStillReachable(io, home, disk, parent.dir) or !try original.stillNamed(io, parent.dir, source)) {
        return error.ReplacementConflict;
    }

    try rename(parent.dir, source, target, false);
    try verifyRemovalMove(io, parent.dir, source, target, original);
    if (!(parentStillReachable(io, home, disk, parent.dir) catch return error.PostRemovalConflict)) {
        return error.PostRemovalConflict;
    }
}

fn verifyRemovalMove(io: Io, dir: Io.Dir, source: []const u8, target: []const u8, original: Snapshot) !void {
    vault_write.syncDirectory(io, dir) catch return error.PostRemovalSyncFailure;
    const moved = (readSnapshot(io, dir, target, original.version.size) catch return error.PostRemovalConflict) orelse
        return error.PostRemovalConflict;
    defer moved.file.close(io);
    if (moved.stat.inode != original.stat.inode or !moved.version.eql(original.version) or
        !(moved.stillNamed(io, dir, target) catch return error.PostRemovalConflict) or
        !(nameAbsent(io, dir, source) catch return error.PostRemovalConflict))
    {
        return error.PostRemovalConflict;
    }
}

pub fn exchange(io: Io, home: Io.Dir, disk: []const u8, id: StagedId, before: Version, after: Version) !void {
    if (!supported) return error.AtomicExchangeUnavailable;
    if (before.eql(after)) return error.UnchangedVersion;
    const temp = try siblingName(id);
    const parent = try vault_write.openParent(io, home, disk, false);
    defer parent.dir.close(io);
    const old = try readSnapshot(io, parent.dir, parent.leaf, before.size) orelse return error.ReplacementConflict;
    defer old.file.close(io);
    const new = try readSnapshot(io, parent.dir, &temp, after.size) orelse return error.ReplacementConflict;
    defer new.file.close(io);
    if (!before.eql(old.version) or !after.eql(new.version)) return error.ReplacementConflict;
    try old.file.sync(io);
    try new.file.sync(io);
    if (!try parentStillReachable(io, home, disk, parent.dir) or
        !try old.stillNamed(io, parent.dir, parent.leaf) or !try new.stillNamed(io, parent.dir, &temp))
    {
        return error.ReplacementConflict;
    }

    var leaf_z: [201:0]u8 = undefined;
    @memcpy(leaf_z[0..parent.leaf.len], parent.leaf);
    leaf_z[parent.leaf.len] = 0;
    try rename(parent.dir, leaf_z[0..parent.leaf.len :0], &temp, true);
    try verifyExchange(io, parent.dir, parent.leaf, &temp, old, new);
    if (!(parentStillReachable(io, home, disk, parent.dir) catch return error.PostExchangeConflict)) {
        return error.PostExchangeConflict;
    }
}

fn verifyExchange(io: Io, dir: Io.Dir, leaf: []const u8, temp: []const u8, old: Snapshot, new: Snapshot) !void {
    vault_write.syncDirectory(io, dir) catch return error.PostExchangeSyncFailure;
    const published = (readSnapshot(io, dir, leaf, new.version.size) catch return error.PostExchangeConflict) orelse
        return error.PostExchangeConflict;
    defer published.file.close(io);
    const displaced = (readSnapshot(io, dir, temp, old.version.size) catch return error.PostExchangeConflict) orelse
        return error.PostExchangeConflict;
    defer displaced.file.close(io);
    if (published.stat.inode != new.stat.inode or displaced.stat.inode != old.stat.inode or
        !published.version.eql(new.version) or !displaced.version.eql(old.version) or
        !(published.stillNamed(io, dir, leaf) catch return error.PostExchangeConflict) or
        !(displaced.stillNamed(io, dir, temp) catch return error.PostExchangeConflict))
    {
        return error.PostExchangeConflict;
    }
}

fn rename(dir: Io.Dir, source: [:0]const u8, target: [:0]const u8, exchange_names: bool) !void {
    const status = if (comptime builtin.os.tag == .linux)
        std.os.linux.errno(std.os.linux.renameat2(dir.handle, source, dir.handle, target, .{ .EXCHANGE = exchange_names, .NOREPLACE = !exchange_names }))
    else if (comptime builtin.os.tag.isDarwin())
        std.c.errno(std.c.renameatx_np(dir.handle, source, dir.handle, target, .{ .SWAP = exchange_names, .EXCL = !exchange_names, .NOFOLLOW_ANY = true }))
    else
        return error.AtomicExchangeUnavailable;
    switch (status) {
        .SUCCESS => {},
        .EXIST => return error.PathAlreadyExists,
        .NOSYS, .OPNOTSUPP, .INVAL, .XDEV => return error.AtomicExchangeUnavailable,
        .NOENT, .NOTDIR, .LOOP => return error.ReplacementConflict,
        else => return error.AtomicExchangeFailed,
    }
}

const testing = std.testing;
const test_disk = "global/lesson.md";
const first_id: StagedId = @splat('1');
const second_id: StagedId = @splat('2');

fn makeFixture() !testing.TmpDir {
    var fixture = testing.tmpDir(.{});
    errdefer fixture.cleanup();
    const io = testing.io;
    try fixture.dir.createDir(io, "memory", .fromMode(0o700));
    try fixture.dir.createDir(io, "memory/global", .fromMode(0o700));
    try fixture.dir.writeFile(io, .{ .sub_path = "memory/" ++ test_disk, .data = "before" });
    return fixture;
}

fn expectContents(dir: Io.Dir, name: []const u8, value: []const u8) !void {
    const actual = try dir.readFileAlloc(testing.io, name, testing.allocator, .limited(100));
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(value, actual);
}

test "vault replacement stages durably, exchanges inodes, and rolls back by verified exchange" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{});
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const after = Version.fromBytes("after");
    const sibling = try siblingName(first_id);
    const original = try dir.statFile(io, "lesson.md", .{});
    try testing.expectEqual(State.unstaged, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try stageFor(io, fixture.dir, test_disk, first_id, before, "after");
    try testing.expectEqual(State.staged, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try expectContents(dir, "lesson.md", "before");
    const staged = try dir.statFile(io, &sibling, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0), staged.permissions.toMode() & 0o077);

    try exchange(io, fixture.dir, test_disk, first_id, before, after);
    try testing.expectEqual(State.published, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try testing.expectEqual(staged.inode, (try dir.statFile(io, "lesson.md", .{})).inode);
    try testing.expectEqual(original.inode, (try dir.statFile(io, &sibling, .{})).inode);
    try expectContents(dir, "lesson.md", "after");
    try expectContents(dir, &sibling, "before");
    try testing.expectError(error.ReplacementConflict, exchange(io, fixture.dir, test_disk, first_id, before, after));

    try exchange(io, fixture.dir, test_disk, first_id, after, before);
    try testing.expectEqual(State.staged, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try expectContents(dir, "lesson.md", "before");
    try expectContents(dir, &sibling, "after");
}

test "vault replacement refuses outside writes to either side and preserves sibling collisions" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{});
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const after = Version.fromBytes("after");
    const sibling = try siblingName(first_id);
    try stageFor(io, fixture.dir, test_disk, first_id, before, "after");
    try testing.expectError(error.PathAlreadyExists, stageFor(io, fixture.dir, test_disk, first_id, before, "other"));

    try dir.writeFile(io, .{ .sub_path = "lesson.md", .data = "beyond" });
    try testing.expectError(error.ReplacementConflict, exchange(io, fixture.dir, test_disk, first_id, before, after));
    try testing.expectEqual(State.conflict, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try expectContents(dir, "lesson.md", "beyond");
    try expectContents(dir, &sibling, "after");

    try dir.writeFile(io, .{ .sub_path = "lesson.md", .data = "before" });
    try dir.writeFile(io, .{ .sub_path = &sibling, .data = "other" });
    try testing.expectError(error.ReplacementConflict, exchange(io, fixture.dir, test_disk, first_id, before, after));
    try testing.expectEqual(State.conflict, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try expectContents(dir, "lesson.md", "before");
    try expectContents(dir, &sibling, "other");

    try stageFor(io, fixture.dir, test_disk, second_id, before, "after");
    try exchange(io, fixture.dir, test_disk, second_id, before, after);
    try dir.writeFile(io, .{ .sub_path = "lesson.md", .data = "later" });
    try testing.expectError(error.ReplacementConflict, exchange(io, fixture.dir, test_disk, second_id, after, before));
    try expectContents(dir, "lesson.md", "later");
    try expectContents(dir, &(try siblingName(second_id)), "before");
}

test "vault replacement refuses symlink and nonregular leaves and symlink parents" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{});
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const after = Version.fromBytes("after");
    const sibling = try siblingName(first_id);
    try dir.writeFile(io, .{ .sub_path = "canary", .data = "before" });
    try dir.deleteFile(io, "lesson.md");
    try dir.symLink(io, "canary", "lesson.md", .{});
    try testing.expectError(error.ReplacementConflict, stageFor(io, fixture.dir, test_disk, first_id, before, "after"));
    try testing.expectEqual(State.conflict, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try expectContents(dir, "canary", "before");

    try dir.deleteFile(io, "lesson.md");
    try dir.createDir(io, "lesson.md", .fromMode(0o700));
    try testing.expectError(error.ReplacementConflict, stageFor(io, fixture.dir, test_disk, first_id, before, "after"));
    try dir.deleteDir(io, "lesson.md");
    try dir.writeFile(io, .{ .sub_path = "lesson.md", .data = "before" });
    try dir.hardLink("lesson.md", dir, "hardlink.md", io, .{});
    try testing.expectError(error.ReplacementConflict, stageFor(io, fixture.dir, test_disk, first_id, before, "after"));
    try dir.deleteFile(io, "hardlink.md");
    try dir.symLink(io, "canary", &sibling, .{});
    try testing.expectError(error.ReplacementConflict, exchange(io, fixture.dir, test_disk, first_id, before, after));
    try expectContents(dir, "lesson.md", "before");
    try expectContents(dir, "canary", "before");

    try dir.symLink(io, ".", "linked", .{ .is_directory = true });
    try testing.expectError(error.UnsafePath, stageFor(io, fixture.dir, "global/linked/lesson.md", first_id, before, "after"));
}

test "vault replacement preserves a late outside edit exchanged after snapshot validation" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{ .iterate = true });
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const after = Version.fromBytes("after");
    const sibling = try siblingName(first_id);
    try stageFor(io, fixture.dir, test_disk, first_id, before, "after");
    const old = (try readSnapshot(io, dir, "lesson.md", before.size)).?;
    defer old.file.close(io);
    const new = (try readSnapshot(io, dir, &sibling, after.size)).?;
    defer new.file.close(io);
    try dir.writeFile(io, .{ .sub_path = "outside.md", .data = "beyond" });
    try dir.rename("outside.md", dir, "lesson.md", io);
    try rename(dir, "lesson.md", &sibling, true);
    try testing.expectError(error.PostExchangeConflict, verifyExchange(io, dir, "lesson.md", &sibling, old, new));
    try testing.expectEqual(State.conflict, try inspect(io, fixture.dir, test_disk, first_id, before, after));
    try expectContents(dir, &sibling, "beyond");
    try expectContents(dir, "lesson.md", "after");
}

test "vault replacement detects a parent renamed after opening" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const parent = try vault_write.openParent(io, fixture.dir, test_disk, false);
    defer parent.dir.close(io);
    try testing.expect(try parentStillReachable(io, fixture.dir, test_disk, parent.dir));
    try fixture.dir.rename("memory/global", fixture.dir, "memory/previous", io);
    try fixture.dir.createDir(io, "memory/global", .fromMode(0o700));
    try testing.expect(!try parentStillReachable(io, fixture.dir, test_disk, parent.dir));
    try expectContents(parent.dir, parent.leaf, "before");
}

test "vault removal preserves the original inode through recovery and verified restoration" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{});
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const sibling = try siblingName(first_id);
    const inode = (try dir.statFile(io, "lesson.md", .{})).inode;

    try testing.expectEqual(RemovalState.unpublished, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try remove(io, fixture.dir, test_disk, first_id, before);
    try testing.expect(try nameAbsent(io, dir, "lesson.md"));
    try testing.expectEqual(RemovalState.removed, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try testing.expectEqual(inode, (try dir.statFile(io, &sibling, .{})).inode);
    try expectContents(dir, &sibling, "before");

    try restoreRemoved(io, fixture.dir, test_disk, first_id, before);
    try testing.expectEqual(RemovalState.unpublished, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try testing.expectEqual(inode, (try dir.statFile(io, "lesson.md", .{})).inode);
    try remove(io, fixture.dir, test_disk, first_id, before);
    try discardSibling(io, fixture.dir, test_disk, first_id, before);
    try testing.expect(try nameAbsent(io, dir, "lesson.md"));
    try testing.expect(try nameAbsent(io, dir, &sibling));
    try testing.expectEqual(RemovalState.unpublished, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
}

test "vault removal preserves colliding and externally changed files" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{});
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const sibling = try siblingName(first_id);

    try dir.writeFile(io, .{ .sub_path = "lesson.md", .data = "beyond" });
    try testing.expectError(error.ReplacementConflict, remove(io, fixture.dir, test_disk, first_id, before));
    try expectContents(dir, "lesson.md", "beyond");
    try testing.expect(try nameAbsent(io, dir, &sibling));
    try testing.expectEqual(RemovalState.unpublished, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));

    try dir.writeFile(io, .{ .sub_path = "lesson.md", .data = "before" });
    try dir.writeFile(io, .{ .sub_path = &sibling, .data = "collision" });
    try testing.expectError(error.PathAlreadyExists, remove(io, fixture.dir, test_disk, first_id, before));
    try testing.expectEqual(RemovalState.conflict, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try expectContents(dir, "lesson.md", "before");
    try expectContents(dir, &sibling, "collision");

    try dir.deleteFile(io, &sibling);
    try remove(io, fixture.dir, test_disk, first_id, before);
    try dir.writeFile(io, .{ .sub_path = "lesson.md", .data = "beyond" });
    try testing.expectError(error.PathAlreadyExists, restoreRemoved(io, fixture.dir, test_disk, first_id, before));
    try testing.expectEqual(RemovalState.conflict, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try expectContents(dir, "lesson.md", "beyond");
    try expectContents(dir, &sibling, "before");

    try dir.deleteFile(io, "lesson.md");
    try dir.writeFile(io, .{ .sub_path = &sibling, .data = "beyond" });
    try testing.expectEqual(RemovalState.conflict, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try testing.expectError(error.ReplacementConflict, discardSibling(io, fixture.dir, test_disk, first_id, before));
    try expectContents(dir, &sibling, "beyond");
}

test "vault removal refuses symlink leaves and parent traversal" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{});
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const sibling = try siblingName(first_id);
    try dir.symLink(io, ".", "linked", .{ .is_directory = true });
    try testing.expectError(error.UnsafePath, remove(io, fixture.dir, "global/linked/lesson.md", first_id, before));
    try testing.expectEqual(RemovalState.conflict, try inspectRemoval(io, fixture.dir, "global/linked/lesson.md", first_id, before));

    try dir.rename("lesson.md", dir, "canary", io);
    try dir.symLink(io, "canary", "lesson.md", .{});
    try testing.expectError(error.ReplacementConflict, remove(io, fixture.dir, test_disk, first_id, before));
    try testing.expectEqual(RemovalState.unpublished, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try testing.expect(try nameAbsent(io, dir, &sibling));
    try expectContents(dir, "canary", "before");
}

test "vault removal detects and preserves a late outside edit moved to the sibling" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{ .iterate = true });
    defer dir.close(io);
    const before = Version.fromBytes("before");
    const sibling = try siblingName(first_id);
    const original = (try readSnapshot(io, dir, "lesson.md", before.size)).?;
    defer original.file.close(io);

    try dir.writeFile(io, .{ .sub_path = "outside.md", .data = "beyond" });
    try dir.rename("outside.md", dir, "lesson.md", io);
    try rename(dir, "lesson.md", &sibling, false);
    try testing.expectError(error.PostRemovalConflict, verifyRemovalMove(io, dir, "lesson.md", &sibling, original));
    try testing.expectEqual(RemovalState.conflict, try inspectRemoval(io, fixture.dir, test_disk, first_id, before));
    try testing.expect(try nameAbsent(io, dir, "lesson.md"));
    try expectContents(dir, &sibling, "beyond");
}

test "vault current version separates a missing path from filesystem collisions" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var fixture = try makeFixture();
    defer fixture.cleanup();
    const dir = try fixture.dir.openDir(io, "memory/global", .{});
    defer dir.close(io);

    const before = Version.fromBytes("before");
    try testing.expectEqualDeep(before, (try currentVersion(io, fixture.dir, test_disk, before.size)).?);
    try testing.expect((try currentVersion(io, fixture.dir, "global/missing.md", before.size)) == null);
    try testing.expect((try currentVersion(io, fixture.dir, "global/missing/note.md", before.size)) == null);
    try testing.expectError(error.ReplacementConflict, currentVersion(io, fixture.dir, "global/../outside.md", before.size));
    try testing.expectError(error.ReplacementConflict, currentVersion(io, fixture.dir, test_disk, before.size - 1));

    if (std.c.geteuid() != 0) {
        try dir.setFilePermissions(io, "lesson.md", .fromMode(0o000), .{});
        try testing.expectError(error.AccessDenied, currentVersion(io, fixture.dir, test_disk, before.size));
        try dir.setFilePermissions(io, "lesson.md", .fromMode(0o600), .{});
    }

    try dir.hardLink("lesson.md", dir, "hardlink.md", io, .{});
    try testing.expectError(error.ReplacementConflict, currentVersion(io, fixture.dir, test_disk, before.size));
    try dir.createDir(io, "directory.md", .fromMode(0o700));
    try testing.expectError(error.ReplacementConflict, currentVersion(io, fixture.dir, "global/directory.md", before.size));
    try dir.symLink(io, "missing.md", "linked.md", .{});
    try testing.expectError(error.ReplacementConflict, currentVersion(io, fixture.dir, "global/linked.md", before.size));
    try dir.symLink(io, ".", "linked", .{ .is_directory = true });
    try testing.expectError(error.ReplacementConflict, currentVersion(io, fixture.dir, "global/linked/missing.md", before.size));
}
