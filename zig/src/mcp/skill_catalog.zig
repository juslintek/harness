const std = @import("std");

pub const max_entries = 256;
pub const max_header_bytes = 8192;
pub const max_body_bytes = 32768;
pub const read_skill_bytes = max_header_bytes + max_body_bytes + 1;
pub const operational_error = "Unable to read the installed skill catalog";

fn pathFailure(err: anyerror) error{ OutOfMemory, CatalogUnavailable }!void {
    switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => {},
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CatalogUnavailable,
    }
}

pub fn validSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 64 or slug[0] == '-' or slug[slug.len - 1] == '-') return false;
    var hyphen = false;
    for (slug) |byte| {
        if (byte == '-') {
            if (hyphen) return false;
            hyphen = true;
        } else {
            if (!(byte >= 'a' and byte <= 'z') and !(byte >= '0' and byte <= '9')) return false;
            hyphen = false;
        }
    }
    return true;
}

pub const Catalog = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    directory: std.Io.Dir,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, home: []const u8) !?Catalog {
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(io, home, allocator) catch |err| {
            try pathFailure(err);
            return null;
        };
        defer allocator.free(canonical);
        const root = try std.fs.path.join(allocator, &.{ canonical, "skills" });
        var retained = false;
        defer if (!retained) allocator.free(root);
        const stat = std.Io.Dir.cwd().statFile(io, root, .{ .follow_symlinks = false }) catch |err| {
            try pathFailure(err);
            return null;
        };
        if (stat.kind != .directory) {
            return null;
        }
        const directory = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            try pathFailure(err);
            return null;
        };
        retained = true;
        return .{ .allocator = allocator, .io = io, .root = root, .directory = directory };
    }

    pub fn deinit(self: Catalog) void {
        self.directory.close(self.io);
        self.allocator.free(self.root);
    }

    pub fn iterator(self: Catalog) Scanner {
        return .{ .iterator = self.directory.iterate(), .io = self.io };
    }

    pub fn readPrefix(self: Catalog, slug: []const u8, max_bytes: usize) !?[]u8 {
        if (!validSlug(slug)) return null;
        const path = try std.fs.path.join(self.allocator, &.{ self.root, slug });
        defer self.allocator.free(path);
        if (!try self.canonicalDirectory(path)) return null;
        const directory = std.Io.Dir.openDirAbsolute(self.io, path, .{ .follow_symlinks = false }) catch |err| {
            try pathFailure(err);
            return null;
        };
        defer directory.close(self.io);
        const stat = directory.statFile(self.io, "SKILL.md", .{ .follow_symlinks = false }) catch |err| {
            try pathFailure(err);
            return null;
        };
        if (stat.kind != .file) return null;
        const fd = std.posix.openat(directory.handle, "SKILL.md", .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err| {
            try pathFailure(err);
            return null;
        };
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(self.io);
        const opened = file.stat(self.io) catch return error.CatalogUnavailable;
        if (opened.kind != .file or !try self.canonicalDirectory(path)) return null;
        const buffer = try self.allocator.alloc(u8, max_bytes);
        defer self.allocator.free(buffer);
        const count = file.readPositional(self.io, &.{buffer}, 0) catch return error.CatalogUnavailable;
        return try self.allocator.dupe(u8, buffer[0..count]);
    }

    fn canonicalDirectory(self: Catalog, path: []const u8) !bool {
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.allocator) catch |err| {
            try pathFailure(err);
            return false;
        };
        defer self.allocator.free(canonical);
        if (!std.mem.eql(u8, canonical, path)) return false;
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| {
            try pathFailure(err);
            return false;
        };
        return stat.kind == .directory;
    }
};

pub const Scanner = struct {
    iterator: std.Io.Dir.Iterator,
    io: std.Io,
    scanned: usize = 0,

    pub fn next(self: *Scanner) !?[]const u8 {
        while (self.scanned < max_entries) {
            const entry = (self.iterator.next(self.io) catch return error.CatalogUnavailable) orelse return null;
            self.scanned += 1;
            if (entry.kind == .directory and validSlug(entry.name)) return entry.name;
        }
        return null;
    }
};

pub const Header = struct {
    yaml: []const u8,
    body_start: usize,
};

fn delimiterEnd(bytes: []const u8, offset: usize, eof: bool) ?usize {
    if (!std.mem.startsWith(u8, bytes[offset..], "---")) return null;
    var end = offset + 3;
    while (end < bytes.len and (bytes[end] == ' ' or bytes[end] == '\t')) : (end += 1) {}
    if (end == bytes.len) return if (eof) end else null;
    if (bytes[end] == '\r') end += 1;
    if (end < bytes.len and bytes[end] == '\n') return end + 1;
    return null;
}

pub fn parseHeader(prefix: []const u8) ?Header {
    const bytes = prefix[0..@min(prefix.len, max_header_bytes)];
    const start: usize = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0;
    const header_start = delimiterEnd(bytes, start, false) orelse return null;
    var offset = header_start;
    while (offset < bytes.len) : (offset += 1) {
        if (offset != header_start and bytes[offset - 1] != '\n' and bytes[offset - 1] != '\r') continue;
        if (delimiterEnd(bytes, offset, true)) |end| return .{ .yaml = bytes[header_start..offset], .body_start = end };
    }
    return null;
}

pub fn decodeBody(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    const truncated = body.len > max_body_bytes;
    const bytes = body[0..@min(body.len, max_body_bytes)];
    var decoded: std.ArrayList(u8) = .empty;
    errdefer decoded.deinit(allocator);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const lead = bytes[offset];
        if (lead < 0x80) {
            try decoded.append(allocator, lead);
            offset += 1;
            continue;
        }
        const length: usize = if (lead >= 0xc2 and lead <= 0xdf) 2 else if (lead >= 0xe0 and lead <= 0xef) 3 else if (lead >= 0xf0 and lead <= 0xf4) 4 else 0;
        if (length == 0) {
            try decoded.appendSlice(allocator, "\xef\xbf\xbd");
            offset += 1;
            continue;
        }
        var consumed: usize = 1;
        while (consumed < length and offset + consumed < bytes.len) : (consumed += 1) {
            const next = bytes[offset + consumed];
            const lower: u8 = if (consumed == 1 and lead == 0xe0) 0xa0 else if (consumed == 1 and lead == 0xf0) 0x90 else 0x80;
            const upper: u8 = if (consumed == 1 and lead == 0xed) 0x9f else if (consumed == 1 and lead == 0xf4) 0x8f else 0xbf;
            if (next < lower or next > upper) break;
        }
        if (consumed == length) {
            try decoded.appendSlice(allocator, bytes[offset .. offset + length]);
        } else if (offset + consumed == bytes.len and truncated) {
            break;
        } else {
            try decoded.appendSlice(allocator, "\xef\xbf\xbd");
        }
        offset += consumed;
    }
    if (truncated) try decoded.appendSlice(allocator, "\n[Skill body truncated]");
    return decoded.toOwnedSlice(allocator);
}
