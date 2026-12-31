const std = @import("std");
const json = @import("../json.zig");
const usage = @import("../usage/routes.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const depth_cap = 128;

pub const body_cap = 64 * 1024;

pub fn parse(arena: Allocator, bytes: []const u8) !Value {
    const raw = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    try checkDepth(arena, raw);
    var options = json.parse_options;
    options.parse_numbers = false;
    return std.json.parseFromSliceLeaky(Value, arena, raw, options);
}

fn checkDepth(arena: Allocator, raw: []const u8) !void {
    var scanner = std.json.Scanner.initCompleteInput(arena, raw);
    defer scanner.deinit();
    while (true) {
        const token = try scanner.next();
        if (scanner.stackHeight() > depth_cap) return error.InvalidBody;
        if (token == .end_of_document) return;
    }
}

pub fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn arrayIndex(key: []const u8) u32 {
    const other = std.math.maxInt(u32);
    if (key.len == 0 or (key.len > 1 and key[0] == '0')) return other;
    for (key) |ch| if (!std.ascii.isDigit(ch)) return other;
    return std.fmt.parseInt(u32, key, 10) catch other;
}

fn jsKeyLessThan(keys: []const []const u8, a: usize, b: usize) bool {
    const ai = arrayIndex(keys[a]);
    const bi = arrayIndex(keys[b]);
    return ai < bi or (ai == bi and a < b);
}

fn writePayload(arena: Allocator, writer: *std.json.Stringify, value: Value) error{ OutOfMemory, WriteFailed }!void {
    switch (value) {
        .array => |array| {
            try writer.beginArray();
            for (array.items) |item| try writePayload(arena, writer, item);
            try writer.endArray();
        },
        .object => |object| {
            try writer.beginObject();
            const order = try arena.alloc(usize, object.count());
            for (order, 0..) |*index, i| index.* = i;
            std.mem.sort(usize, order, object.keys(), jsKeyLessThan);
            for (order) |index| {
                try writer.objectField(object.keys()[index]);
                try writePayload(arena, writer, object.values()[index]);
            }
            try writer.endObject();
        },
        .integer, .float, .number_string => try writer.write(usage.JsNum{ .value = number(value) orelse unreachable }),
        else => try writer.write(value),
    }
}

pub fn encode(arena: Allocator, value: Value) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(arena);
    var writer: std.json.Stringify = .{ .writer = &output.writer };
    try writePayload(arena, &writer, value);
    return output.written();
}
