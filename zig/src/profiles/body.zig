const std = @import("std");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const triage = @import("../router/triage.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const InvalidBody = error{InvalidBody};

pub const Profile = struct {
    runtime: []const u8,
    model: ?[]const u8,
    persona: []const u8,
    skills: Value,
    scope: struct { readOnly: bool },
    fallbacks: Value,
};

pub fn parse(arena: Allocator, raw: []const u8) std.json.ParseError(std.json.Scanner)!Value {
    const bytes = try parity.normalizeJsonSurrogates(arena, raw);
    return std.json.parseFromSliceLeaky(Value, arena, bytes, json.parse_options);
}

pub fn requestJson(arena: Allocator, raw: ?[]const u8) Allocator.Error!Value {
    return parse(arena, raw orelse return .null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .null,
    };
}

fn textLength(value: Value) ?usize {
    if (value != .string) return null;
    return parity.codePoints(value.string) catch null;
}

fn text(obj: std.json.ObjectMap, name: []const u8, min: usize, max: usize) InvalidBody![]const u8 {
    const value = obj.get(name) orelse return error.InvalidBody;
    const length = textLength(value) orelse return error.InvalidBody;
    if (length < min or length > max) return error.InvalidBody;
    return value.string;
}

fn model(obj: std.json.ObjectMap) InvalidBody!?[]const u8 {
    const value = obj.get("model") orelse return error.InvalidBody;
    if (value == .null) return null;
    return try text(obj, "model", 1, std.math.maxInt(usize));
}

pub fn profile(value: Value) InvalidBody!Profile {
    if (value != .object or value.object.count() != 6) return error.InvalidBody;
    const obj = value.object;
    const runtime = try text(obj, "runtime", 1, 40);
    const chosen_model = try model(obj);
    const persona = try text(obj, "persona", 0, 2000);
    const skills = obj.get("skills") orelse return error.InvalidBody;
    if (skills != .array or skills.array.items.len > 20) return error.InvalidBody;
    for (skills.array.items) |skill| {
        const length = textLength(skill) orelse return error.InvalidBody;
        if (length == 0 or length > 60) return error.InvalidBody;
    }

    const scope = obj.get("scope") orelse return error.InvalidBody;
    if (scope != .object) return error.InvalidBody;
    const scope_field = scope.object.get("readOnly");
    const read_only = scope_field orelse Value{ .bool = false };
    if (scope.object.count() != @intFromBool(scope_field != null) or read_only != .bool)
        return error.InvalidBody;

    const fallbacks = obj.get("fallbacks") orelse return error.InvalidBody;
    if (fallbacks != .array or fallbacks.array.items.len > 3) return error.InvalidBody;
    for (fallbacks.array.items) |fallback| {
        if (fallback != .object or fallback.object.count() != 2) return error.InvalidBody;
        _ = try text(fallback.object, "runtime", 1, 40);
        _ = try model(fallback.object);
    }
    return .{
        .runtime = runtime,
        .model = chosen_model,
        .persona = persona,
        .skills = skills,
        .scope = .{ .readOnly = read_only.bool },
        .fallbacks = fallbacks,
    };
}

const CardError = Allocator.Error || error{InvalidCard};
const CardFields = enum { summary, specialties, strengths, limits, preferredTaskTypes };

pub const Card = struct {
    summary: []const u8,
    specialties: []const Value,
    strengths: []const Value,
    limits: []const Value,
    preferredTaskTypes: []const Value,
};

pub const CardIssues = struct {
    arena: Allocator,
    items: std.ArrayList([]const u8) = .empty,

    fn add(issues: ?*CardIssues, path: []const u8, comptime fmt: []const u8, args: anytype) CardError!void {
        const log = issues orelse return error.InvalidCard;
        const message = try std.fmt.allocPrint(log.arena, "{s}: " ++ fmt, .{path} ++ args);
        try log.items.append(log.arena, message);
    }
};

fn kind(value: ?Value) []const u8 {
    return switch (value orelse return "undefined") {
        .integer, .float, .number_string => "number",
        .bool => "boolean",
        inline else => |_, tag| @tagName(tag),
    };
}

fn cardText(issues: ?*CardIssues, path: []const u8, value: ?Value, max: usize) CardError!?[]const u8 {
    const val = value orelse .null;
    const length = textLength(val) orelse {
        try CardIssues.add(issues, path, "Invalid input: expected string, received {s}", .{kind(value)});
        return null;
    };
    if (length == 0) {
        try CardIssues.add(issues, path, "Too small: expected string to have >=1 characters", .{});
        return null;
    }
    if (length > max) {
        try CardIssues.add(issues, path, "Too big: expected string to have <={d} characters", .{max});
        return null;
    }
    return val.string;
}

fn enumOptions(comptime Enum: type) []const u8 {
    return comptime blk: {
        var list: []const u8 = "";
        for (@typeInfo(Enum).@"enum".field_names, 0..) |name, index| {
            list = list ++ (if (index == 0) "" else "|") ++ "\"" ++ name ++ "\"";
        }
        break :blk list;
    };
}

fn cardList(issues: ?*CardIssues, path: []const u8, value: ?Value, min: usize, max: usize, comptime Item: type) CardError!?[]const Value {
    const val = value orelse .null;
    if (val != .array) {
        try CardIssues.add(issues, path, "Invalid input: expected array, received {s}", .{kind(value)});
        return null;
    }
    const items = val.array.items;
    if (items.len < min) {
        try CardIssues.add(issues, path, "Too small: expected array to have >={d} items", .{min});
        return null;
    }
    if (items.len > max) {
        try CardIssues.add(issues, path, "Too big: expected array to have <={d} items", .{max});
        return null;
    }
    for (items, 0..) |item, index| {
        if (Item == []const u8) {
            var buf: [32]u8 = undefined;
            const item_path = std.fmt.bufPrint(&buf, "{s}.{d}", .{ path, index }) catch unreachable;
            _ = try cardText(issues, item_path, item, 80);
        } else if (item != .string or std.meta.stringToEnum(Item, item.string) == null) {
            var buf: [32]u8 = undefined;
            const item_path = std.fmt.bufPrint(&buf, "{s}.{d}", .{ path, index }) catch unreachable;
            try CardIssues.add(issues, item_path, "Invalid option: expected one of " ++ enumOptions(Item), .{});
        }
    }
    return items;
}

fn keyIndex(key: []const u8) ?u32 {
    if (key.len == 0 or (key.len > 1 and key[0] == '0')) return null;
    for (key) |c| if (!std.ascii.isDigit(c)) return null;
    const index = std.fmt.parseInt(u32, key, 10) catch return null;
    return if (index == std.math.maxInt(u32)) null else index;
}

fn keyBefore(_: void, a: []const u8, b: []const u8) bool {
    return (keyIndex(a) orelse std.math.maxInt(u32)) < (keyIndex(b) orelse std.math.maxInt(u32));
}

fn unknownKeys(issues: ?*CardIssues, obj: std.json.ObjectMap) CardError!void {
    var keys: std.ArrayList([]const u8) = .empty;
    for (obj.keys()) |key| {
        if (std.meta.stringToEnum(CardFields, key) != null) continue;
        const log = issues orelse return error.InvalidCard;
        try keys.append(log.arena, key);
    }
    if (keys.items.len == 0) return;
    const log = issues.?;
    std.mem.sort([]const u8, keys.items, {}, keyBefore);
    for (keys.items) |*key| key.* = try std.fmt.allocPrint(log.arena, "\"{s}\"", .{key.*});
    const names = try std.mem.join(log.arena, ", ", keys.items);
    try CardIssues.add(log, "card", "Unrecognized {s}: {s}", .{ if (keys.items.len == 1) "key" else "keys", names });
}

pub fn card(value: Value, issues: ?*CardIssues) CardError!?Card {
    if (value != .object) {
        try CardIssues.add(issues, "card", "Invalid input: expected object, received {s}", .{kind(value)});
        return null;
    }
    const obj = value.object;
    const summary = try cardText(issues, "summary", obj.get("summary"), 280);
    const specialties = try cardList(issues, "specialties", obj.get("specialties"), 0, 4, triage.Specialty);
    const strengths = try cardList(issues, "strengths", obj.get("strengths"), 0, 8, []const u8);
    const limits = try cardList(issues, "limits", obj.get("limits"), 1, 8, []const u8);
    const task_types = try cardList(issues, "preferredTaskTypes", obj.get("preferredTaskTypes"), 1, 4, triage.TaskType);
    try unknownKeys(issues, obj);
    if (issues) |log| if (log.items.items.len != 0) return null;
    return .{
        .summary = summary.?,
        .specialties = specialties.?,
        .strengths = strengths.?,
        .limits = limits.?,
        .preferredTaskTypes = task_types.?,
    };
}
