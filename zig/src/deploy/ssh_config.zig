const std = @import("std");
const builtin = @import("builtin");
const parity = @import("../parity.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const ScanError = Allocator.Error || Io.Cancelable;
const path = std.fs.path;
const eq = std.mem.eql;
const max_chars = 256 * 1024;
const whitespace = " \t\r\n\x0b\x0c";

extern "c" fn fnmatch(pattern: [*:0]const u8, name: [*:0]const u8, flags: c_int) c_int;

pub const Host = struct {
    name: []const u8,
    address: []const u8,
    user: ?[]const u8 = null,
    port: ?u16 = null,
    identity_file: ?[]const u8 = null,
    source: ?ConfigSource = null,

    fn apply(host: *Host, key: []const u8, value: []const u8) void {
        if (std.ascii.eqlIgnoreCase(key, "hostname") and eq(u8, host.address, host.name)) {
            host.address = value;
        } else if (std.ascii.eqlIgnoreCase(key, "user")) {
            if (host.user == null) host.user = value;
        } else if (std.ascii.eqlIgnoreCase(key, "identityfile")) {
            if (host.identity_file == null) host.identity_file = value;
        } else if (std.ascii.eqlIgnoreCase(key, "port") and host.port == null) {
            const port = parity.jsNumber(value);
            if (port > 0 and port < 65536 and port == @trunc(port)) host.port = @intFromFloat(port);
        }
    }
};

fn relativeInside(root: []const u8, full_path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, full_path, root)) return null;
    const suffix = full_path[root.len..];
    if (suffix.len < 2 or suffix[0] != '/' or std.mem.startsWith(u8, suffix[1..], "..")) return null;
    return suffix[1..];
}

fn orderedPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const Entry = struct { key: []const u8, value: []const u8 };

fn beforeComment(raw: []const u8) []const u8 {
    var quoted = false;
    var escaped = false;
    for (raw, 0..) |byte, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        switch (byte) {
            '\\' => escaped = true,
            '"' => quoted = !quoted,
            '#' => if (!quoted and (i == 0 or std.ascii.isWhitespace(raw[i - 1]))) return raw[0..i],
            else => {},
        }
    }
    return raw;
}

fn splitLine(raw: []const u8) ?Entry {
    const line = parity.jsTrim(beforeComment(raw));
    const key_end = for (line, 0..) |c, i| {
        if (!std.ascii.isAlphabetic(c)) break i;
    } else return null;
    if (key_end == 0) return null;
    const rest = parity.jsTrim(line[key_end..]);
    if (rest.len == 0 or (rest[0] != '=' and line[key_end..].ptr == rest.ptr)) return null;
    const quoted = if (rest[0] == '=') parity.jsTrim(rest[1..]) else rest;
    const value = if (quoted.len >= 2 and quoted[0] == '"' and quoted[quoted.len - 1] == '"')
        quoted[1 .. quoted.len - 1]
    else
        quoted;
    return if (value.len == 0) null else .{ .key = line[0..key_end], .value = value };
}

const FileId = struct {
    device: u64,
    inode: u64,
};

const FileStat = struct {
    id: FileId,
    size: u64,
};

const ConfigSource = struct { path: []const u8, id: FileId };
const Config = struct { source: ConfigSource, text: []const u8 };

const Identities = struct {
    paths: std.StringHashMapUnmanaged(void) = .empty,
    files: std.AutoHashMapUnmanaged(FileId, void) = .empty,

    fn contains(self: *const Identities, file_path: []const u8, id: FileId) bool {
        return self.paths.contains(file_path) or self.files.contains(id);
    }
};

fn statPath(file_path: [:0]const u8) ?FileStat {
    if (builtin.os.tag == .linux) return linuxStat(std.os.linux.AT.FDCWD, file_path, 0);
    var stat: std.c.Stat = undefined;
    return if (std.c.stat(file_path, &stat) == 0) fromC(stat) else null;
}

fn statOpened(fd: std.posix.fd_t) ?FileStat {
    if (builtin.os.tag == .linux) return linuxStat(fd, "", std.os.linux.AT.EMPTY_PATH);
    var stat: std.c.Stat = undefined;
    return if (std.c.fstat(fd, &stat) == 0) fromC(stat) else null;
}

fn fromC(stat: std.c.Stat) ?FileStat {
    if (stat.mode & std.c.S.IFMT != std.c.S.IFREG or stat.size < 0) return null;
    return .{ .id = .{ .device = @bitCast(@as(i64, stat.dev)), .inode = stat.ino }, .size = @intCast(stat.size) };
}

fn linuxStat(fd: std.posix.fd_t, file_path: [:0]const u8, flags: u32) ?FileStat {
    const linux = std.os.linux;
    var stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, file_path, flags, .{ .TYPE = true, .INO = true, .SIZE = true }, &stat)) != .SUCCESS or
        !stat.mask.TYPE or !stat.mask.INO or !stat.mask.SIZE or stat.mode & linux.S.IFMT != linux.S.IFREG)
        return null;
    const device = (@as(u64, stat.dev_major) << 32) | stat.dev_minor;
    return .{ .id = .{ .device = device, .inode = stat.ino }, .size = stat.size };
}

const Scan = struct {
    arena: Allocator,
    io: Io,
    root: []const u8,
    configured_root: []const u8,
    home: []const u8,

    fn canonical(self: Scan, file: []const u8) ScanError!?[:0]u8 {
        return Dir.realPathFileAbsoluteAlloc(self.io, file, self.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return null,
        };
    }

    fn readText(self: Scan, candidate: []const u8, identities: ?*const Identities) !?Config {
        if (identities) |keys| if (keys.paths.contains(candidate)) return null;
        const resolved = (try self.canonical(candidate)) orelse return null;
        _ = relativeInside(self.root, resolved) orelse return null;
        const stat = statPath(resolved) orelse return null;
        if (stat.size > 3 * max_chars) return null;
        if (identities) |keys| if (keys.contains(resolved, stat.id)) return null;
        const fd = std.c.open(resolved, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true });
        if (fd < 0) return null;
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(self.io);
        const opened = statOpened(fd) orelse return null;
        if (!std.meta.eql(stat.id, opened.id)) return null;
        var actual: [Dir.max_path_bytes]u8 = undefined;
        const actual_len = file.realPath(self.io, &actual) catch return null;
        _ = relativeInside(self.root, actual[0..actual_len]) orelse return null;
        if (identities) |keys| if (keys.contains(actual[0..actual_len], opened.id)) return null;
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        const bytes = reader.interface.allocRemaining(self.arena, .limited(3 * max_chars + 1)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        const len = parity.utf16Len(bytes) catch return null;
        if (len > max_chars) return null;
        return .{ .source = .{ .path = resolved, .id = opened.id }, .text = bytes };
    }

    fn remember(self: Scan, identities: *Identities, candidate: []const u8) ScanError!void {
        try identities.paths.put(self.arena, try path.resolve(self.arena, &.{candidate}), {});
        const resolved = (try self.canonical(candidate)) orelse return;
        try identities.paths.put(self.arena, resolved, {});
        if (statPath(resolved)) |stat| try identities.files.put(self.arena, stat.id, {});
    }

    fn collectIdentities(self: Scan, text: []const u8, identities: *Identities) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const entry = splitLine(line) orelse continue;
            if (!std.ascii.eqlIgnoreCase(entry.key, "identityfile")) continue;
            const key = entry.value;
            if (eq(u8, key, "none") or std.mem.findScalar(u8, key, 0) != null) continue;
            if (std.mem.startsWith(u8, key, "~/")) {
                try self.remember(identities, try path.join(self.arena, &.{ self.home, key[2..] }));
            } else if (path.isAbsolute(key)) {
                try self.remember(identities, key);
            } else {
                const cwd = std.process.currentPathAlloc(self.io, self.arena) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => null,
                };
                if (cwd) |current| try self.remember(identities, try path.join(self.arena, &.{ current, key }));
                try self.remember(identities, try path.join(self.arena, &.{ self.home, key }));
                try self.remember(identities, try path.join(self.arena, &.{ self.root, key }));
            }
        }
    }

    fn inRoot(self: Scan, candidate: []const u8) ScanError!?[]const u8 {
        const resolved = (try self.canonical(candidate)) orelse return null;
        if (!eq(u8, resolved, self.root)) _ = relativeInside(self.root, resolved) orelse return null;
        return resolved;
    }

    fn expandPath(self: Scan, pattern: []const u8, files: *std.ArrayList([]const u8)) ScanError!void {
        const relative = if (path.isAbsolute(pattern))
            relativeInside(self.configured_root, pattern) orelse relativeInside(self.root, pattern) orelse return
        else
            pattern;
        const absolute = try path.resolve(self.arena, &.{ self.root, relative });
        const suffix = relativeInside(self.root, absolute) orelse return;
        try self.walk(self.root, suffix, files);
    }

    fn fileMatch(self: Scan, file: []const u8, files: *std.ArrayList([]const u8)) ScanError!void {
        const stat = Dir.cwd().statFile(self.io, file, .{ .follow_symlinks = false }) catch return;
        if (stat.kind != .file) return;
        for (files.items) |seen| if (eq(u8, seen, file)) return;
        try files.append(self.arena, file);
    }

    fn walk(self: Scan, dir: []const u8, pattern: []const u8, files: *std.ArrayList([]const u8)) ScanError!void {
        const split = std.mem.indexOfScalar(u8, pattern, '/') orelse pattern.len;
        const head = pattern[0..split];
        const tail = if (split < pattern.len) pattern[split + 1 ..] else "";
        if (std.mem.findAny(u8, head, "*?[\\") == null) {
            const candidate = try path.join(self.arena, &.{ dir, head });
            if (tail.len == 0) return self.fileMatch(candidate, files);
            if ((try self.inRoot(candidate)) != null) try self.walk(candidate, tail, files);
            return;
        }
        const recursive = eq(u8, head, "**");
        if (recursive and tail.len != 0) try self.walk(dir, tail, files);
        const canonical_dir = (try self.inRoot(dir)) orelse return;
        const handle = Dir.openDirAbsolute(self.io, canonical_dir, .{ .iterate = true, .follow_symlinks = false }) catch return;
        defer handle.close(self.io);
        const matcher = try self.arena.dupeSentinel(u8, head, 0);
        var it = handle.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.name[0] == '.' and head[0] != '.') continue;
            const candidate = try path.join(self.arena, &.{ dir, entry.name });
            if (recursive and entry.kind == .directory) try self.walk(candidate, pattern, files);
            const name = try self.arena.dupeSentinel(u8, entry.name, 0);
            if (fnmatch(matcher, name, 0) != 0) continue;
            if (tail.len == 0) {
                try self.fileMatch(candidate, files);
            } else if (!recursive and entry.kind == .directory) {
                try self.walk(candidate, tail, files);
            }
        }
    }

    fn expand(self: Scan, pattern: []const u8, files: *std.ArrayList([]const u8), depth: u8) ScanError!void {
        if (depth == 16 or std.mem.findScalar(u8, pattern, 0) != null) return;
        const open = std.mem.indexOfScalar(u8, pattern, '{') orelse return self.expandPath(pattern, files);
        const end = std.mem.indexOfScalarPos(u8, pattern, open + 1, '}') orelse return self.expandPath(pattern, files);
        const contents = pattern[open + 1 .. end];
        if (std.mem.findScalar(u8, contents, ',') == null) return self.expandPath(pattern, files);
        var options = std.mem.splitScalar(u8, contents, ',');
        while (options.next()) |option| {
            const expanded = try std.mem.concat(self.arena, u8, &.{ pattern[0..open], option, pattern[end + 1 ..] });
            try self.expand(expanded, files, depth + 1);
        }
    }

    fn include(self: Scan, value: []const u8, hosts: *std.ArrayList(Host), identities: *Identities) anyerror!void {
        var patterns = std.mem.tokenizeAny(u8, value, whitespace);
        while (patterns.next()) |arg| {
            const pattern = if (std.mem.startsWith(u8, arg, "~/")) arg[2..] else arg;
            var files: std.ArrayList([]const u8) = .empty;
            try self.expand(pattern, &files, 0);
            std.mem.sortUnstable([]const u8, files.items, {}, orderedPath);
            for (files.items) |file| {
                const config = (try self.readText(file, identities)) orelse continue;
                try self.collectIdentities(config.text, identities);
                try self.parse(config.text, hosts, null, config.source);
            }
        }
    }

    fn parse(self: Scan, text: []const u8, hosts: *std.ArrayList(Host), includes: ?*Identities, source: ?ConfigSource) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var start: usize = 0;
        var end: usize = 0;
        while (lines.next()) |line| {
            const entry = splitLine(line) orelse continue;
            if (std.ascii.eqlIgnoreCase(entry.key, "host")) {
                start = hosts.items.len;
                var names = std.mem.tokenizeAny(u8, entry.value, whitespace);
                while (names.next()) |name| {
                    if (std.mem.findAny(u8, name, "*?!") == null)
                        try hosts.append(self.arena, .{ .name = name, .address = name, .source = source });
                }
                end = hosts.items.len;
            } else if (std.ascii.eqlIgnoreCase(entry.key, "match")) {
                start = end;
            } else if (std.ascii.eqlIgnoreCase(entry.key, "include")) {
                if (includes) |identities| try self.include(entry.value, hosts, identities);
            } else {
                for (hosts.items[start..end]) |*host| host.apply(entry.key, entry.value);
            }
        }
    }
};

pub fn discover(arena: Allocator, io: Io, home: []const u8) ![]Host {
    if (!path.isAbsolute(home)) return &.{};
    const configured_root = try path.resolve(arena, &.{ home, ".ssh" });
    const root = Dir.realPathFileAbsoluteAlloc(io, configured_root, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return &.{},
    };
    const self: Scan = .{ .arena = arena, .io = io, .root = root, .configured_root = configured_root, .home = home };
    const config = try path.join(arena, &.{ root, "config" });
    var hosts: std.ArrayList(Host) = .empty;
    const primary = (try self.readText(config, null)) orelse return &.{};
    var identities: Identities = .{};
    try self.collectIdentities(primary.text, &identities);
    try self.parse(primary.text, &hosts, &identities, null);
    var count: usize = 0;
    for (hosts.items) |host| {
        if (host.source) |source| if (identities.contains(source.path, source.id)) continue;
        hosts.items[count] = host;
        count += 1;
    }
    return hosts.items[0..count];
}
