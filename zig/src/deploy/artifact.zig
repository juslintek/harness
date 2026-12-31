const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Snapshot = struct {
    path: []const u8,
    sha256: [Sha256.digest_length * 2]u8,
};

pub fn resolve(allocator: Allocator, io: Io, home: []const u8, name: []const u8) !?Snapshot {
    const length = std.unicode.utf8CountCodepoints(name) catch return null;
    if (length == 0 or length > 300 or std.mem.findScalar(u8, name, 0) != null) return null;
    return findSnapshot(allocator, io, home, name, null);
}

fn findSnapshot(allocator: Allocator, io: Io, home: []const u8, name: []const u8, output: ?Io.File) !?Snapshot {
    if (comptime builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.OperationUnsupported;
    const home_dist = try std.fs.path.join(allocator, &.{ home, "dist" });
    defer allocator.free(home_dist);
    for ([_][]const u8{ home_dist, "dist" }) |dist| {
        if (resolveIn(allocator, io, dist, name, output) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop, error.IsDir, error.NameTooLong => null,
            else => return err,
        }) |snapshot| return snapshot;
    }
    return null;
}

fn resolveIn(allocator: Allocator, io: Io, dist: []const u8, name: []const u8, output: ?Io.File) !?Snapshot {
    const cwd = Dir.cwd();
    var root_buffer: [Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try cwd.realPathFile(io, dist, &root_buffer)];
    const candidate = try std.fs.path.resolveAlloc(allocator, &.{ root, name });
    defer allocator.free(candidate);

    var path_buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try cwd.realPathFile(io, candidate, &path_buffer)];
    if (root.len <= 1 or path.len <= root.len + 1 or
        !std.mem.startsWith(u8, path, root) or path[root.len] != '/') return null;
    if (output != null and !std.mem.eql(u8, name, path)) return null;

    const parent = try openCanonicalDir(io, std.fs.path.dirname(path).?);
    defer parent.close(io);
    const leaf = std.fs.path.basename(path);
    const named = try parent.statFile(io, leaf, .{ .follow_symlinks = false });
    if (named.kind != .file) return null;

    try io.checkCancel();
    const fd = try std.posix.openat(parent.handle, leaf, .{
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const opened = try file.stat(io);
    if (!sameFile(named, opened) or !try stillAt(io, file, path)) return null;

    var hasher = Sha256.init(.{});
    var buffer: [32 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < opened.size) {
        const chunk = buffer[0..@min(buffer.len, opened.size - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len) return null;
        hasher.update(chunk);
        if (output) |destination| try destination.writePositionalAll(io, chunk, offset);
        offset += chunk.len;
    }

    if (!sameFile(opened, try file.stat(io)) or !try stillAt(io, file, path)) return null;
    const current_parent = try openCanonicalDir(io, std.fs.path.dirname(path).?);
    defer current_parent.close(io);
    if (!sameFile(opened, try current_parent.statFile(io, leaf, .{ .follow_symlinks = false }))) return null;

    var current_buffer: [Dir.max_path_bytes]u8 = undefined;
    const current_root = current_buffer[0..try cwd.realPathFile(io, dist, &current_buffer)];
    if (!std.mem.eql(u8, root, current_root)) return null;
    const current_path = current_buffer[0..try cwd.realPathFile(io, candidate, &current_buffer)];
    if (!std.mem.eql(u8, path, current_path)) return null;
    if (output) |destination| try destination.setLength(io, offset);

    return .{
        .path = try allocator.dupe(u8, path),
        .sha256 = std.fmt.bytesToHex(hasher.finalResult(), .lower),
    };
}

const stage_prefix = ".deploy-stage-";
const payload_name = "harness";

fn validStageId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

fn stageName(buffer: []u8, id: []const u8) ![]const u8 {
    if (!validStageId(id)) return error.InvalidRequestId;
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ stage_prefix, id });
}

pub fn stageId(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, stage_prefix)) return null;
    const id = name[stage_prefix.len..];
    return if (validStageId(id)) id else null;
}

pub fn stage(allocator: Allocator, io: Io, home: []const u8, id: []const u8, approved_path: []const u8, approved_hash: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(approved_path) or std.mem.findScalar(u8, approved_path, 0) != null)
        return error.ArtifactChanged;
    var name_buffer: [stage_prefix.len + 128]u8 = undefined;
    const name = try stageName(&name_buffer, id);
    const parent = try Dir.cwd().openDir(io, home, .{ .follow_symlinks = false });
    defer parent.close(io);
    try parent.createDir(io, name, .fromMode(0o700));
    errdefer removeStage(io, home, id) catch |err| std.log.warn("could not remove deploy snapshot: {t}", .{err});
    const directory = try parent.openDir(io, name, .{ .follow_symlinks = false });
    defer directory.close(io);
    const file = try directory.createFile(io, payload_name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    const snapshot = (try findSnapshot(allocator, io, home, approved_path, file)) orelse return error.ArtifactChanged;
    defer allocator.free(snapshot.path);
    if (!std.mem.eql(u8, approved_hash, &snapshot.sha256)) return error.ArtifactChanged;
    try file.setPermissions(io, .fromMode(0o755));
    return std.fs.path.join(allocator, &.{ home, name, payload_name });
}

pub fn removeStage(io: Io, home: []const u8, id: []const u8) !void {
    var name_buffer: [stage_prefix.len + 128]u8 = undefined;
    const name = try stageName(&name_buffer, id);
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    const parent = try Dir.cwd().openDir(io, home, .{ .follow_symlinks = false });
    defer parent.close(io);
    {
        const directory = parent.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer directory.close(io);
        directory.deleteFile(io, payload_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    try parent.deleteDir(io, name);
}

fn openCanonicalDir(io: Io, path: []const u8) !Dir {
    var dir = try Dir.openDirAbsolute(io, "/", .{ .follow_symlinks = false });
    errdefer dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        const child = try dir.openDir(io, part, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
    }
    return dir;
}

fn sameFile(expected: Io.File.Stat, actual: Io.File.Stat) bool {
    return actual.kind == .file and expected.inode == actual.inode and expected.size == actual.size and
        expected.mtime.nanoseconds == actual.mtime.nanoseconds and expected.ctime.nanoseconds == actual.ctime.nanoseconds;
}

fn stillAt(io: Io, file: Io.File, expected: []const u8) !bool {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const actual = buffer[0..try file.realPath(io, &buffer)];
    return std.mem.eql(u8, expected, actual);
}

test "deploy artifact snapshots the canonical in-tree file and streams its hash" {
    const testing = std.testing;
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist/bin");
    var bytes: [40 * 1024]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i % 251);
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/bin/harness", .data = &bytes });
    try tmp.dir.symLink(io, "bin/harness", "dist/current", .{});

    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    const expected = try tmp.dir.realPathFileAlloc(io, "dist/bin/harness", allocator);
    defer allocator.free(expected);
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&bytes, &hash, .{});

    for ([_][]const u8{ "current", expected }) |name| {
        const snapshot = (try resolve(allocator, io, home, name)).?;
        defer allocator.free(snapshot.path);
        try testing.expectEqualStrings(expected, snapshot.path);
        try testing.expectEqualStrings(&std.fmt.bytesToHex(hash, .lower), &snapshot.sha256);
    }
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.posix.mode_t) c_int;

test "deploy artifact rejects traversal, escaping links, sibling prefixes and nonregular files" {
    const testing = std.testing;
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist/dir");
    try tmp.dir.createDirPath(io, "dist-out");
    try tmp.dir.writeFile(io, .{ .sub_path = "dist-out/harness", .data = "outside" });
    try tmp.dir.symLink(io, "../dist-out", "dist/escape", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing", "dist/broken", .{});

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const fifo = try std.fmt.allocPrintSentinel(allocator, "{s}/dist/fifo", .{root}, 0);
    defer allocator.free(fifo);
    try testing.expectEqual(0, mkfifo(fifo, 0o600));
    for ([_][]const u8{ "dir", "../dist-out/harness", "escape/harness", "broken", "fifo" }) |name| {
        try testing.expectEqual(null, try resolve(allocator, io, root, name));
    }
    try testing.expectEqual(null, try resolve(allocator, io, root, "invalid\x00name"));
    try testing.expectEqual(null, try resolve(allocator, io, root, &@as([301]u8, @splat('a'))));
}

test "deploy stage pins approved bytes before the source can change" {
    const testing = std.testing;
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "dist", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/harness", .data = "approved" });
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    const approved = (try resolve(allocator, io, home, "harness")).?;
    defer allocator.free(approved.path);
    const staged = try stage(allocator, io, home, "first", approved.path, &approved.sha256);
    defer allocator.free(staged);
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/harness", .data = "changed" });
    const bytes = try Dir.cwd().readFileAlloc(io, staged, allocator, .limited(32));
    defer allocator.free(bytes);
    try testing.expectEqualStrings("approved", bytes);
    try testing.expectError(error.ArtifactChanged, stage(allocator, io, home, "second", approved.path, &approved.sha256));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".deploy-stage-second", .{}));
    try removeStage(io, home, "first");
    try testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, staged, .{}));
}
