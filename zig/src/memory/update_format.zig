const std = @import("std");
const create = @import("create_format.zig");
const vault = @import("vault.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const parseIsoMs = @import("../usage/claude_log.zig").parseIsoMs;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const eql = std.mem.eql;

pub const Input = struct {
    disk: []const u8,
    id: []const u8,
    created: []const u8,
    now: []const u8,
    before: []const u8,
    body: []const u8,
    existing_type: create.NoteType,
    existing_tags: []const []const u8,
    existing_source_agent: ?[]const u8,
    existing_confidence: ?f64,
    note_type: ?create.NoteType = null,
    tags: ?[]const []const u8 = null,
    confidence: ?f64 = null,
};

pub const Formatted = struct {
    note: create.Formatted,
    note_type: create.NoteType,
    source_agent: ?[]const u8,
    confidence: ?f64,
};

const Field = enum { id, type, scope, tags, source_agent, created, updated, confidence };

const Line = struct {
    text: []const u8,
    raw: []const u8,

    fn next(rest: *[]const u8) Line {
        const end = std.mem.findScalar(u8, rest.*, '\n') orelse rest.len;
        const raw_end = if (end < rest.len) end + 1 else end;
        const raw = rest.*[0..raw_end];
        const text = if (end < rest.len and end > 0 and raw[end - 1] == '\r') raw[0 .. end - 1] else raw[0..end];
        rest.* = rest.*[raw_end..];
        return .{ .text = text, .raw = raw };
    }
};

fn header(bytes: []const u8) ![]const u8 {
    var rest = bytes;
    const first = Line.next(&rest);
    if (!eql(u8, first.text, "---")) {
        if (eql(u8, std.mem.trimEnd(u8, first.text, " \t\r"), "---")) return error.UnsupportedFrontmatter;
        return "";
    }
    const start = rest;
    while (rest.len > 0) {
        const end = start.len - rest.len;
        if (eql(u8, Line.next(&rest).text, "---")) return start[0..end];
    }
    return error.UnsupportedFrontmatter;
}

const Entry = struct { key: []const u8, value: []const u8 };

fn mapping(line: []const u8) !Entry {
    const colon = std.mem.findScalar(u8, line, ':') orelse return error.UnsupportedFrontmatter;
    const value = line[colon + 1 ..];
    if (value.len > 0 and value[0] != ' ') return error.UnsupportedFrontmatter;
    var key = line[0..colon];
    const quoted = key.len >= 2 and (key[0] == '"' or key[0] == '\'') and key[key.len - 1] == key[0];
    if (quoted)
        key = key[1 .. key.len - 1];
    if (key.len == 0) return error.UnsupportedFrontmatter;
    for (key) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.UnsupportedFrontmatter;
    }
    if (!std.ascii.isAlphabetic(key[0]) and key[0] != '_') return error.UnsupportedFrontmatter;
    if (!quoted) key = implicitMappingKey(key);
    return .{ .key = key, .value = std.mem.trim(u8, value, " ") };
}

fn implicitMappingKey(key: []const u8) []const u8 {
    for ([_][3][]const u8{
        .{ "true", "True", "TRUE" },
        .{ "false", "False", "FALSE" },
        .{ "null", "Null", "NULL" },
    }) |aliases| {
        if (eql(u8, key, aliases[1]) or eql(u8, key, aliases[2])) return aliases[0];
    }
    return key;
}

fn checkRaw(arena: Allocator, value: []const u8) !void {
    const clean = try redact(arena, value);
    defer arena.free(clean);
    if (!eql(u8, clean, value)) return error.UnsupportedFrontmatter;
}

fn unknownScalar(arena: Allocator, value: []const u8) !void {
    if (value.len == 0 or eql(u8, value, "[]") or eql(u8, value, "{}")) return;
    if (value[0] == '"' or value[0] == '\'') {
        if (value.len < 2 or value[value.len - 1] != value[0]) return error.UnsupportedFrontmatter;
        const decoded = value[1 .. value.len - 1];
        if (std.mem.findScalar(u8, decoded, value[0]) != null or
            (value[0] == '"' and std.mem.findScalar(u8, decoded, '\\') != null))
            return error.UnsupportedFrontmatter;
        return checkRaw(arena, decoded);
    }
    if (std.mem.findScalar(u8, "-?:!&*|>%@#`", value[0]) != null or
        std.mem.findAny(u8, value, "[]{}") != null or
        std.mem.find(u8, value, ": ") != null or
        std.mem.find(u8, value, " #") != null or
        value[value.len - 1] == ':') return error.UnsupportedFrontmatter;
    try checkRaw(arena, value);
}

fn indentOf(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " ").len;
}

fn nested(arena: Allocator, rest: *[]const u8, indent: usize) error{ UnsupportedFrontmatter, OutOfMemory }!void {
    if (indent > 32) return error.UnsupportedFrontmatter;
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    defer keys.deinit(arena);
    var sequence: ?bool = null;
    while (rest.len > 0) {
        var next = rest.*;
        const line = Line.next(&next).text;
        const spaces = indentOf(line);
        if (spaces < indent) return;
        if (spaces != indent) return error.UnsupportedFrontmatter;
        const content = line[indent..];
        if (content.len == 0 or content[0] == '#') {
            rest.* = next;
            continue;
        }
        const item = eql(u8, content, "-") or std.mem.startsWith(u8, content, "- ");
        if (sequence != null and sequence.? != item) return error.UnsupportedFrontmatter;
        sequence = item;
        const value = if (item) std.mem.trim(u8, content[1..], " ") else blk: {
            const entry = try mapping(content);
            const key = try keys.getOrPut(arena, entry.key);
            if (key.found_existing) return error.UnsupportedFrontmatter;
            break :blk entry.value;
        };
        try unknownScalar(arena, value);
        rest.* = next;
        if (value.len == 0 and next.len > 0 and indentOf(Line.next(&next).text) > indent)
            try nested(arena, rest, indent + 2);
    }
}

fn validateUnknown(arena: Allocator, entry: Entry, raw: []const u8, children: []const u8) !void {
    try unknownScalar(arena, entry.value);
    var rest = children;
    if (entry.value.len == 0) try nested(arena, &rest, 2);
    if (rest.len != 0) return error.UnsupportedFrontmatter;
    try checkRaw(arena, raw);
}

fn canonicalScalar(arena: Allocator, value: []const u8, expected: []const u8) !bool {
    if (!std.unicode.utf8ValidateSlice(expected)) return error.InvalidUtf8;
    var encoded: Writer.Allocating = .init(arena);
    defer encoded.deinit();
    try create.yamlScalar(&encoded.writer, expected);
    if (eql(u8, value, encoded.written())) return true;
    if (value.len < 2 or (value[0] != '"' and value[0] != '\'') or value[value.len - 1] != value[0]) return false;
    const inside = value[1 .. value.len - 1];
    return std.mem.findAny(u8, inside, "\\\"\'") == null and eql(u8, inside, expected);
}

fn validTimestamp(value: []const u8) bool {
    const offset: usize = if (value.len == 27 and (value[0] == '+' or value[0] == '-')) 3 else 0;
    if (value.len != 24 + offset) return false;
    for (value, 0..) |ch, i| {
        if (i == 0 and offset != 0) continue;
        const expected: ?u8 = if (i < offset) null else switch (i - offset) {
            4, 7 => '-',
            10 => 'T',
            13, 16 => ':',
            19 => '.',
            23 => 'Z',
            else => null,
        };
        if (expected) |literal| {
            if (ch != literal) return false;
        } else if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn unquote(value: []const u8) []const u8 {
    if (value.len > 1 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0])
        return value[1 .. value.len - 1];
    return value;
}

fn verifyField(arena: Allocator, field: Field, value: []const u8, children: []const u8, input: Input) !void {
    if (field != .tags and children.len != 0) return error.UnsupportedFrontmatter;
    switch (field) {
        .id => if (!create.validId(unquote(value))) return error.UnsupportedFrontmatter,
        .type => if (!try canonicalScalar(arena, value, @tagName(input.existing_type))) return error.UnsupportedFrontmatter,
        .scope => if (std.meta.stringToEnum(create.Scope, unquote(value)) == null) return error.UnsupportedFrontmatter,
        .created => {
            if (try canonicalScalar(arena, value, input.created)) return;
            const date = unquote(value);
            if (date.len != 10 or input.created.len != 24 or
                !eql(u8, date, input.created[0..10]) or !eql(u8, input.created[10..], "T00:00:00.000Z"))
                return error.UnsupportedFrontmatter;
        },
        .updated => if (!validTimestamp(unquote(value))) return error.UnsupportedFrontmatter,
        .source_agent => {
            const agent = input.existing_source_agent orelse return error.UnsupportedFrontmatter;
            if (!try canonicalScalar(arena, value, agent)) return error.UnsupportedFrontmatter;
        },
        .confidence => {
            const expected = input.existing_confidence orelse return error.UnsupportedFrontmatter;
            const parsed = std.fmt.parseFloat(f64, value) catch return error.UnsupportedFrontmatter;
            if (std.mem.findScalar(u8, value, '_') != null or parsed != expected) return error.UnsupportedFrontmatter;
        },
        .tags => {
            if (value.len != 0) {
                const tags = try historicalTags(arena, value, children);
                defer arena.free(tags);
                if (tags.len != input.existing_tags.len) return error.UnsupportedFrontmatter;
                for (tags, input.existing_tags) |actual, expected| {
                    if (!eql(u8, actual, expected)) return error.UnsupportedFrontmatter;
                }
                return;
            }
            if (input.existing_tags.len == 0) {
                return error.UnsupportedFrontmatter;
            }
            var rest = children;
            for (input.existing_tags) |tag| {
                const child = Line.next(&rest).text;
                if (!std.mem.startsWith(u8, child, "  - ") or !try canonicalScalar(arena, child[4..], tag))
                    return error.UnsupportedFrontmatter;
            }
            if (rest.len != 0) return error.UnsupportedFrontmatter;
        },
    }
}

const Values = struct {
    input: Input,
    scope: create.Scope,
    tags: []const []const u8,
    source_agent: ?[]const u8,
    confidence: ?f64,
    note_type: create.NoteType,

    fn unchanged(self: Values, arena: Allocator, field: Field, existing: []const u8) !bool {
        return switch (field) {
            .id => canonicalScalar(arena, existing, self.input.id),
            .scope => eql(u8, unquote(existing), @tagName(self.scope)),
            .type => self.note_type == self.input.existing_type,
            .created => true,
            .updated => false,
            .confidence => self.confidence == self.input.existing_confidence,
            .tags => blk: {
                if (self.tags.len != self.input.existing_tags.len) break :blk false;
                for (self.tags, self.input.existing_tags) |new, old| {
                    if (!eql(u8, new, old)) break :blk false;
                }
                break :blk true;
            },
            .source_agent => eql(u8, self.source_agent.?, self.input.existing_source_agent.?),
        };
    }

    fn write(self: Values, out: *Writer, field: Field) !void {
        if (field == .source_agent and self.source_agent == null) return;
        if (field == .confidence and self.confidence == null) return;
        try out.writeAll(@tagName(field));
        try out.writeByte(':');
        if (field != .tags) try out.writeByte(' ');
        switch (field) {
            .id => try create.yamlScalar(out, self.input.id),
            .type => try out.writeAll(@tagName(self.note_type)),
            .scope => try out.writeAll(@tagName(self.scope)),
            .tags => try create.yamlTags(out, self.tags),
            .source_agent => try create.yamlScalar(out, self.source_agent.?),
            .created => try create.yamlScalar(out, self.input.created),
            .updated => try create.yamlScalar(out, self.input.now),
            .confidence => try create.yamlConfidence(out, self.confidence.?),
        }
        try out.writeByte('\n');
    }
};

const Block = struct {
    entry: ?Entry,
    raw: []const u8,
    children: []const u8 = "",
};

const Scanner = struct {
    arena: Allocator,
    rest: []const u8,
    keys: std.StringHashMapUnmanaged(void) = .empty,
    replica: bool = false,

    fn init(arena: Allocator, original: []const u8) !Scanner {
        for (original) |ch| {
            if ((ch < 32 and ch != '\r' and ch != '\n') or ch == 127) return error.UnsupportedFrontmatter;
        }
        if (std.mem.find(u8, original, "\u{85}") != null or
            std.mem.find(u8, original, "\u{2028}") != null or
            std.mem.find(u8, original, "\u{2029}") != null) return error.UnsupportedFrontmatter;
        return .{ .arena = arena, .rest = original };
    }

    fn deinit(self: *Scanner) void {
        self.keys.deinit(self.arena);
    }

    fn next(self: *Scanner) !?Block {
        if (self.rest.len == 0) return null;
        const start = self.rest;
        const line = Line.next(&self.rest);
        if (std.mem.findScalar(u8, line.text, '\r') != null) return error.UnsupportedFrontmatter;
        if (line.text.len == 0 or line.text[0] == '#') return .{ .entry = null, .raw = line.raw };
        const entry = if (self.replica) try replicaMapping(self.arena, line.text) else try mapping(line.text);
        const key = try self.keys.getOrPut(self.arena, entry.key);
        if (key.found_existing) return error.UnsupportedFrontmatter;
        const children = self.rest;
        while (self.rest.len > 0 and self.rest[0] == ' ') {
            if (std.mem.findScalar(u8, Line.next(&self.rest).text, '\r') != null)
                return error.UnsupportedFrontmatter;
        }
        return .{
            .entry = entry,
            .raw = start[0 .. start.len - self.rest.len],
            .children = children[0 .. children.len - self.rest.len],
        };
    }
};

fn splice(arena: Allocator, out: *Writer, values: Values, original: []const u8) !void {
    var scanner = try Scanner.init(arena, original);
    defer scanner.deinit();
    var seen: std.EnumSet(Field) = .empty;
    while (try scanner.next()) |block| {
        const entry = block.entry orelse {
            try checkRaw(arena, block.raw);
            try out.writeAll(block.raw);
            continue;
        };
        if (std.meta.stringToEnum(Field, entry.key)) |field| {
            try verifyField(arena, field, entry.value, block.children, values.input);
            seen.insert(field);
            if (try values.unchanged(arena, field, entry.value)) {
                try checkRaw(arena, block.raw);
                try out.writeAll(block.raw);
            } else {
                try values.write(out, field);
            }
        } else {
            try validateUnknown(arena, entry, block.raw, block.children);
            try out.writeAll(block.raw);
        }
    }

    for (std.enums.values(Field)) |field| {
        if (seen.contains(field)) continue;
        switch (field) {
            .type => if (values.input.note_type == null) continue,
            .source_agent => if (values.source_agent != null) return error.UnsupportedFrontmatter,
            .confidence => if (values.input.existing_confidence != null) return error.UnsupportedFrontmatter,
            .tags => if (values.input.existing_tags.len != 0) return error.UnsupportedFrontmatter,
            else => {},
        }
        try values.write(out, field);
    }
}

pub fn format(arena: Allocator, input: Input) !Formatted {
    const location = vault.locate(input.disk) orelse return error.InvalidNotePath;
    if (!create.validId(input.id)) return error.InvalidId;
    try checkRaw(arena, input.id);
    if (!validTimestamp(input.created) or !validTimestamp(input.now)) return error.InvalidTimestamp;
    if (!std.unicode.utf8ValidateSlice(input.before)) return error.InvalidUtf8;
    const confidence = input.confidence orelse input.existing_confidence;
    if (confidence) |value| {
        if (!(value >= 0 and value <= 1)) return error.InvalidConfidence;
    }
    const clean_before = try redact(arena, input.before);
    var redacted = !eql(u8, clean_before, input.before);
    arena.free(clean_before);
    const body = try create.scrub(arena, input.body, &redacted);
    const agent = if (input.existing_source_agent) |raw| try create.scrub(arena, raw, &redacted) else null;
    const raw_tags = input.tags orelse input.existing_tags;
    const tags = try arena.alloc([]const u8, raw_tags.len);
    for (tags, raw_tags) |*tag, raw| tag.* = try create.scrub(arena, raw, &redacted);
    const values: Values = .{
        .input = input,
        .scope = std.meta.activeTag(location),
        .tags = tags,
        .source_agent = agent,
        .confidence = confidence,
        .note_type = input.note_type orelse input.existing_type,
    };
    var output: Writer.Allocating = .init(arena);
    errdefer output.deinit();
    try output.writer.writeAll("---\n");
    try splice(arena, &output.writer, values, try header(input.before));
    try create.writeBody(&output.writer, body);
    const bytes = try output.toOwnedSlice();
    return .{
        .note = try create.index(arena, input.disk, location, bytes, body, tags, agent orelse "outside", redacted),
        .note_type = values.note_type,
        .source_agent = agent,
        .confidence = confidence,
    };
}

pub const RestoreInput = struct {
    disk: []const u8,
    id: []const u8,
    before: []const u8,
    before_hash: ?[]const u8,
    recorded_at: i64,
};

pub const Restored = struct {
    note: create.Formatted,
    note_type: create.NoteType,
    source_agent: ?[]const u8,
    confidence: ?f64,
    created: i64,
    updated: i64,
};

fn quotedString(arena: Allocator, value: []const u8) ![]const u8 {
    const quote = value[0];
    if (value.len < 2 or value[value.len - 1] != quote) return error.UnsupportedFrontmatter;
    var rest = value[1 .. value.len - 1];
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(arena);
    while (rest.len > 0) {
        const ch = rest[0];
        rest = rest[1..];
        if (ch == quote) {
            if (quote != '\'' or rest.len == 0 or rest[0] != '\'') return error.UnsupportedFrontmatter;
            rest = rest[1..];
        } else if (ch == '\\' and quote == '"') {
            const cp = try yamlEscape(&rest);
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch return error.UnsupportedFrontmatter;
            try output.appendSlice(arena, buf[0..len]);
            continue;
        }
        try output.append(arena, ch);
    }
    return output.toOwnedSlice(arena);
}

fn yamlEscape(rest: *[]const u8) !u21 {
    if (rest.len == 0) return error.UnsupportedFrontmatter;
    const code = rest.*[0];
    rest.* = rest.*[1..];
    return switch (code) {
        '0' => 0,
        'a' => 7,
        'b' => 8,
        't' => '\t',
        'n' => '\n',
        'v' => 11,
        'f' => 12,
        'r' => '\r',
        'e' => 27,
        'N' => 0x85,
        '_' => 0xa0,
        'L' => 0x2028,
        'P' => 0x2029,
        ' ', '"', '/', '\\' => code,
        'x', 'u', 'U' => blk: {
            const digits: usize = if (code == 'x') 2 else if (code == 'u') 4 else 8;
            if (rest.len < digits) return error.UnsupportedFrontmatter;
            var cp: u32 = 0;
            for (rest.*[0..digits]) |digit| {
                cp = (cp << 4) | (std.fmt.charToDigit(digit, 16) catch return error.UnsupportedFrontmatter);
            }
            if (cp > 0x10ffff) return error.UnsupportedFrontmatter;
            rest.* = rest.*[digits..];
            break :blk @intCast(cp);
        },
        else => error.UnsupportedFrontmatter,
    };
}

fn historicalString(arena: Allocator, value: []const u8) ![]const u8 {
    if (value.len == 0) return error.UnsupportedFrontmatter;
    const decoded = if (value[0] == '"' or value[0] == '\'') try quotedString(arena, value) else blk: {
        if (!try canonicalScalar(arena, value, value)) return error.UnsupportedFrontmatter;
        break :blk value;
    };
    try checkRaw(arena, decoded);
    return decoded;
}

fn historicalTags(arena: Allocator, value: []const u8, children: []const u8) ![]const []const u8 {
    if (value.len != 0) {
        if (children.len != 0 or value.len < 2 or value[0] != '[' or value[value.len - 1] != ']')
            return error.UnsupportedFrontmatter;
        return flowTags(arena, std.mem.trim(u8, value[1 .. value.len - 1], " "), false);
    }
    if (children.len == 0) return error.UnsupportedFrontmatter;
    var tags: std.ArrayList([]const u8) = .empty;
    errdefer tags.deinit(arena);
    var rest = children;
    while (rest.len != 0) {
        const line = Line.next(&rest).text;
        if (!std.mem.startsWith(u8, line, "  - ")) return error.UnsupportedFrontmatter;
        const tag = try historicalString(arena, std.mem.trim(u8, line[4..], " "));
        try tags.append(arena, tag);
    }
    return tags.toOwnedSlice(arena);
}

fn flowTags(arena: Allocator, contents: []const u8, comptime replica: bool) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    errdefer tags.deinit(arena);
    var start: usize = 0;
    var quote: ?u8 = null;
    var offset: usize = 0;
    var all_strings = true;
    while (offset < contents.len) : (offset += 1) {
        const ch = contents[offset];
        if (quote) |quoted| {
            if (ch == '\\' and quoted == '"') {
                offset += 1;
            } else if (ch == quoted) {
                quote = null;
            }
        } else if (ch == '\'' or ch == '"') {
            quote = ch;
        } else if (ch == ',') {
            const item = std.mem.trim(u8, contents[start..offset], " ");
            if (item.len == 0) return error.UnsupportedFrontmatter;
            const tag: ?[]const u8 = if (replica) try replicaScalar(arena, item) else try historicalString(arena, item);
            if (tag) |value| try tags.append(arena, value) else all_strings = false;
            start = offset + 1;
        }
    }
    if (quote != null) return error.UnsupportedFrontmatter;
    const tail = std.mem.trim(u8, contents[start..], " ");
    if (tail.len != 0) {
        const tag: ?[]const u8 = if (replica) try replicaScalar(arena, tail) else try historicalString(arena, tail);
        if (tag) |value| try tags.append(arena, value) else all_strings = false;
    }
    if (!all_strings) {
        tags.deinit(arena);
        return &.{};
    }
    return tags.toOwnedSlice(arena);
}

fn historicalTimestamp(arena: Allocator, value: []const u8) !i64 {
    const timestamp = try historicalString(arena, value);
    return (try parseHistoricalTimestamp(timestamp)) orelse error.UnsupportedFrontmatter;
}

fn parseHistoricalTimestamp(timestamp: []const u8) !?i64 {
    if (timestamp.len == 27 and (timestamp[0] == '+' or timestamp[0] == '-') and validTimestamp(timestamp)) {
        const year = std.fmt.parseInt(i64, timestamp[0..7], 10) catch return null;
        if (year == 0 and timestamp[0] == '-') return null;
        const equivalent: u16 = @intCast(1970 + @mod(year - 1970, 400));
        var buffer: [24]u8 = undefined;
        const normalized = try std.fmt.bufPrint(&buffer, "{d:0>4}{s}", .{ equivalent, timestamp[7..] });
        const canonical = parseIsoMs(normalized) orelse return null;
        const result = canonical + @divFloor(year - 1970, 400) * 146_097 * 86_400_000;
        if (result < -8_640_000_000_000_000 or result > 8_640_000_000_000_000) return null;
        return result;
    }
    if (timestamp.len > 10 and std.mem.findAny(u8, timestamp[10..], "Z+-") == null)
        return null;
    return parseIsoMs(timestamp);
}

fn historicalConfidence(value: []const u8) !f64 {
    for (value) |ch| {
        if (!std.ascii.isDigit(ch) and std.mem.findScalar(u8, "+-.eE", ch) == null)
            return error.UnsupportedFrontmatter;
    }
    const confidence = std.fmt.parseFloat(f64, value) catch return error.UnsupportedFrontmatter;
    if (!(confidence >= 0 and confidence <= 1)) return error.UnsupportedFrontmatter;
    return confidence;
}

fn replicaMapping(arena: Allocator, line: []const u8) !Entry {
    if (line.len == 0) return error.UnsupportedFrontmatter;
    var quote: ?u8 = if (line[0] == '"' or line[0] == '\'') line[0] else null;
    const quoted = quote != null;
    var offset: usize = if (quoted) 1 else 0;
    while (offset < line.len) : (offset += 1) {
        const ch = line[offset];
        if (quote) |delimiter| {
            if (ch == '\\' and delimiter == '"') {
                offset += 1;
            } else if (ch == delimiter) {
                if (delimiter == '\'' and offset + 1 < line.len and line[offset + 1] == '\'') {
                    offset += 1;
                } else {
                    quote = null;
                }
            }
            continue;
        }
        if (ch != ':' or (offset + 1 < line.len and line[offset + 1] != ' ')) continue;
        const key = std.mem.trimEnd(u8, line[0..offset], " ");
        if (key.len == 0) return error.UnsupportedFrontmatter;
        const decoded = if (quoted)
            try quotedString(arena, key)
        else blk: {
            try replicaPlain(key);
            break :blk implicitMappingKey(key);
        };
        if (eql(u8, decoded, "<<")) return error.UnsupportedFrontmatter;
        const value = std.mem.trim(u8, line[offset + 1 ..], " ");
        if (quoted) try replicaClean(arena, decoded);
        if (value.len != 0 and (quoted or value[0] == '"' or value[0] == '\'')) {
            const decoded_value = if (value[0] == '"' or value[0] == '\'') try quotedString(arena, value) else value;
            const declaration = try std.fmt.allocPrint(arena, "{s}: {s}", .{ decoded, decoded_value });
            defer arena.free(declaration);
            try replicaClean(arena, declaration);
        }
        return .{ .key = decoded, .value = value };
    }
    return error.UnsupportedFrontmatter;
}

fn replicaClean(arena: Allocator, value: []const u8) !void {
    const clean = try redact(arena, value);
    defer arena.free(clean);
    if (!eql(u8, clean, value)) return error.ReplicaRedactionRequired;
}

fn replicaPlain(value: []const u8) !void {
    if (std.mem.findScalar(u8, "!&*|>%@#`", value[0]) != null or
        std.mem.findAny(u8, value, "[]{}") != null or
        std.mem.find(u8, value, ": ") != null or
        std.mem.find(u8, value, " #") != null or sequenceItem(value) or std.mem.startsWith(u8, value, "? ") or
        eql(u8, value, "---") or eql(u8, value, "...") or eql(u8, value, "?") or eql(u8, value, "-") or
        value[value.len - 1] == ':') return error.UnsupportedFrontmatter;
}

fn replicaNumber(value: []const u8) ?f64 {
    if (value.len == 0) return null;
    const unsigned = if (value[0] == '+' or value[0] == '-') value[1..] else value;
    for ([_][]const u8{ ".inf", ".Inf", ".INF", ".nan", ".NaN", ".NAN" }) |word| {
        if (eql(u8, unsigned, word)) return std.math.nan(f64);
    }
    if (std.mem.startsWith(u8, unsigned, "0x") or std.mem.startsWith(u8, unsigned, "0o")) {
        if (std.mem.findScalar(u8, unsigned, '_') != null) return null;
        const number = std.fmt.parseInt(u64, unsigned, 0) catch return null;
        const magnitude: f64 = @floatFromInt(number);
        return if (value[0] == '-') -magnitude else magnitude;
    }
    for (value) |ch| {
        if (!std.ascii.isDigit(ch) and std.mem.findScalar(u8, "+-.eE", ch) == null) return null;
    }
    return std.fmt.parseFloat(f64, value) catch null;
}

fn replicaScalar(arena: Allocator, value: []const u8) !?[]const u8 {
    if (value.len == 0 or eql(u8, value, "[]") or eql(u8, value, "{}")) return null;
    if (value[0] == '"' or value[0] == '\'') {
        const decoded = try quotedString(arena, value);
        try replicaClean(arena, decoded);
        return decoded;
    }
    try replicaPlain(value);
    if (eql(u8, value, "~") or replicaNumber(value) != null) return null;
    const normalized = implicitMappingKey(value);
    if (eql(u8, normalized, "true") or eql(u8, normalized, "false") or eql(u8, normalized, "null")) return null;
    return value;
}

fn sequenceItem(line: []const u8) bool {
    return eql(u8, line, "-") or std.mem.startsWith(u8, line, "- ");
}

fn replicaNested(arena: Allocator, rest: *[]const u8, indent: usize, first: []const u8) error{ UnsupportedFrontmatter, ReplicaRedactionRequired, OutOfMemory }!void {
    if (indent > 32) return error.UnsupportedFrontmatter;
    var keys: std.StringHashMapUnmanaged(void) = .empty;
    defer keys.deinit(arena);
    const sequence = sequenceItem(first);
    var content = first;
    while (true) {
        if (sequenceItem(content) != sequence) return error.UnsupportedFrontmatter;
        if (sequence) {
            const item = std.mem.trim(u8, content[1..], " ");
            if (sequenceItem(item)) {
                try replicaNested(arena, rest, indent + 2, item);
            } else if (replicaMapping(arena, item)) |_| {
                try replicaNested(arena, rest, indent + 2, item);
            } else |err| switch (err) {
                error.UnsupportedFrontmatter => try replicaValue(arena, item, rest, indent + 2),
                else => return err,
            }
        } else {
            const entry = try replicaMapping(arena, content);
            const key = try keys.getOrPut(arena, entry.key);
            if (key.found_existing) return error.UnsupportedFrontmatter;
            try replicaValue(arena, entry.value, rest, indent + 2);
        }
        var next = rest.*;
        const line = Line.next(&next).text;
        if (indentOf(line) < indent) return;
        if (indentOf(line) != indent) return error.UnsupportedFrontmatter;
        content = line[indent..];
        rest.* = next;
    }
}

fn replicaValue(arena: Allocator, value: []const u8, rest: *[]const u8, indent: usize) !void {
    _ = try replicaScalar(arena, value);
    var next = rest.*;
    const line = Line.next(&next).text;
    if (indentOf(line) < indent) return;
    if (value.len != 0 or indentOf(line) != indent) return error.UnsupportedFrontmatter;
    rest.* = next;
    try replicaNested(arena, rest, indent, line[indent..]);
}

fn replicaTags(arena: Allocator, value: []const u8, children: []const u8) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    defer tags.deinit(arena);
    var rest = children;
    if (value.len != 0 or !sequenceItem(std.mem.trimStart(u8, Line.next(&rest).text, " "))) return &.{};
    rest = children;
    while (rest.len != 0) {
        const line = Line.next(&rest).text;
        if (!std.mem.startsWith(u8, line, "  - ")) return &.{};
        const tag = replicaScalar(arena, std.mem.trim(u8, line[4..], " ")) catch |err| switch (err) {
            error.UnsupportedFrontmatter => return &.{},
            else => return err,
        };
        try tags.append(arena, tag orelse return &.{});
    }
    return tags.toOwnedSlice(arena);
}

const Projection = struct {
    matched_id: bool = false,
    note_type: create.NoteType = .fact,
    tags: []const []const u8 = &.{},
    source_agent: ?[]const u8 = null,
    confidence: ?f64 = null,
    created: i64,
    updated: i64,

    fn fromReplica(self: *Projection, arena: Allocator, block: Block, entry: Entry, id: []const u8) !void {
        const field = std.meta.stringToEnum(Field, entry.key);
        if (field == .tags and block.children.len == 0 and entry.value.len >= 2 and
            entry.value[0] == '[' and entry.value[entry.value.len - 1] == ']')
        {
            self.tags = try flowTags(arena, std.mem.trim(u8, entry.value[1 .. entry.value.len - 1], " "), true);
            return;
        }
        var children = block.children;
        try replicaValue(arena, entry.value, &children, 2);
        if (children.len != 0) return error.UnsupportedFrontmatter;
        switch (field orelse return) {
            .id => {
                const actual = (try replicaScalar(arena, entry.value)) orelse return error.InvalidId;
                if (!eql(u8, actual, id)) return error.InvalidId;
                self.matched_id = true;
            },
            .scope => {},
            .type => if (try replicaScalar(arena, entry.value)) |value| {
                self.note_type = std.meta.stringToEnum(create.NoteType, value) orelse .fact;
            },
            .tags => self.tags = try replicaTags(arena, entry.value, block.children),
            .source_agent => self.source_agent = try replicaScalar(arena, entry.value),
            .created, .updated => if (try replicaScalar(arena, entry.value)) |value| {
                const timestamp = try parseHistoricalTimestamp(value) orelse return;
                if (field == .created) self.created = timestamp else self.updated = timestamp;
            },
            .confidence => if (replicaNumber(entry.value)) |value| {
                if (value >= 0 and value <= 1) self.confidence = value;
            },
        }
    }
};

pub fn restoreReplica(arena: Allocator, input: RestoreInput) !Restored {
    const location = vault.locate(input.disk) orelse return error.InvalidNotePath;
    if (location != .project) return error.InvalidNotePath;
    if (!create.validId(input.id)) return error.InvalidId;
    if (!std.unicode.utf8ValidateSlice(input.before)) return error.InvalidUtf8;
    const hash = input.before_hash orelse return error.InvalidHash;
    if (!vault.matchesHash(input.before, hash)) return error.InvalidHash;
    try replicaClean(arena, input.before);
    const original = try header(input.before);
    if (std.mem.find(u8, original, "\u{feff}") != null) return error.UnsupportedFrontmatter;
    var scanner = try Scanner.init(arena, original);
    defer scanner.deinit();
    scanner.replica = true;
    var projection: Projection = .{ .created = input.recorded_at, .updated = input.recorded_at };
    while (try scanner.next()) |block| {
        const entry = block.entry orelse continue;
        try projection.fromReplica(arena, block, entry, input.id);
    }
    if (!projection.matched_id) return error.InvalidId;
    const body = vault.markdownBody(input.before);
    return .{
        .note = try create.index(arena, input.disk, location, input.before, body, projection.tags, projection.source_agent orelse "outside", false),
        .note_type = projection.note_type,
        .source_agent = projection.source_agent,
        .confidence = projection.confidence,
        .created = projection.created,
        .updated = projection.updated,
    };
}

pub fn restore(arena: Allocator, input: RestoreInput) !Restored {
    const location = vault.locate(input.disk) orelse return error.InvalidNotePath;
    if (!create.validId(input.id)) return error.InvalidId;
    if (!std.unicode.utf8ValidateSlice(input.before)) return error.InvalidUtf8;
    const bytes = try redact(arena, input.before);
    var scanner = try Scanner.init(arena, try header(bytes));
    defer scanner.deinit();

    var matched_id = false;
    var note_type: create.NoteType = .fact;
    var tags: []const []const u8 = &.{};
    var source_agent: ?[]const u8 = null;
    var confidence: ?f64 = null;
    var created = input.recorded_at;
    var updated = input.recorded_at;
    while (try scanner.next()) |block| {
        const entry = block.entry orelse continue;
        const field = std.meta.stringToEnum(Field, entry.key) orelse {
            try validateUnknown(arena, entry, block.raw, block.children);
            continue;
        };
        if (field != .tags and block.children.len != 0) return error.UnsupportedFrontmatter;
        switch (field) {
            .id => {
                if (!eql(u8, try historicalString(arena, entry.value), input.id)) return error.InvalidId;
                matched_id = true;
            },
            .scope => if (std.meta.stringToEnum(create.Scope, unquote(entry.value)) == null)
                return error.UnsupportedFrontmatter,
            .type => note_type = std.meta.stringToEnum(create.NoteType, unquote(entry.value)) orelse
                return error.UnsupportedFrontmatter,
            .tags => tags = try historicalTags(arena, entry.value, block.children),
            .source_agent => source_agent = try historicalString(arena, entry.value),
            .created => created = try historicalTimestamp(arena, entry.value),
            .updated => updated = try historicalTimestamp(arena, entry.value),
            .confidence => confidence = try historicalConfidence(entry.value),
        }
    }
    if (!matched_id) return error.InvalidId;

    const body = vault.markdownBody(bytes);
    var note = try create.index(arena, input.disk, location, bytes, body, tags, source_agent orelse "outside", false);
    note.redacted = if (input.before_hash) |hash| !eql(u8, hash, &note.hash) else true;
    return .{
        .note = note,
        .note_type = note_type,
        .source_agent = source_agent,
        .confidence = confidence,
        .created = created,
        .updated = updated,
    };
}

const testing = std.testing;
const fixture_now = "2026-12-08T11:00:00.000Z";
const fixture_created = "2026-12-07T08:30:00.000Z";
const fixture_id = "019f0000-0000-7000-8000-000000000000";
const fixture_meta = "id: " ++ fixture_id ++ "\ntype: fact\nscope: global\ntags:\n  - old\n" ++
    "source_agent: user-a\ncreated: " ++ fixture_created ++ "\nupdated: " ++ fixture_created ++ "\nconfidence: 0.5\n";
const fixture: Input = .{
    .disk = "global/guide.md",
    .id = fixture_id,
    .created = fixture_created,
    .now = fixture_now,
    .before = "---\n" ++ fixture_meta ++ "---\n\n# Old title\n",
    .body = "# New TITLE\n[[Guide#heading|text]][[guide]] [[Other]]\n\n",
    .existing_type = .fact,
    .existing_tags = &.{"old"},
    .existing_source_agent = "user-a",
    .existing_confidence = 0.5,
};

test "restore preserves historical bytes and indexes old metadata from the audited path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = "---\r\nid: \"123\"\r\ntype: decision\r\nscope: global\r\n" ++
        "tags:\r\n  - \"a: b\"\r\n  - 'it''s useful'\r\n  - \"one\\ntwo\"\r\n" ++
        "source_agent: 'former author'\r\ncreated: 1970-01-02\r\nupdated: 1970-01-02T03:00:00+02:00\r\n" ++
        "confidence: 7.5e-1\r\nextra:\r\n  owner: team\r\n---\r\n\r\n# Earlier TITLE\r\n[[Guide#heading|text]]";
    const restored = try restore(arena.allocator(), .{
        .disk = "orgs/Example/projects/Project/notes/guide.md",
        .id = "123",
        .before = bytes,
        .before_hash = "omitted original bytes",
        .recorded_at = 17,
    });
    try testing.expectEqualStrings(bytes, restored.note.bytes);
    try testing.expect(vault.matchesHash(bytes, &restored.note.hash));
    try testing.expect(restored.note.redacted);
    try testing.expectEqual(create.Scope.project, restored.note.scope);
    try testing.expectEqual(create.NoteType.decision, restored.note_type);
    try testing.expectEqualStrings("former author", restored.source_agent.?);
    try testing.expectEqual(@as(?f64, 0.75), restored.confidence);
    try testing.expectEqual(@as(i64, 86_400_000), restored.created);
    try testing.expectEqual(@as(i64, 90_000_000), restored.updated);
    try testing.expectEqualStrings("# Earlier TITLE\r\n[[Guide#heading|text]]", restored.note.indexed_body);
    try testing.expectEqualStrings(restored.note.indexed_body, restored.note.body);
    try testing.expectEqualStrings("Earlier TITLE", restored.note.title);
    try testing.expectEqualStrings("earlier title", restored.note.title_key);
    try testing.expectEqualStrings("guide", restored.note.link_keys[0]);
    try testing.expectEqual(@as(usize, 3), restored.note.tags.len);
    try testing.expectEqualStrings("a: b", restored.note.tags[0]);
    try testing.expectEqualStrings("it's useful", restored.note.tags[1]);
    try testing.expectEqualStrings("one\ntwo", restored.note.tags[2]);
}

test "restore defaults absent metadata and reapplies redaction without exposing history" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fake_key = "AKIAIOSFODNN7EXAMPLE";
    var input: RestoreInput = .{
        .disk = "global/guide.md",
        .id = fixture_id,
        .before = "---\nid: " ++ fixture_id ++ "\n---\n\n# " ++ fake_key,
        .before_hash = null,
        .recorded_at = 42,
    };
    const clean = try restore(arena.allocator(), input);
    try testing.expectEqualStrings("---\nid: " ++ fixture_id ++ "\n---\n\n# [REDACTED:aws-key]", clean.note.bytes);
    try testing.expectEqualStrings("# [REDACTED:aws-key]", clean.note.body);
    try testing.expect(clean.note.redacted);
    try testing.expectEqual(@as(i64, 42), clean.created);
    try testing.expectEqual(clean.created, clean.updated);
    try testing.expectEqual(create.NoteType.fact, clean.note_type);
    try testing.expectEqual(@as(?[]const u8, null), clean.source_agent);
    try testing.expectEqual(@as(?f64, null), clean.confidence);
    try testing.expectEqual(@as(usize, 0), clean.note.tags.len);

    input.before = clean.note.bytes;
    input.before_hash = &clean.note.hash;
    const unchanged = try restore(arena.allocator(), input);
    try testing.expect(!unchanged.note.redacted);
}

test "restore and edit accept scalar flow tags and Zig's extended ISO dates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = "---\nid: " ++ fixture_id ++ "\nscope: global\ntags: [operations, \"on, call\", 'it''s useful']\n" ++
        "created: \"-000001-01-01T00:00:00.000Z\"\nupdated: \"+010000-01-01T00:00:00.000Z\"\n---\n\n# Earlier title\n";
    const restored = try restore(arena.allocator(), .{
        .disk = "global/guide.md",
        .id = fixture_id,
        .before = bytes,
        .before_hash = null,
        .recorded_at = 0,
    });
    try testing.expectEqualStrings(bytes, restored.note.bytes);
    try testing.expectEqual(@as(i64, -62_198_755_200_000), restored.created);
    try testing.expectEqual(@as(i64, 253_402_300_800_000), restored.updated);
    try testing.expectEqual(@as(usize, 3), restored.note.tags.len);
    try testing.expectEqualStrings("on, call", restored.note.tags[1]);
    try testing.expectEqualStrings("it's useful", restored.note.tags[2]);
    const edited = try format(arena.allocator(), .{
        .disk = "global/guide.md",
        .id = fixture_id,
        .created = "-000001-01-01T00:00:00.000Z",
        .now = fixture_now,
        .before = bytes,
        .body = "# New body",
        .existing_type = .fact,
        .existing_tags = restored.note.tags,
        .existing_source_agent = null,
        .existing_confidence = null,
    });
    try testing.expect(std.mem.find(u8, edited.note.bytes, "tags: [operations, \"on, call\", 'it''s useful']") != null);
}

test "restore rejects identity changes and ambiguous or unsafe history" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var input: RestoreInput = .{
        .disk = "global/guide.md",
        .id = fixture_id,
        .before = "---\nid: mismatched\n---\n# Earlier title",
        .before_hash = null,
        .recorded_at = 42,
    };
    try testing.expectError(error.InvalidId, restore(arena.allocator(), input));
    input.before = "# Markdown with no ID";
    try testing.expectError(error.InvalidId, restore(arena.allocator(), input));
    for ([_][]const u8{
        "\"id\": duplicated\n",
        "tags: [inline, [list]]\n",
        "tags:\n  - item # ambiguous\n",
        "created: 2026-02-29\n",
        "updated: 2026-12-08T11:00:00.000\n",
        "confidence: 0x1p-1\n",
        "extra: &alias value\n",
        "extra: |-\n  multiline\n",
        "extra:\n  TRUE: first\n  \"true\": second\n",
        "source_agent: \"\\x41KIAIOSFODNN7EXAMPLE\"\n",
        "tags:\n  - \"\\x41KIAIOSFODNN7EXAMPLE\"\n",
    }) |unsupported| {
        const prefix = "---\nid: " ++ fixture_id ++ "\n";
        input.before = try std.mem.concat(arena.allocator(), u8, &.{ prefix, unsupported, "---\n" });
        try testing.expectError(error.UnsupportedFrontmatter, restore(arena.allocator(), input));
    }
}

test "edit keeps exact unknown metadata and reindexes the canonical body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const extra = "# hand-curated metadata\r\n" ++
        "nested:\r\n  owner: \"Team A\"\r\n  kinds:\r\n    - general\r\n    - two\r\n" ++
        "\"__proto__\": preserve\r\n";
    var input = fixture;
    input.before = "---\n" ++ fixture_meta ++ extra ++ "---\n\n# Old title\n";
    input.note_type = .decision;
    input.tags = &.{ "new", "a: b" };
    input.confidence = 0.75;
    const updated = try format(arena.allocator(), input);
    const expected = "---\nid: " ++ fixture_id ++ "\ntype: decision\nscope: global\ntags:\n  - new\n  - \"a: b\"\n" ++
        "source_agent: user-a\ncreated: " ++ fixture_created ++ "\nupdated: " ++ fixture_now ++ "\nconfidence: 0.75\n" ++
        extra ++ "---\n\n" ++ fixture.body[0 .. fixture.body.len - 1];
    try testing.expectEqualStrings(expected, updated.note.bytes);
    try testing.expect(vault.matchesHash(expected, &updated.note.hash));
    try testing.expectEqualStrings(fixture.body[0 .. fixture.body.len - 1], updated.note.indexed_body);
    try testing.expectEqualStrings("New TITLE", updated.note.title);
    try testing.expectEqualStrings("new title", updated.note.title_key);
    try testing.expectEqualStrings("guide", updated.note.slug);
    try testing.expectEqualStrings("guide", updated.note.link_keys[0]);
    try testing.expectEqualStrings("other", updated.note.link_keys[1]);
    try testing.expectEqual(@as(usize, 2), updated.note.link_keys.len);
    try testing.expectEqual(create.NoteType.decision, updated.note_type);
    try testing.expectEqualStrings("a: b", updated.note.tags[1]);
    try testing.expectEqualStrings("user-a", updated.source_agent.?);
    try testing.expectEqual(@as(?f64, 0.75), updated.confidence);
    try testing.expect(!updated.note.redacted);
}

test "edit uses trusted identity and timestamps and redacts new values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fake_key = "AKIAIOSFODNN7EXAMPLE";
    var input = fixture;
    input.id = "123";
    input.disk = "orgs/Example/projects/Project/notes/guide.md";
    input.before = "---\nid: 123" ++ fixture_meta["id: ".len + fixture_id.len ..] ++ "---\n\n# Old title\n";
    input.body = fake_key;
    input.tags = &.{ fake_key, "x\n---\nscope: agent" };
    const updated = try format(arena.allocator(), input);
    try testing.expectEqual(create.Scope.project, updated.note.scope);
    try testing.expectEqualStrings("guide", updated.note.title);
    try testing.expectEqualStrings("guide", updated.note.slug);
    try testing.expect(std.mem.find(u8, updated.note.bytes, "\nid: \"123\"\ntype: fact\nscope: project\n") != null);
    try testing.expect(std.mem.find(u8, updated.note.bytes, "\nupdated: " ++ fixture_now ++ "\n") != null);
    try testing.expect(std.mem.find(u8, updated.note.bytes, fake_key) == null);
    try testing.expect(std.mem.find(u8, updated.note.bytes, "\"x\\n---\\nscope: agent\"") != null);
    try testing.expectEqualStrings("[REDACTED:aws-key]", updated.note.body);
    try testing.expectEqualStrings("[REDACTED:aws-key]", updated.note.tags[0]);
    try testing.expect(updated.note.redacted);
}

test "edit rejects ambiguous frontmatter and unsafe raw strings without rewriting" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const extras = [_][]const u8{
        "nested: {owner: team}\n",
        "nested: &a\n  enabled: true\n",
        "nested: >\n  bearer\n  split-secret\n",
        "nested: \"AKIAIOSFODNN7EXAMPL\\x45\"\n",
        "nested:\n  nested_key: AKIAIOSFODNN7EXAMPLE\n",
        "nested:\n  token: opaque-credential\n",
        "nested: first value\n  second line\n",
        "nested:\n  key: first\n  \"key\": duplicate\n",
        "nested:\n  - value\n  key: unexpected\n",
        "\"id\": duplicate\n",
        "nested: note\nnot-yaml\n",
    };
    var input = fixture;
    for (extras) |extra| {
        input.before = try std.mem.concat(arena.allocator(), u8, &.{ "---\n", fixture_meta, extra, "---\n" });
        try testing.expectError(error.UnsupportedFrontmatter, format(arena.allocator(), input));
    }
    input.before = "---\n" ++ fixture_meta ++ "---not-a-delimiter\n";
    try testing.expectError(error.UnsupportedFrontmatter, format(arena.allocator(), input));
}

test "body-only edit writes required metadata and preserves absent optional fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var input = fixture;
    input.before = "# Existing body without metadata\n";
    input.existing_tags = &.{};
    input.existing_source_agent = null;
    input.existing_confidence = null;
    const updated = try format(arena.allocator(), input);
    const expected = "---\nid: " ++ fixture_id ++ "\nscope: global\ntags: []\ncreated: " ++ fixture_created ++
        "\nupdated: " ++ fixture_now ++ "\n---\n\n" ++ fixture.body[0 .. fixture.body.len - 1];
    try testing.expectEqualStrings(expected, updated.note.bytes);
    try testing.expectEqual(@as(?[]const u8, null), updated.source_agent);
    try testing.expectEqual(@as(?f64, null), updated.confidence);
    try testing.expectEqual(create.NoteType.fact, updated.note_type);
}

test "replica projection preserves canonical Bun escapes, nested extras and note metadata" {
    const bytes =
        \\---
        \\id: shared-note
        \\type: decision
        \\scope: org
        \\tags:
        \\  - a\b
        \\  - ""
        \\  - "true"
        \\source_agent: ""
        \\created: 2026-02-01
        \\confidence: 0.5
        \\summary: "line one\nline two"
        \\nested:
        \\  spaced key: "X: answer"
        \\  array:
        \\    - test: "1"
        \\    - foo: x\y
        \\    - - q
        \\      - w
        \\"colon: space": ok
        \\"two\nlines": key
        \\---
        \\
        \\# Shared title
        \\[[Other]]
    ++ "\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const input = replicaFixture(bytes);
    const result = try restoreReplica(alloc, input);
    try testing.expectEqualStrings(bytes, result.note.bytes);
    try testing.expectEqualStrings(input.before_hash.?, &result.note.hash);
    try testing.expectEqualStrings("Shared title", result.note.title);
    try testing.expectEqualStrings("other", result.note.link_keys[0]);
    try testing.expectEqual(.project, result.note.scope);
    try testing.expectEqual(.decision, result.note_type);
    try testing.expectEqualDeep(&[_][]const u8{ "a\\b", "", "true" }, result.note.tags);
    try testing.expectEqualStrings("", result.source_agent.?);
    try testing.expectEqual(@as(?f64, 0.5), result.confidence);
    try testing.expectEqual(@as(i64, 1_769_904_000_000), result.created);
    try testing.expectEqual(input.recorded_at, result.updated);
    try testing.expect(!result.note.redacted);
    try testing.expectError(error.UnsupportedFrontmatter, restore(alloc, input));
}

test "replica projection applies Bun fallbacks and rejects mismatched identity, path, hash or required redaction" {
    const bytes =
        \\---
        \\id: shared-note
        \\type: invalid-type
        \\scope: false
        \\tags:
        \\  - valid
        \\  - 42
        \\source_agent:
        \\  unsupported: []
        \\created: yesterday
        \\updated: 42
        \\confidence: "0.5"
        \\---
        \\
        \\# Shared
    ++ "\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var input = replicaFixture(bytes);
    const result = try restoreReplica(alloc, input);
    try testing.expectEqual(.fact, result.note_type);
    try testing.expectEqual(@as(usize, 0), result.note.tags.len);
    try testing.expectEqual(@as(?[]const u8, null), result.source_agent);
    try testing.expectEqual(@as(?f64, null), result.confidence);
    try testing.expectEqual(input.recorded_at, result.created);
    try testing.expectEqual(input.recorded_at, result.updated);

    input.id = "other-note";
    try testing.expectError(error.InvalidId, restoreReplica(alloc, input));
    input = replicaFixture(bytes);
    input.disk = "global/shared.md";
    try testing.expectError(error.InvalidNotePath, restoreReplica(alloc, input));
    input = replicaFixture(bytes);
    input.before_hash = "bad";
    try testing.expectError(error.InvalidHash, restoreReplica(alloc, input));
    input = replicaFixture("---\nid: shared-note\n\"i\\x64\": other-note\n---\n\n# Shared\n");
    try testing.expectError(error.UnsupportedFrontmatter, restoreReplica(alloc, input));
    input = replicaFixture("---\nid: shared-note\n\"<<\":\n  id: other-note\n---\n\n# Shared\n");
    try testing.expectError(error.UnsupportedFrontmatter, restoreReplica(alloc, input));
    input = replicaFixture("---\nid: shared-note\nsummary: \"sk\\x2dXXXXXXXXXXXXXXXXXXXX\"\n---\n\n# Shared\n");
    try testing.expectError(error.ReplicaRedactionRequired, restoreReplica(alloc, input));
    input = replicaFixture("---\nid: shared-note\ntags: [ok, \"sk\\x2dXXXXXXXXXXXXXXXXXXXX\"]\n---\n\n# Shared\n");
    try testing.expectError(error.ReplicaRedactionRequired, restoreReplica(alloc, input));
    input = replicaFixture("---\nid: shared-note\n---\n\ntoken: synthetic-value\n");
    try testing.expectError(error.ReplicaRedactionRequired, restoreReplica(alloc, input));
}

fn replicaFixture(comptime bytes: []const u8) RestoreInput {
    const hash = comptime blk: {
        @setEvalBranchQuota(20_000);
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        break :blk std.fmt.bytesToHex(digest, .lower);
    };
    return .{
        .disk = "orgs/source/projects/project/shared.md",
        .id = "shared-note",
        .before = bytes,
        .before_hash = &hash,
        .recorded_at = 17,
    };
}
