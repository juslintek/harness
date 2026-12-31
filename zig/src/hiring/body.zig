const std = @import("std");
const parity = @import("../parity.zig");
const triage = @import("../router/triage.zig");

const Value = std.json.Value;
const Invalid = error{InvalidBody};

pub const Spec = struct {
    title: []const u8,
    specialty: []const u8,
    summary: []const u8,
    mustHave: []const Value,
    taskTypes: []const Value,
};

fn field(obj: std.json.ObjectMap, name: []const u8) Invalid!Value {
    return obj.get(name) orelse error.InvalidBody;
}

fn text(value: Value, min: usize, max: usize) Invalid![]const u8 {
    if (value != .string) return error.InvalidBody;
    const length = parity.codePoints(value.string) catch return error.InvalidBody;
    if (length < min or length > max) return error.InvalidBody;
    return value.string;
}

fn enumText(comptime E: type, value: Value) Invalid![]const u8 {
    if (value != .string or std.meta.stringToEnum(E, value.string) == null) return error.InvalidBody;
    return value.string;
}

fn array(value: Value, min: usize, max: usize) Invalid![]const Value {
    if (value != .array or value.array.items.len < min or value.array.items.len > max) return error.InvalidBody;
    return value.array.items;
}

pub fn spec(value: Value) Invalid!Spec {
    if (value != .object or value.object.count() != 5) return error.InvalidBody;
    const obj = value.object;
    const must = try array(try field(obj, "mustHave"), 0, 6);
    for (must) |item| _ = try text(item, 1, 80);
    const types = try array(try field(obj, "taskTypes"), 1, 4);
    for (types) |item| _ = try enumText(triage.TaskType, item);
    return .{
        .title = try text(try field(obj, "title"), 1, 60),
        .specialty = try enumText(triage.Specialty, try field(obj, "specialty")),
        .summary = try text(try field(obj, "summary"), 1, 500),
        .mustHave = must,
        .taskTypes = types,
    };
}

pub fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |n| std.fmt.parseFloat(f64, n) catch null,
        else => null,
    };
}

fn integer(value: Value, min: i64, max: i64) Invalid!i64 {
    const n = number(value) orelse return error.InvalidBody;
    if (!(n >= @as(f64, @floatFromInt(min)) and n <= @as(f64, @floatFromInt(max))) or n != @trunc(n))
        return error.InvalidBody;
    return @intFromFloat(n);
}

pub const Open = struct { team_id: []const u8, spec: Spec };

pub fn open(value: Value) Invalid!Open {
    if (value != .object) return error.InvalidBody;
    const obj = value.object;
    const max = obj.get("maxCandidates");
    if (obj.count() != @as(usize, 2) + @intFromBool(max != null)) return error.InvalidBody;
    if (max) |limit| _ = try integer(limit, 1, 3);
    const role = try spec(try field(obj, "spec"));
    return .{ .team_id = try text(try field(obj, "teamId"), 1, std.math.maxInt(usize)), .spec = role };
}

pub const Decision = struct { candidate: ?[]const u8, reason: []const u8 };

pub fn decision(value: Value) Invalid!Decision {
    if (value != .object) return error.InvalidBody;
    const obj = value.object;
    const reason = obj.get("reason");
    if (obj.count() != @as(usize, 1) + @intFromBool(reason != null)) return error.InvalidBody;
    const candidate = try field(obj, "candidateId");
    return .{
        .candidate = if (candidate == .null) null else try text(candidate, 1, std.math.maxInt(usize)),
        .reason = if (reason) |v| try text(v, 0, 500) else "",
    };
}

pub const Score = struct { fit: i64, depth: i64, honesty: i64, notes: []const u8 };

pub fn score(value: Value) Invalid!Score {
    if (value != .object) return error.InvalidBody;
    const obj = value.object;
    const notes = obj.get("notes");
    if (obj.count() != @as(usize, 3) + @intFromBool(notes != null)) return error.InvalidBody;
    return .{
        .fit = try integer(try field(obj, "fit"), 1, 5),
        .depth = try integer(try field(obj, "depth"), 1, 5),
        .honesty = try integer(try field(obj, "honesty"), 1, 5),
        .notes = if (notes) |v| try text(v, 0, 1000) else "",
    };
}
