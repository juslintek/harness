const std = @import("std");
const catalog = @import("skill_catalog.zig");
const testing = std.testing;

fn expectBody(bytes: []const u8, expected: []const u8) !void {
    const decoded = try catalog.decodeBody(testing.allocator, bytes);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings(expected, decoded);
}

test "skill catalog: exact header bytes BOM CRLF and delimiters" {
    const source = "\xef\xbb\xbf--- \t\r\nname: native\r\n---\t \r\n\xef\xbb\xbfbody";
    const header = catalog.parseHeader(source).?;
    try testing.expectEqualStrings("name: native\r\n", header.yaml);
    try testing.expectEqualStrings("\xef\xbb\xbfbody", source[header.body_start..]);
    try testing.expect(catalog.parseHeader("prefix\n---\nx\n---\n") == null);
    try testing.expect(catalog.parseHeader("---") == null);
    try testing.expect(catalog.parseHeader("---\nx\n---x\n") == null);
    try testing.expectEqualStrings("x\r", catalog.parseHeader("---\nx\r---").?.yaml);
    var boundary: [catalog.max_header_bytes + 1]u8 = @splat('x');
    @memcpy(boundary[0..4], "---\n");
    @memcpy(boundary[8188..8192], "\n---");
    boundary[8192] = 'x';
    try testing.expectEqual(@as(usize, 8192), catalog.parseHeader(&boundary).?.body_start);
    boundary[8188] = 'x';
    try testing.expect(catalog.parseHeader(&boundary) == null);
}

test "skill catalog: UTF8 replacement BOM and streaming truncation" {
    try expectBody("\xef\xbb\xbfbody\r\n", "\xef\xbb\xbfbody\r\n");
    try expectBody("\xe1\x80A\xff\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80", "�A�������" ++ "���");
    try expectBody("\xe1\x80", "�");
    var bytes: [catalog.max_body_bytes + 1]u8 = @splat('a');
    @memcpy(bytes[32766..32769], "\xe2\x82\xac");
    const decoded = try catalog.decodeBody(testing.allocator, &bytes);
    defer testing.allocator.free(decoded);
    try testing.expectEqual(@as(usize, 32766 + "\n[Skill body truncated]".len), decoded.len);
    try testing.expect(std.mem.endsWith(u8, decoded, "\n[Skill body truncated]"));
    bytes[32766] = 0xff;
    bytes[32767] = 'z';
    const invalid = try catalog.decodeBody(testing.allocator, &bytes);
    defer testing.allocator.free(invalid);
    try testing.expect(std.mem.endsWith(u8, invalid, "�z\n[Skill body truncated]"));
}

fn allocationCodec(allocator: std.mem.Allocator) !void {
    const decoded = try catalog.decodeBody(allocator, "\xe1\x80A\xff\xef\xbb\xbf");
    defer allocator.free(decoded);
}

test "skill catalog: decoder allocation failures release buffers" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationCodec, .{});
}

fn writeSkill(directory: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    try directory.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
}

test "skill catalog: real filesystem bounded reads and escaped paths" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = testing.io;
    try temporary.dir.createDirPath(io, "skills/native");
    try temporary.dir.createDirPath(io, "outside");
    try writeSkill(temporary.dir, "skills/native/SKILL.md", "---\nname: native\n---\nbody");
    try writeSkill(temporary.dir, "outside/SKILL.md", "secret");
    try temporary.dir.symLink(io, "../outside", "skills/escape", .{ .is_directory = true });
    try temporary.dir.createDirPath(io, "skills/file-link");
    try temporary.dir.symLink(io, "../../outside/SKILL.md", "skills/file-link/SKILL.md", .{});
    try temporary.dir.createDirPath(io, "skills/nonregular/SKILL.md");
    const home = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const installed = (try catalog.Catalog.init(testing.allocator, io, home)).?;
    defer installed.deinit();
    const prefix = (try installed.readPrefix("native", 4)).?;
    defer testing.allocator.free(prefix);
    try testing.expectEqualStrings("---\n", prefix);
    for ([_][]const u8{ "../outside", "", "UPPER", "double--dash", "escape", "file-link", "nonregular", "missing" }) |slug| {
        try testing.expect((try installed.readPrefix(slug, 8192)) == null);
    }
    try temporary.dir.symLink(io, ".", "home-link", .{ .is_directory = true });
    const alias = try std.fs.path.join(testing.allocator, &.{ home, "home-link" });
    defer testing.allocator.free(alias);
    const aliased = (try catalog.Catalog.init(testing.allocator, io, alias)).?;
    defer aliased.deinit();
    try testing.expectEqualStrings(installed.root, aliased.root);
}

test "skill catalog: missing homes root symlink and non-directory are absent" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = testing.io;
    const home = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(home);
    try testing.expect((try catalog.Catalog.init(testing.allocator, io, home)) == null);
    try temporary.dir.createDir(io, "outside", .default_dir);
    try temporary.dir.symLink(io, "outside", "skills", .{ .is_directory = true });
    try testing.expect((try catalog.Catalog.init(testing.allocator, io, home)) == null);
    try temporary.dir.deleteFile(io, "skills");
    try writeSkill(temporary.dir, "skills", "not-directory");
    try testing.expect((try catalog.Catalog.init(testing.allocator, io, home)) == null);
    try testing.expect((try catalog.Catalog.init(testing.allocator, io, "/harness-skill-catalog-missing-fixture")) == null);
}

test "skill catalog: scan cap counts invalid and non-directory entries" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = testing.io;
    try temporary.dir.createDir(io, "skills", .default_dir);
    for (0..300) |index| {
        var name: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "skills/INVALID-{d}", .{index});
        try writeSkill(temporary.dir, path, "");
    }
    const home = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const installed = (try catalog.Catalog.init(testing.allocator, io, home)).?;
    defer installed.deinit();
    var scanner = installed.iterator();
    try testing.expect((try scanner.next()) == null);
    try testing.expectEqual(@as(usize, 256), scanner.scanned);
    try testing.expect((try scanner.next()) == null);
}

fn allocationRead(allocator: std.mem.Allocator, home: []const u8) !void {
    const installed = (try catalog.Catalog.init(allocator, testing.io, home)).?;
    defer installed.deinit();
    const prefix = (try installed.readPrefix("native", 8192)).?;
    defer allocator.free(prefix);
}

test "skill catalog: real filesystem allocation failures release paths and descriptors" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(testing.io, "skills/native");
    try writeSkill(temporary.dir, "skills/native/SKILL.md", "---\nname: native\n---\nbody");
    const home = try temporary.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    try testing.checkAllAllocationFailures(testing.allocator, allocationRead, .{home});
}

fn nextRandom(state: *u32) u32 {
    state.* ^= state.* << 13;
    state.* ^= state.* >> 17;
    state.* ^= state.* << 5;
    return state.*;
}

fn hashDecoded(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(bytes.len), .little);
    hash.update(&length);
    hash.update(bytes);
}

fn expectDigest(hash: *std.crypto.hash.sha2.Sha256, expected: []const u8) !void {
    var actual: [32]u8 = undefined;
    hash.final(&actual);
    var digest: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&digest, expected);
    try testing.expectEqualSlices(u8, &digest, &actual);
}

test "skill catalog: exhaustive byte pairs and randomized UTF8 match Bun 1.4.4 oracle" {
    var state: u32 = 0x385ac29f;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (0..256) |first| for (0..256) |second| {
        const decoded = try catalog.decodeBody(testing.allocator, &.{ @intCast(first), @intCast(second) });
        defer testing.allocator.free(decoded);
        hashDecoded(&hash, decoded);
    };
    for (0..100000) |_| {
        var bytes: [8]u8 = undefined;
        const length = 1 + nextRandom(&state) % 8;
        for (bytes[0..length]) |*byte| byte.* = @intCast(nextRandom(&state) % 256);
        const decoded = try catalog.decodeBody(testing.allocator, bytes[0..length]);
        defer testing.allocator.free(decoded);
        hashDecoded(&hash, decoded);
    }
    try expectDigest(&hash, "c40ee8f20a3ddc5c1de38111e34bde42fc39c27a8b1f3bd1d4f7ced3af884257");
    var streaming = std.crypto.hash.sha2.Sha256.init(.{});
    var body: [catalog.max_body_bytes + 1]u8 = @splat('a');
    for (0..10000) |_| {
        for (body[catalog.max_body_bytes - 8 .. catalog.max_body_bytes]) |*byte| byte.* = @intCast(nextRandom(&state) % 256);
        const decoded = try catalog.decodeBody(testing.allocator, &body);
        defer testing.allocator.free(decoded);
        hashDecoded(&streaming, decoded[catalog.max_body_bytes - 8 .. decoded.len - "\n[Skill body truncated]".len]);
    }
    try expectDigest(&streaming, "5d5b75bc47c992c130cdeecc2af775bba7dd9c0603dead70aa7893e7a399736c");
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "skill catalog: FIFO and symlink loops are absent without blocking" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = testing.io;
    try temporary.dir.createDirPath(io, "skills/pipe");
    const home = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const fifo = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/skills/pipe/SKILL.md", .{home}, 0);
    defer testing.allocator.free(fifo);
    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo, 0o600));
    try temporary.dir.symLink(io, "loop", "skills/loop", .{ .is_directory = true });
    const installed = (try catalog.Catalog.init(testing.allocator, io, home)).?;
    defer installed.deinit();
    try testing.expect((try installed.readPrefix("pipe", 8192)) == null);
    try testing.expect((try installed.readPrefix("loop", 8192)) == null);
}

test "skill catalog: permission failures are operational errors" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = testing.io;
    try temporary.dir.createDirPath(io, "skills/native");
    try writeSkill(temporary.dir, "skills/native/SKILL.md", "body");
    const home = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const installed = (try catalog.Catalog.init(testing.allocator, io, home)).?;
    defer installed.deinit();
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/skills/native/SKILL.md", .{home}, 0);
    defer testing.allocator.free(path);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(path, 0));
    defer testing.expectEqual(@as(c_int, 0), std.c.chmod(path, 0o600)) catch @panic("fixture permissions restore failed");
    try testing.expectError(error.CatalogUnavailable, installed.readPrefix("native", 8192));
}

test "skill catalog: randomized header byte grammar matches Bun regex oracle" {
    var state: u32 = 0x5bea932c;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    const fragments = [_][]const u8{ "---", "\n", "\r", " ", "\t", "name: native", "\xef\xbb\xbf", "x", "" };
    for (0..100000) |_| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(testing.allocator);
        try source.appendSlice(testing.allocator, fragments[nextRandom(&state) % fragments.len]);
        const count = nextRandom(&state) % 12;
        for (0..count) |_| try source.appendSlice(testing.allocator, fragments[nextRandom(&state) % fragments.len]);
        const header = catalog.parseHeader(source.items);
        var offset: [4]u8 = undefined;
        std.mem.writeInt(u32, &offset, if (header) |parsed| @intCast(parsed.body_start) else 0xffffffff, .little);
        hash.update(&offset);
        if (header) |parsed| hash.update(parsed.yaml);
    }
    try expectDigest(&hash, "1f5ea1f709d079f868187bbdd7efedfb283410868c808c8ef9b46d6fdd33aacf");
}

fn descriptorCount() !usize {
    const path = if (@import("builtin").os.tag == .linux) "/proc/self/fd" else "/dev/fd";
    const directory = try std.Io.Dir.openDirAbsolute(testing.io, path, .{ .iterate = true });
    defer directory.close(testing.io);
    var iterator = directory.iterate();
    var count: usize = 0;
    while (try iterator.next(testing.io)) |_| count += 1;
    return count;
}

test "skill catalog: descriptor count stable through allocation failure and repeated reads" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(testing.io, "skills/native");
    try writeSkill(temporary.dir, "skills/native/SKILL.md", "---\nname: native\n---\nbody");
    const home = try temporary.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const before = try descriptorCount();
    try testing.checkAllAllocationFailures(testing.allocator, allocationRead, .{home});
    for (0..512) |_| try allocationRead(testing.allocator, home);
    try testing.expectEqual(before, try descriptorCount());
}

test "skill catalog: scanner yields valid directory slugs in native order" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = testing.io;
    try temporary.dir.createDirPath(io, "skills/native");
    try temporary.dir.createDirPath(io, "skills/INVALID");
    try temporary.dir.createDirPath(io, "skills/second-skill");
    try writeSkill(temporary.dir, "skills/file", "");
    const home = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const installed = (try catalog.Catalog.init(testing.allocator, io, home)).?;
    defer installed.deinit();
    var scanner = installed.iterator();
    var found_native = false;
    var found_second = false;
    while (try scanner.next()) |slug| {
        if (std.mem.eql(u8, slug, "native")) {
            try testing.expect(!found_native);
            found_native = true;
        } else {
            try testing.expectEqualStrings("second-skill", slug);
            try testing.expect(!found_second);
            found_second = true;
        }
    }
    try testing.expect(found_native and found_second);
    try testing.expectEqual(@as(usize, 4), scanner.scanned);
    var long_slug: [65]u8 = @splat('a');
    try testing.expect(!catalog.validSlug(&long_slug));
    try testing.expect(catalog.validSlug(long_slug[0..64]));
    for ([_][]const u8{ "-a", "a-", "a--b", "a_b", "a.b", "é", "a/b", "a\x00b" }) |slug| try testing.expect(!catalog.validSlug(slug));
}
