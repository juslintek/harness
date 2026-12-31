const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const sessions = @import("../auth/sessions.zig");
const private_checkout = @import("private_checkout.zig");

const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const Kind = enum { runs, @"run-scratch" };
pub const marker_name = ".harness-artifact-owner";
const marker_prefix = "marker:";

const DiskIdentity = struct {
    mount: u64,
    major: u32,
    minor: u32,
    inode: u64,
    birth_seconds: ?i64,
    birth_nanos: u32,

    fn write(self: DiskIdentity, buffer: []u8, marker: ?[]const u8) ![]const u8 {
        if (marker) |value| return std.fmt.bufPrint(buffer, marker_prefix ++ "{d}:{d}:{d}:{s}", .{ self.major, self.minor, self.inode, value });
        const born = self.birth_seconds orelse return error.ArtifactIdentityUnavailable;
        return std.fmt.bufPrint(buffer, "{d}:{d}:{d}:{d}:{d}", .{ self.major, self.minor, self.inode, born, self.birth_nanos });
    }
};

fn diskIdentity(dir: Dir) !DiskIdentity {
    if (builtin.os.tag != .linux) return error.ArtifactIdentityUnavailable;
    const linux = std.os.linux;
    var stat: linux.Statx = undefined;
    const wanted: linux.STATX = .{ .TYPE = true, .INO = true, .BTIME = true, .MNT_ID = true };
    const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, wanted, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.TYPE or !stat.mask.INO or !stat.mask.MNT_ID or
        !linux.S.ISDIR(stat.mode)) return error.ArtifactIdentityUnavailable;
    return .{
        .mount = stat.mnt_id,
        .major = stat.dev_major,
        .minor = stat.dev_minor,
        .inode = stat.ino,
        .birth_seconds = if (stat.mask.BTIME) stat.btime.sec else null,
        .birth_nanos = if (stat.mask.BTIME) stat.btime.nsec else 0,
    };
}

fn mountId(dir: Dir) !u64 {
    if (builtin.os.tag != .linux) return error.ArtifactIdentityUnavailable;
    const linux = std.os.linux;
    var stat: linux.Statx = undefined;
    const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .MNT_ID = true }, &stat);
    if (linux.errno(rc) != .SUCCESS or !stat.mask.MNT_ID) return error.ArtifactIdentityUnavailable;
    return stat.mnt_id;
}

const Record = struct { id: []const u8, kind: Kind, identity: []const u8 };

pub const Witness = struct {
    bytes: [128]u8 = undefined,
    len: usize = 0,
    uses_marker: bool = false,

    pub fn value(self: *const Witness) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn record(db: sqlite.Db, args: Record) !void {
    try codes.execute(db, "INSERT INTO private_run_artifacts (run_id, kind, identity) VALUES (?, ?, ?)", &.{
        .{ .text = args.id }, .{ .text = @tagName(args.kind) }, .{ .text = args.identity },
    });
}

pub fn capture(io: std.Io, parent: Dir, id: []const u8) !Witness {
    try private_checkout.validateRunId(id);
    const dir = try parent.openDir(io, id, .{ .follow_symlinks = false });
    defer dir.close(io);
    const fingerprint = try diskIdentity(dir);
    if (fingerprint.birth_seconds == null) return captureMarker(io, dir, fingerprint);
    var witness: Witness = .{};
    witness.len = (try fingerprint.write(&witness.bytes, null)).len;
    return witness;
}

fn captureMarker(io: std.Io, dir: Dir, fingerprint: DiskIdentity) !Witness {
    const token = try sessions.newToken(io);
    const file = try dir.createFile(io, marker_name, .{ .exclusive = true, .permissions = .fromMode(0o400) });
    defer file.close(io);
    try file.writeStreamingAll(io, &token);
    var witness: Witness = .{ .uses_marker = true };
    witness.len = (try fingerprint.write(&witness.bytes, &token)).len;
    return witness;
}

fn readMarker(dir: Dir, io: std.Io) ![sessions.token_len]u8 {
    const stat = dir.statFile(io, marker_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.ArtifactIdentityMismatch,
        else => return err,
    };
    if (stat.kind != .file or stat.size != sessions.token_len) return error.ArtifactIdentityMismatch;
    const file = try dir.openFile(io, marker_name, .{ .follow_symlinks = false });
    defer file.close(io);
    var marker: [sessions.token_len]u8 = undefined;
    if (try file.readPositionalAll(io, &marker, 0) != marker.len) return error.ArtifactIdentityMismatch;
    return marker;
}

pub fn remember(app: *app_mod.App, id: []const u8, kind: Kind, witness: *const Witness) !void {
    try codes.run(app, Record{ .id = id, .kind = kind, .identity = witness.value() }, record);
}

pub fn expected(db: sqlite.Db, a: Allocator, id: []const u8, kind: Kind) !?[]const u8 {
    const row = try codes.prepared(db, "SELECT identity FROM private_run_artifacts WHERE run_id = ? AND kind = ?", &.{
        .{ .text = id }, .{ .text = @tagName(kind) },
    });
    defer row.finalize();
    return if (try row.step()) try row.textAlloc(a, 0) else null;
}

fn openDirectory(parent: Dir, io: std.Io, name: []const u8) !?Dir {
    return parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        error.NotDir, error.SymLinkLoop => error.UntrustedArtifactDirectory,
        else => err,
    };
}

fn removeContents(dir: Dir, io: std.Io, mount: u64, depth: usize, keep_marker: bool) !void {
    if (depth == 128) return error.ArtifactTreeTooDeep;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (keep_marker and std.mem.eql(u8, entry.name, marker_name)) continue;
        if (dir.deleteFile(io, entry.name)) |_| {
            continue;
        } else |err| switch (err) {
            error.FileNotFound => continue,
            error.IsDir => {},
            else => return err,
        }
        const child = (try openDirectory(dir, io, entry.name)) orelse continue;
        defer child.close(io);
        if (try mountId(child) != mount) return error.UntrustedArtifactMount;
        try removeContents(child, io, mount, depth + 1, false);
        try dir.deleteDir(io, entry.name);
    }
}

pub fn remove(io: std.Io, home: Dir, parent: Dir, id: []const u8, stored: []const u8) !void {
    try private_checkout.validateRunId(id);
    const dir = (try openDirectory(parent, io, id)) orelse return;
    defer dir.close(io);
    const mount = try mountId(home);
    const actual = try diskIdentity(dir);
    if (mount != actual.mount or mount != try mountId(parent)) return error.UntrustedArtifactMount;
    var buffer: [128]u8 = undefined;
    const marker = if (std.mem.startsWith(u8, stored, marker_prefix)) try readMarker(dir, io) else null;
    if (!std.mem.eql(u8, stored, try actual.write(&buffer, if (marker) |*value| value else null))) return error.ArtifactIdentityMismatch;
    try removeContents(dir, io, mount, 0, marker != null);
    const current = (try openDirectory(parent, io, id)) orelse return;
    defer current.close(io);
    if (!std.meta.eql(try diskIdentity(current), actual)) return error.ArtifactIdentityMismatch;
    if (marker != null) try dir.deleteFile(io, marker_name);
    try parent.deleteDir(io, id);
}

test "sandbox recovery fallback marker keeps a copied replacement and removes the original" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const id = "018e1234-5678-7abc-8def-0123456789ab";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, id, .fromMode(0o700));
    const original = try tmp.dir.openDir(io, id, .{});
    defer original.close(io);
    const witness = try captureMarker(io, original, try diskIdentity(original));
    const marker = try readMarker(original, io);
    try tmp.dir.rename(id, tmp.dir, "original", io);
    try tmp.dir.createDir(io, id, .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = id ++ "/" ++ marker_name, .data = &marker });
    try testing.expectError(error.ArtifactIdentityMismatch, remove(io, tmp.dir, tmp.dir, id, witness.value()));
    try tmp.dir.access(io, id ++ "/" ++ marker_name, .{});
    try tmp.dir.rename(id, tmp.dir, "replacement", io);
    try tmp.dir.rename("original", tmp.dir, id, io);
    try remove(io, tmp.dir, tmp.dir, id, witness.value());
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, id, .{}));
    try tmp.dir.access(io, "replacement/" ++ marker_name, .{});
}
