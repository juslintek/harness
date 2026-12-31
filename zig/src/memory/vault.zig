const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Location = union(enum) {
    global,
    org: []const u8,
    project: struct { org: []const u8, project: []const u8 },
    agent: struct { org: []const u8, member: []const u8 },
};

fn validId(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

pub fn validRelative(value: []const u8, kind: enum { file, directory }) bool {
    if (value.len > 200) return false;
    if (kind == .file and !std.mem.endsWith(u8, value, ".md")) return false;
    var parts = std.mem.splitScalar(u8, value, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return false;
        if ((kind == .directory or parts.index != null) and std.mem.endsWith(u8, part, ".md")) return false;
        for (part) |ch| {
            if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '.' and ch != '_' and ch != '-') return false;
        }
    }
    return true;
}

pub fn locate(disk: []const u8) ?Location {
    const eq = std.mem.eql;
    var parts = std.mem.splitScalar(u8, disk, '/');
    const root = parts.next() orelse return null;
    if (eq(u8, root, "global")) return if (validRelative(parts.rest(), .file)) .global else null;
    if (!eq(u8, root, "orgs")) return null;
    const org = parts.next() orelse return null;
    if (!validId(org)) return null;
    const scope = parts.next() orelse return null;
    if (eq(u8, scope, "org")) return if (validRelative(parts.rest(), .file)) .{ .org = org } else null;
    const owner = parts.next() orelse return null;
    if (!validId(owner) or !validRelative(parts.rest(), .file)) return null;
    if (eq(u8, scope, "projects")) return .{ .project = .{ .org = org, .project = owner } };
    if (eq(u8, scope, "agents")) return .{ .agent = .{ .org = org, .member = owner } };
    return null;
}

pub fn openNote(io: Io, dir: Io.Dir, name: []const u8) ?Io.File {
    return openNoteChecked(io, dir, name) catch null;
}

pub fn openNoteChecked(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    if (name.len == 0 or name.len > 200 or std.mem.findAny(u8, name, "/\\\x00") != null or
        std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.UnsafePath;
    if (comptime builtin.os.tag == .linux or builtin.os.tag.isDarwin()) {
        try io.checkCancel();
        const fd = try std.posix.openat(dir.handle, name, .{
            .NONBLOCK = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
            .NOCTTY = true,
        }, 0);
        return .{ .handle = fd, .flags = .{ .nonblocking = true } };
    }
    const before = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (before.kind != .file) return error.UnsafePath;
    return dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
}

pub fn read(io: Io, allocator: Allocator, home: []const u8, disk: []const u8) !?[]const u8 {
    return readLimited(io, allocator, home, disk, .unlimited);
}

pub fn readLimited(io: Io, allocator: Allocator, home: []const u8, disk: []const u8, limit: Io.Limit) !?[]const u8 {
    if (locate(disk) == null) return null;
    const home_dir = Io.Dir.cwd().openDir(io, home, .{}) catch return null;
    defer home_dir.close(io);
    var dir = home_dir.openDir(io, "memory", .{ .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    var parts = std.mem.splitScalar(u8, disk, '/');
    while (parts.next()) |part| {
        if (parts.index == null) {
            const file = openNote(io, dir, part) orelse return null;
            defer file.close(io);
            const stat = file.stat(io) catch return null;
            if (stat.kind != .file or (limit != .unlimited and stat.size > @backingInt(limit))) return null;
            var buffer: [4096]u8 = undefined;
            var reader = file.reader(io, &buffer);
            return reader.interface.allocRemaining(allocator, limit) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
        }
        const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch return null;
        dir.close(io);
        dir = next;
    }
    unreachable;
}

pub fn matchesHash(text: []const u8, indexed_hash: []const u8) bool {
    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    return std.mem.eql(u8, &hex, indexed_hash);
}

fn takeNewline(text: []const u8) []const u8 {
    if (std.mem.startsWith(u8, text, "\r\n")) return text[2..];
    if (std.mem.startsWith(u8, text, "\n")) return text[1..];
    return text;
}

fn startsMapping(value: []const u8) bool {
    var lines = std.mem.splitScalar(u8, value, '\n');
    while (lines.next()) |line| {
        const first = std.mem.trim(u8, line, " \t\r");
        if (first.len == 0 or first[0] == '#') continue;
        if (first[0] == '{' and std.mem.endsWith(u8, std.mem.trimEnd(u8, value, " \t\r\n"), "}")) return true;
        if (first[0] == '-' or first[0] == '[') return false;
        const colon = std.mem.findScalar(u8, first, ':') orelse return false;
        return colon > 0 and (colon + 1 == first.len or std.ascii.isWhitespace(first[colon + 1]));
    }
    return false;
}

pub fn markdownBody(text: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, text, "---")) return text;
    const contents = takeNewline(text[3..]);
    if (contents.len == text.len - 3) return text;
    const end = std.mem.find(u8, contents, "\n---") orelse return text;
    if (!startsMapping(contents[0..end])) return text;
    return takeNewline(takeNewline(contents[end + 4 ..]));
}
