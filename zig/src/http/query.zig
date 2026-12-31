const std = @import("std");
const middleware = @import("../auth/middleware.zig");
const Allocator = std.mem.Allocator;

pub fn first(arena: Allocator, raw: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    return select(arena, raw, name, false);
}

pub fn only(arena: Allocator, raw: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    return select(arena, raw, name, true);
}

fn select(arena: Allocator, raw: []const u8, name: []const u8, comptime unique: bool) Allocator.Error!?[]const u8 {
    var pairs = std.mem.splitScalar(u8, raw, '&');
    var match: ?[]const u8 = null;
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=');
        const key = try decodeComponent(arena, pair[0 .. eq orelse pair.len]);
        if (key.len == 0 or !std.mem.eql(u8, key, name)) continue;
        if (match != null) return null;
        match = if (eq) |at| try decodeComponent(arena, pair[at + 1 ..]) else "";
        if (!unique) return match;
    }
    return match;
}

fn decodeComponent(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const spaced = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    return middleware.percentDecode(arena, spaced);
}
