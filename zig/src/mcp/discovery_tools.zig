const std = @import("std");
const tools = @import("tools.zig");
const text = @import("discovery_text.zig");
const parity = @import("../parity.zig");

pub const Match = struct { name: []const u8, description: []const u8 };
const Scored = struct { tool: Match, score: usize };

fn exposed(name: []const u8, names: ?[]const []const u8) bool {
    if (tools.find(name) == null) return false;
    if (names) |selected| {
        for (selected) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
        return false;
    }
    return true;
}

fn precedes(_: void, left: Scored, right: Scored) bool {
    if (left.score != right.score) return left.score > right.score;
    return text.compareNames(left.tool.name, right.tool.name) == .lt;
}

fn requireComparable(name: []const u8) !void {
    if (name.len == 0) return error.InvalidDiscoveryToolName;
    for (name) |byte| switch (byte) {
        '_', '-', '0'...'9', 'a'...'z' => {},
        else => return error.InvalidDiscoveryToolName,
    };
}

pub fn search(arena: std.mem.Allocator, query: []const u8, names: ?[]const []const u8) ![]Match {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, tools.dump, .{});
    const terms = try text.uniqueTerms(arena, query);
    defer terms.deinit(arena);
    var matches: std.ArrayList(Scored) = .empty;
    defer matches.deinit(arena);
    for (parsed.array.items) |entry| {
        const name = entry.object.get("name").?.string;
        if (!exposed(name, names)) continue;
        try requireComparable(name);
        const description = if (entry.object.get("description")) |value| value.string else "";
        const label = try text.lower(arena, name);
        defer arena.free(label);
        const summary = try text.lower(arena, description);
        defer arena.free(summary);
        var score: usize = 0;
        for (terms.values) |term| {
            score += if (std.mem.find(u8, label, term) != null) @as(usize, 2) else @intFromBool(std.mem.find(u8, summary, term) != null);
        }
        if (score != 0) try matches.append(arena, .{ .tool = .{ .name = name, .description = description }, .score = score });
    }
    std.mem.sort(Scored, matches.items, {}, precedes);
    const selected = try arena.alloc(Match, @min(matches.items.len, 8));
    for (selected, matches.items[0..selected.len]) |*destination, match| destination.* = match.tool;
    return selected;
}

pub fn describe(arena: std.mem.Allocator, name: []const u8, names: ?[]const []const u8) !?std.json.Value {
    if (!exposed(name, names)) return null;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, tools.dump, .{});
    for (parsed.array.items) |entry| {
        if (!std.mem.eql(u8, entry.object.get("name").?.string, name)) continue;
        var schema: std.json.ObjectMap = .empty;
        inline for (.{ "name", "description", "inputSchema", "execution" }) |key| {
            if (entry.object.get(key)) |value| try schema.put(arena, key, value);
        }
        return .{ .object = schema };
    }
    return null;
}

pub const Invocation = struct { name: []const u8, arguments: std.json.Value };
pub const Prepared = union(enum) { reply: tools.Result, call: Invocation };

fn stringArg(
    arena: std.mem.Allocator,
    issues: *std.ArrayList([]const u8),
    args: std.json.ObjectMap,
    comptime field: []const u8,
    comptime maximum: ?usize,
    comptime trim: bool,
) !?[]const u8 {
    const value = args.get(field);
    if (value == null or value.? != .string) {
        try issues.append(arena, try std.fmt.allocPrint(arena, "Invalid input: expected string, received {s} at " ++ field, .{tools.jsKind(value)}));
        if (maximum != null and value != null and value.? == .array) {
            const length = value.?.array.items.len;
            if (length < 1) try issues.append(arena, "Too small: expected array to have >=1 items at " ++ field);
            if (length > maximum.?) try issues.append(arena, std.fmt.comptimePrint("Too big: expected array to have <={d} items at " ++ field, .{maximum.?}));
        }
        return null;
    }
    const argument = if (trim) parity.jsTrim(value.?.string) else value.?.string;
    if (maximum) |limit| {
        const length = try parity.codePoints(argument);
        if (length == 0) try issues.append(arena, "Too small: expected string to have >=1 characters at " ++ field);
        if (length > limit) try issues.append(arena, std.fmt.comptimePrint("Too big: expected string to have <={d} characters at " ++ field, .{limit}));
    }
    return argument;
}

fn unknown(arena: std.mem.Allocator, name: []const u8) !Prepared {
    return .{ .reply = .{ .is_error = true, .text = try std.fmt.allocPrint(arena, "Unknown Harness tool: {s}", .{name}) } };
}

fn parseArguments(arena: std.mem.Allocator, encoded: []const u8) !std.json.Value {
    if (@import("server.zig").nestingDepth(encoded) > @import("server.zig").max_json_depth) return error.InvalidArgumentsObject;
    const normalized = try parity.normalizeJsonSurrogates(arena, encoded);
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, .{ .duplicate_field_behavior = .use_last, .parse_numbers = false });
    var pending: std.ArrayList(*std.json.Value) = .empty;
    defer pending.deinit(arena);
    try pending.append(arena, &parsed);
    while (pending.pop()) |value| switch (value.*) {
        .number_string => |numeric| {
            const number = try std.fmt.parseFloat(f64, numeric);
            value.* = if (std.math.isFinite(number) and @floor(number) == number and number >= -9223372036854775808.0 and number < 9223372036854775808.0 and !(number == 0 and std.math.signbit(number)))
                .{ .integer = @intFromFloat(number) }
            else
                .{ .float = number };
        },
        .array => |*array| for (array.items) |*child| try pending.append(arena, child),
        .object => |*object| for (object.values()) |*child| try pending.append(arena, child),
        else => {},
    };
    return parsed;
}

pub fn prepare(arena: std.mem.Allocator, name: []const u8, arguments: ?std.json.Value, names: ?[]const []const u8) !?Prepared {
    const searching = std.mem.eql(u8, name, "search_tools");
    const describing = std.mem.eql(u8, name, "describe_tool");
    const calling = std.mem.eql(u8, name, "call_tool");
    if (!searching and !describing and !calling) return null;
    const args: std.json.ObjectMap = if (arguments) |value| if (value == .object) value.object else return error.InvalidArgumentsObject else .empty;
    var issues: std.ArrayList([]const u8) = .empty;
    defer issues.deinit(arena);
    const query = if (searching) try stringArg(arena, &issues, args, "query", 256, true) else null;
    const target = if (!searching) try stringArg(arena, &issues, args, "name", 128, false) else null;
    const encoded = if (calling) try stringArg(arena, &issues, args, "arguments_json", null, false) else null;
    if (issues.items.len != 0) return .{ .reply = .{
        .is_error = true,
        .text = try std.fmt.allocPrint(arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ name, try std.mem.join(arena, "\n", issues.items) }),
    } };
    if (searching) return .{ .reply = .{ .text = try std.json.Stringify.valueAlloc(arena, try search(arena, query.?, names), .{}) } };
    if (describing) {
        const schema = try describe(arena, target.?, names) orelse return try unknown(arena, target.?);
        return .{ .reply = .{ .text = try std.json.Stringify.valueAlloc(arena, schema, .{}) } };
    }
    if (tools.find(target.?) == null) return try unknown(arena, target.?);
    const parsed = parseArguments(arena, encoded.?) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .reply = .{ .is_error = true, .text = "arguments_json must be a JSON object" } },
    };
    if (parsed != .object) return .{ .reply = .{ .is_error = true, .text = "arguments_json must be a JSON object" } };
    return .{ .call = .{ .name = target.?, .arguments = parsed } };
}
