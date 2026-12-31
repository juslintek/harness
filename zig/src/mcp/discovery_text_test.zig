const std = @import("std");
const text = @import("discovery_text.zig");
const data = @import("discovery_text_data.zig");

fn expectDigest(expected: []const u8, hash: *std.crypto.hash.sha2.Sha256) !void {
    var actual: [32]u8 = undefined;
    hash.final(&actual);
    var decoded: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&decoded, expected);
    try std.testing.expectEqualSlices(u8, &decoded, &actual);
}

test "discovery text: all Unicode scalars and final sigma contexts match Bun" {
    var scalar_hash = std.crypto.hash.sha2.Sha256.init(.{});
    var sigma_hash = std.crypto.hash.sha2.Sha256.init(.{});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cp: u21 = 0;
    while (cp <= 0x10ffff) : (cp += 1) {
        if (cp >= 0xd800 and cp <= 0xdfff) continue;
        var bytes: [4]u8 = undefined;
        const count = try std.unicode.utf8Encode(cp, &bytes);
        const character = bytes[0..count];
        const gpa = arena.allocator();
        const lowered = try text.lower(gpa, character);
        scalar_hash.update(lowered);
        scalar_hash.update(&.{ @intFromBool(text.hasProperty(cp, &data.word)), @intFromBool(text.hasProperty(cp, &data.cased)), @intFromBool(text.hasProperty(cp, &data.ignorable)) });
        const contexts = [_][]const u8{
            try std.mem.concat(gpa, u8, &.{ "A", character, "Σ" }),
            try std.mem.concat(gpa, u8, &.{ "AΣ", character }),
            try std.mem.concat(gpa, u8, &.{ character, "ΣA" }),
            try std.mem.concat(gpa, u8, &.{ "AΣ", character, "A" }),
        };
        for (contexts) |context| {
            sigma_hash.update(try text.lower(gpa, context));
            sigma_hash.update(&.{0xff});
        }
        _ = arena.reset(.retain_capacity);
    }
    try expectDigest(data.scalar_digest, &scalar_hash);
    try expectDigest(data.sigma_digest, &sigma_hash);
}

test "discovery text: whole strings and unique terms match Bun" {
    for (data.samples) |sample| {
        const lowered = try text.lower(std.testing.allocator, sample.input);
        defer std.testing.allocator.free(lowered);
        try std.testing.expectEqualStrings(sample.lower, lowered);
        const terms = try text.uniqueTerms(std.testing.allocator, sample.input);
        defer terms.deinit(std.testing.allocator);
        try std.testing.expectEqual(sample.terms.len, terms.values.len);
        for (sample.terms, terms.values) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
    try std.testing.expectError(error.InvalidUtf8, text.lower(std.testing.allocator, "\xff"));
    try std.testing.expectError(error.InvalidUtf8, text.uniqueTerms(std.testing.allocator, "\xed\xa0\x80"));
}

test "discovery text: ASCII name ordering follows characterized locale" {
    const ordered = [_][]const u8{ "a", "a_", "a_0", "a_a", "a-", "a-0", "a-a", "a0", "aa" };
    for (ordered, 0..) |left, i| for (ordered, 0..) |right, j| {
        try std.testing.expectEqual(std.math.order(i, j), text.compareNames(left, right));
    };
}

fn nextRandom(state: *u32) u32 {
    state.* ^= state.* << 13;
    state.* ^= state.* >> 17;
    state.* ^= state.* << 5;
    return state.*;
}

fn hashComparison(hash: *std.crypto.hash.sha2.Sha256, left: []const u8, right: []const u8) void {
    hash.update(&.{switch (text.compareNames(left, right)) {
        .lt => 0,
        .eq => 1,
        .gt => 2,
    }});
}

test "discovery text: exhaustive short and randomized ASCII names match Bun collation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(gpa, "");
    for ("_-09az") |first| {
        try names.append(gpa, try gpa.dupe(u8, &.{first}));
        for ("_-09az") |second| {
            try names.append(gpa, try gpa.dupe(u8, &.{ first, second }));
            for ("_-09az") |third| try names.append(gpa, try gpa.dupe(u8, &.{ first, second, third }));
        }
    }
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (names.items) |left| for (names.items) |right| hashComparison(&hash, left, right);
    var state: u32 = 0x27fe5a12;
    const alphabet = "_-0123456789abcdefghijklmnopqrstuvwxyz";
    for (0..100000) |_| {
        var buffers: [2][64]u8 = undefined;
        var lengths: [2]usize = undefined;
        for (0..2) |part| {
            lengths[part] = 1 + nextRandom(&state) % 64;
            for (buffers[part][0..lengths[part]]) |*byte| byte.* = alphabet[nextRandom(&state) % alphabet.len];
        }
        hashComparison(&hash, buffers[0][0..lengths[0]], buffers[1][0..lengths[1]]);
    }
    try expectDigest(data.collation_digest, &hash);
}

fn allocationCase(gpa: std.mem.Allocator) !void {
    const lowered = try text.lower(gpa, "İ AΣ\u{301}A 𐐀");
    defer gpa.free(lowered);
    const terms = try text.uniqueTerms(gpa, "İ AΣ\u{301}A 𐐀 İ punctuation!");
    defer terms.deinit(gpa);
}

test "discovery text: allocation failures release owned buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}
