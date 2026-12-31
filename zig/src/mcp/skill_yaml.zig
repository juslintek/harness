const std = @import("std");
const parity = @import("../parity.zig");
const catalog = @import("skill_catalog.zig");
const Allocator = std.mem.Allocator;
const Error = error{ InvalidYaml, OutOfMemory };

pub const Header = struct {
    name: []const u8,
    description: []const u8,
    keywords: []const []const u8,
};

const Kind = enum(c_int) { none, stream_start, stream_end, document_start, document_end, mapping, mapping_end, sequence, sequence_end, scalar, alias };
const Event = extern struct {
    kind: Kind,
    text: ?[*]const u8,
    anchor: ?[*]const u8,
    tag: ?[*]const u8,
    length: usize,
    anchor_length: usize,
    tag_length: usize,
    tag_offset: usize,
    plain: bool,
};

extern fn skill_yaml_create(input: [*]const u8, length: usize) ?*anyopaque;
extern fn skill_yaml_next(parser: *anyopaque, event: *Event) ?*anyopaque;
extern fn fy_parser_event_free(parser: *anyopaque, event: *anyopaque) void;
extern fn fy_parser_get_stream_error(parser: *anyopaque) bool;
extern fn fy_parser_destroy(parser: *anyopaque) void;

fn oneOf(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.mem.eql(u8, text, option)) return true;
    return false;
}

fn numeric(text: []const u8) bool {
    const signed = text.len != 0 and (text[0] == '+' or text[0] == '-');
    const body = if (signed) text[1..] else text;
    if (oneOf(body, &.{ ".inf", ".Inf", ".INF" }) or (!signed and oneOf(body, &.{ ".nan", ".NaN", ".NAN" }))) return true;
    if (body.len > 2 and body[0] == '0' and (body[1] == 'o' or body[1] == 'x')) {
        const base: u8 = if (body[1] == 'o') 8 else 16;
        for (body[2..]) |digit| _ = std.fmt.charToDigit(digit, base) catch return false;
        _ = std.fmt.parseInt(u64, body[2..], base) catch return false;
        return true;
    }
    if (body.len == 0) return false;
    for (body) |byte| switch (byte) {
        '0'...'9', '.', 'e', 'E', '+', '-' => {},
        else => return false,
    };
    return !std.math.isNan(parity.jsNumber(text));
}

fn isString(event: Event, source: []const u8, text: []const u8) bool {
    if (!event.plain) return true;
    const tag = if (event.tag) |ptr| ptr[0..event.tag_length] else "";
    if (tag.len > 0 and (event.tag_offset >= source.len or !std.mem.startsWith(u8, source[event.tag_offset..], "!!"))) return true;
    if (oneOf(tag, &.{ "", "tag:yaml.org,2002:bool" }) and oneOf(text, &.{ "true", "True", "TRUE", "false", "False", "FALSE" })) return false;
    if (oneOf(tag, &.{ "", "tag:yaml.org,2002:null" }) and oneOf(text, &.{ "", "~", "null", "Null", "NULL" })) return false;
    return !oneOf(tag, &.{ "", "tag:yaml.org,2002:int", "tag:yaml.org,2002:float" }) or !numeric(text);
}

const Node = struct {
    kind: Kind,
    text: []const u8 = "",
    string: bool = false,
    building: bool = true,
    sequence: []const *Node = &.{},
    fields: [3]?*Node = @splat(null),

    fn stringValue(self: *const Node) Error![]const u8 {
        if (!self.string) return error.InvalidYaml;
        return self.text;
    }

    fn merge(self: *Node, from: *Node) Error!void {
        if (from.kind != .mapping) return;
        if (from.building) return error.InvalidYaml;
        for (&self.fields, from.fields) |*field, value| if (field.* == null) {
            field.* = value;
        };
    }

    fn put(self: *Node, key: *Node, value: *Node) Error!void {
        if (key.kind == .scalar and std.mem.eql(u8, key.text, "<<")) {
            if (value.kind == .sequence) {
                for (value.sequence) |entry| try self.merge(entry);
            } else try self.merge(value);
            return;
        }
        var scalar = key;
        for (0..128) |_| {
            if (scalar.kind != .sequence or scalar.sequence.len != 1) break;
            scalar = scalar.sequence[0];
        }
        inline for (.{ "name", "description", "keywords" }, 0..) |name, index| {
            if (std.mem.eql(u8, name, scalar.text)) self.fields[index] = value;
        }
    }
};

const Reader = struct {
    parser: *anyopaque,
    arena: Allocator,
    source: []const u8,
    anchors: std.StringHashMapUnmanaged(*Node) = .empty,

    fn expect(self: *Reader, kind: Kind) Error!void {
        var event: Event = undefined;
        const handle = skill_yaml_next(self.parser, &event) orelse return error.InvalidYaml;
        defer fy_parser_event_free(self.parser, handle);
        if (event.kind != kind) return error.InvalidYaml;
    }

    fn read(self: *Reader, end: Kind, depth: usize) Error!?*Node {
        if (depth > 128) return error.InvalidYaml;
        var event: Event = undefined;
        const handle = skill_yaml_next(self.parser, &event) orelse return error.InvalidYaml;
        defer fy_parser_event_free(self.parser, handle);
        if (end != .none and event.kind == end) return null;
        const anchor = if (event.anchor) |ptr| ptr[0..event.anchor_length] else "";
        if (event.kind == .alias) return self.anchors.get(anchor) orelse error.InvalidYaml;
        const node = try self.arena.create(Node);
        node.* = .{ .kind = event.kind };
        if (anchor.len != 0) try self.anchors.put(self.arena, try self.arena.dupe(u8, anchor), node);
        switch (event.kind) {
            .scalar => {
                if (event.text) |ptr| node.text = try self.arena.dupe(u8, ptr[0..event.length]);
                if (!std.unicode.utf8ValidateSlice(node.text)) return error.InvalidYaml;
                node.string = isString(event, self.source, node.text);
            },
            .sequence => {
                var entries: std.ArrayList(*Node) = .empty;
                while (try self.read(.sequence_end, depth + 1)) |entry| try entries.append(self.arena, entry);
                node.sequence = entries.items;
            },
            .mapping => {
                while (try self.read(.mapping_end, depth + 1)) |key| {
                    const value = try self.read(.none, depth + 1) orelse return error.InvalidYaml;
                    try node.put(key, value);
                }
            },
            else => return error.InvalidYaml,
        }
        node.building = false;
        return node;
    }

    fn header(self: *Reader, arena: Allocator, expected_name: []const u8) Error!Header {
        try self.expect(.stream_start);
        try self.expect(.document_start);
        const root = try self.read(.none, 0) orelse return error.InvalidYaml;
        try self.expect(.document_end);
        try self.expect(.stream_end);
        if (fy_parser_get_stream_error(self.parser)) return error.InvalidYaml;
        const name = try (root.fields[0] orelse return error.InvalidYaml).stringValue();
        if (!std.mem.eql(u8, name, expected_name)) return error.InvalidYaml;
        const description = parity.jsTrim(try (root.fields[1] orelse return error.InvalidYaml).stringValue());
        if (description.len == 0 or (std.unicode.utf8CountCodepoints(description) catch return error.InvalidYaml) > 1024) return error.InvalidYaml;
        var keywords: []const []const u8 = &.{};
        if (root.fields[2]) |keyword| {
            const entries = if (keyword.kind == .sequence) keyword.sequence else &[_]*Node{keyword};
            const list = try arena.alloc([]const u8, entries.len);
            var remaining: usize = catalog.max_header_bytes;
            for (entries, list) |entry, *slot| {
                const text = try entry.stringValue();
                if (text.len > remaining) return error.InvalidYaml;
                remaining -= text.len;
                slot.* = try arena.dupe(u8, text);
            }
            keywords = list;
        }
        return .{ .name = try arena.dupe(u8, name), .description = try arena.dupe(u8, description), .keywords = keywords };
    }
};

pub fn parse(arena: Allocator, yaml: []const u8, expected_name: []const u8) error{OutOfMemory}!?Header {
    if (!catalog.validSlug(expected_name) or yaml.len == 0 or yaml.len > catalog.max_header_bytes or !std.unicode.utf8ValidateSlice(yaml)) return null;
    const parser = skill_yaml_create(yaml.ptr, yaml.len) orelse return error.OutOfMemory;
    defer fy_parser_destroy(parser);
    var storage = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer storage.deinit();
    var reader: Reader = .{ .parser = parser, .source = yaml, .arena = storage.allocator() };
    return reader.header(arena, expected_name) catch |err| switch (err) {
        error.InvalidYaml => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

test "libfyaml skill header honors typed scalars, anchors and explicit overrides" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const header = (try parse(arena,
        \\defaults: &defaults {name: other, description: "  example  ", keywords: [!!str 12, 'true']}
        \\<<: *defaults
        \\name: test-skill
    , "test-skill")).?;
    try std.testing.expectEqualStrings("test-skill", header.name);
    try std.testing.expectEqualStrings("example", header.description);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "12", "true" }), header.keywords);
    const scalar = (try parse(arena, "name: test-skill\ndescription: read\nkeywords: hello world", "test-skill")).?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"hello world"}), scalar.keywords);
}

test "libfyaml skill header rejects invalid schema and bounded input violations" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const emoji: [4096]u8 = @bitCast(@as([1024][4]u8, @splat("😀".*)));
    const prefix = "name: test-skill\ndescription: ";
    for ([_][]const u8{
        prefix ++ "true",
        prefix ++ "0x12",
        prefix ++ "ok\nkeywords: [ok, false]",
        prefix ++ "ok\nignored: [",
        prefix ++ "ok\n---\nname: test-skill",
        prefix ++ "ok\nignored: *missing",
        prefix ++ "ok\nignored: &loop {<<: *loop}",
        prefix ++ "ok\nx: " ++ @as([130]u8, @splat('[')) ++ "0" ++ @as([130]u8, @splat(']')),
        prefix ++ "ok\nword: &long " ++ @as([4097]u8, @splat('a')) ++ "\nkeywords: [*long, *long]",
        prefix ++ "ok\n#" ++ @as([catalog.max_header_bytes]u8, @splat('x')),
        prefix ++ emoji ++ "😀",
        prefix ++ "\xff",
        "name: wrong\ndescription: ok",
    }) |input| try std.testing.expect(try parse(arena, input, "test-skill") == null);
    try std.testing.expect(try parse(arena, prefix ++ emoji, "test-skill") != null);
}
