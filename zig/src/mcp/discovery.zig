const std = @import("std");
const Allocator = std.mem.Allocator;
const catalog = @import("skill_catalog.zig");
const yaml = @import("skill_yaml.zig");
const text = @import("discovery_text.zig");
const tools = @import("tools.zig");
const discovery = @import("discovery_tools.zig");
const parity = @import("../parity.zig");
const Result = tools.Result;
const Skill = struct { name: []const u8, description: []const u8 };
const Match = struct { skill: Skill, score: usize };

pub fn metadata(arena: Allocator) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, @embedFile("discovery_catalog.json"), .{});
}

fn failure(message: []const u8) Result {
    return .{ .is_error = true, .text = message };
}

fn json(arena: Allocator, value: anytype) !Result {
    return .{ .text = try std.json.Stringify.valueAlloc(arena, value, .{}) };
}

fn first(_: void, a: Match, b: Match) bool {
    if (a.score != b.score) return a.score > b.score;
    return text.compareNames(a.skill.name, b.skill.name) == .lt;
}

fn skills(arena: Allocator, io: std.Io, home: []const u8, value: []const u8, search: bool) !Result {
    const missing = if (search) Result{ .text = "[]" } else failure("Skill not found");
    const directory = try catalog.Catalog.init(arena, io, home) orelse return missing;
    defer directory.deinit();
    if (!search) {
        const bytes = try directory.readPrefix(value, catalog.read_skill_bytes) orelse return missing;
        const header = catalog.parseHeader(bytes) orelse return missing;
        _ = try yaml.parse(arena, header.yaml, value) orelse return missing;
        return .{ .text = try catalog.decodeBody(arena, bytes[header.body_start..]) };
    }
    const terms = try text.uniqueTerms(arena, value);
    if (terms.values.len == 0) return missing;
    var scanner = directory.iterator();
    var matches: std.ArrayList(Match) = .empty;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    while (try scanner.next()) |slug| {
        defer _ = scratch.reset(.retain_capacity);
        const tmp = scratch.allocator();
        var reader = directory;
        reader.allocator = tmp;
        const bytes = try reader.readPrefix(slug, catalog.max_header_bytes) orelse continue;
        const header = catalog.parseHeader(bytes) orelse continue;
        const skill = try yaml.parse(tmp, header.yaml, slug) orelse continue;
        const keywords = try std.mem.join(tmp, " ", skill.keywords);
        const searchable = try text.lower(tmp, try std.mem.join(tmp, " ", &.{ skill.description, keywords }));
        var score: usize = 0;
        for (terms.values) |term| {
            score += if (std.mem.find(u8, slug, term) != null) @as(usize, 2) else @intFromBool(std.mem.find(u8, searchable, term) != null);
        }
        if (score > 0) try matches.append(arena, .{ .skill = .{ .name = try arena.dupe(u8, slug), .description = try arena.dupe(u8, skill.description) }, .score = score });
    }
    std.mem.sort(Match, matches.items, {}, first);
    var selected: [10]Skill = undefined;
    const count = @min(selected.len, matches.items.len);
    for (selected[0..count], matches.items[0..count]) |*dest, match| dest.* = match.skill;
    return json(arena, selected[0..count]);
}

pub fn call(env: @import("server.zig").Env, name: []const u8, args: ?std.json.Value, comptime delegate: anytype) !Result {
    const arena = env.arena;
    const search = std.mem.eql(u8, name, "search_skills");
    if (!search and !std.mem.eql(u8, name, "read_skill")) {
        const names = try tools.visibleNames(arena, env.app, env.identity);
        const prepared = try discovery.prepare(arena, name, args, names) orelse
            return failure(try std.fmt.allocPrint(arena, "MCP error -32602: Tool {s} not found", .{name}));
        return switch (prepared) {
            .reply => |reply| reply,
            .call => |invocation| delegate(env, invocation.name, invocation.arguments),
        };
    }
    const key: []const u8 = if (search) "query" else "name";
    const field = if (args) |object| object.object.get(key) else null;
    if (field == null or field.? != .string) return tools.invalidArguments(arena, name, try std.fmt.allocPrint(arena, "Invalid input: expected string, received {s}", .{tools.jsKind(field)}), key);
    const value = if (search) parity.jsTrim(field.?.string) else field.?.string;
    if (search and value.len == 0) return tools.invalidArguments(arena, name, "Too small: expected string to have >=1 characters", key);
    if (search and try parity.codePoints(value) > 256) return tools.invalidArguments(arena, name, "Too big: expected string to have <=256 characters", key);
    if (!search and !catalog.validSlug(value)) return tools.invalidArguments(arena, name, "Invalid skill name", key);
    return skills(arena, env.app.io, env.home orelse return failure(catalog.operational_error), value, search) catch return failure(catalog.operational_error);
}
