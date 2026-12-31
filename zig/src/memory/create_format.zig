const std = @import("std");
const vault = @import("vault.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const text = @import("../logs/text.zig");
const jsTrim = @import("../parity.zig").jsTrim;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const NoteType = enum { lesson, fact, decision, howto, reference };
pub const Scope = std.meta.Tag(vault.Location);

pub const Input = struct {
    disk: []const u8,
    id: []const u8,
    source_agent: []const u8,
    now: []const u8,
    body: []const u8,
    tags: []const []const u8 = &.{},
    note_type: NoteType = .fact,
    confidence: f64 = 0.5,
};

pub const Formatted = struct {
    body: []const u8,
    indexed_body: []const u8,
    title: []const u8,
    tags: []const []const u8,
    source_agent: []const u8,
    scope: Scope,
    bytes: []const u8,
    hash: [64]u8,
    slug: []const u8,
    title_key: []const u8,
    link_keys: []const []const u8,
    redacted: bool,
};

pub fn format(arena: Allocator, input: Input) !Formatted {
    const location = vault.locate(input.disk) orelse return error.InvalidNotePath;
    if (!validId(input.id)) return error.InvalidId;
    if (!(input.confidence >= 0 and input.confidence <= 1)) return error.InvalidConfidence;
    if (!std.unicode.utf8ValidateSlice(input.now)) return error.InvalidUtf8;

    var redacted = false;
    const body = try scrub(arena, input.body, &redacted);
    const actor = try scrub(arena, input.source_agent, &redacted);
    const tags = try arena.alloc([]const u8, input.tags.len);
    for (tags, input.tags) |*tag, raw| tag.* = try scrub(arena, raw, &redacted);
    const bytes = try serialize(arena, input, location, tags, actor, body);
    return index(arena, input.disk, location, bytes, body, tags, actor, redacted);
}

pub fn index(
    arena: Allocator,
    disk: []const u8,
    location: vault.Location,
    bytes: []const u8,
    body: []const u8,
    tags: []const []const u8,
    actor: []const u8,
    redacted: bool,
) !Formatted {
    const indexed_body = vault.markdownBody(bytes);
    const visible_body = try stripFences(arena, indexed_body);
    const basename = std.fs.path.basename(disk);
    const slug = try arena.dupe(u8, basename[0 .. basename.len - ".md".len]);
    const title = heading(visible_body) orelse slug;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return .{
        .body = body,
        .indexed_body = indexed_body,
        .title = title,
        .tags = tags,
        .source_agent = actor,
        .scope = std.meta.activeTag(location),
        .bytes = bytes,
        .hash = std.fmt.bytesToHex(digest, .lower),
        .slug = slug,
        .title_key = try lowerKey(arena, title),
        .link_keys = try links(arena, visible_body),
        .redacted = redacted,
    };
}

pub fn validId(value: []const u8) bool {
    if (value.len == 0 or value.len > 64 or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value[1..]) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

pub fn scrub(arena: Allocator, raw: []const u8, redacted: *bool) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
    const clean = try redact(arena, raw);
    redacted.* = redacted.* or !std.mem.eql(u8, clean, raw);
    return clean;
}

fn serialize(arena: Allocator, input: Input, location: vault.Location, tags: []const []const u8, actor: []const u8, body: []const u8) ![]const u8 {
    var output: Writer.Allocating = .init(arena);
    errdefer output.deinit();
    const out = &output.writer;
    try out.writeAll("---\nid: ");
    try yamlScalar(out, input.id);
    try out.print("\ntype: {s}\nscope: {s}\ntags:", .{ @tagName(input.note_type), @tagName(location) });
    try yamlTags(out, tags);
    try out.writeAll("\nsource_agent: ");
    try yamlScalar(out, actor);
    try out.writeAll("\ncreated: ");
    try yamlScalar(out, input.now);
    try out.writeAll("\nupdated: ");
    try yamlScalar(out, input.now);
    try out.writeAll("\nconfidence: ");
    try yamlConfidence(out, input.confidence);
    try out.writeByte('\n');
    try writeBody(out, body);
    return output.toOwnedSlice();
}

pub fn yamlTags(out: *Writer, tags: []const []const u8) Writer.Error!void {
    if (tags.len == 0) try out.writeAll(" []");
    for (tags) |tag| {
        try out.writeAll("\n  - ");
        try yamlScalar(out, tag);
    }
}

pub fn yamlConfidence(out: *Writer, confidence: f64) Writer.Error!void {
    if (confidence == 0) {
        try out.writeAll(if (std.math.signbit(confidence)) "-0" else "+0");
    } else if (confidence < 0.000001) {
        try out.print("{e}", .{confidence});
    } else {
        try out.print("{d}", .{confidence});
    }
}

pub fn writeBody(out: *Writer, body: []const u8) Writer.Error!void {
    try out.writeAll("---\n\n");
    try out.writeAll(std.mem.trimEnd(u8, body, "\n"));
    try out.writeByte('\n');
}

pub fn yamlScalar(out: *Writer, value: []const u8) Writer.Error!void {
    if (plainScalar(value)) return out.writeAll(value);
    try out.writeByte('"');
    var it = (std.unicode.Utf8View.init(value) catch unreachable).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch unreachable;
        switch (cp) {
            0 => try out.writeAll("\\0"),
            '\x07' => try out.writeAll("\\a"),
            '\x08' => try out.writeAll("\\b"),
            '\t' => try out.writeAll("\\t"),
            '\n' => try out.writeAll("\\n"),
            '\x0b' => try out.writeAll("\\v"),
            '\x0c' => try out.writeAll("\\f"),
            '\r' => try out.writeAll("\\r"),
            '\x1b' => try out.writeAll("\\e"),
            '\\', '"' => try out.writeAll(&.{ '\\', @intCast(cp) }),
            0x85 => try out.writeAll("\\N"),
            0xa0 => try out.writeAll("\\_"),
            0x2028 => try out.writeAll("\\L"),
            0x2029 => try out.writeAll("\\P"),
            else => if (cp < 32 or cp == 0x7f)
                try out.print("\\x{x:0>2}", .{cp})
            else
                try out.writeAll(slice),
        }
    }
    try out.writeByte('"');
}

fn plainScalar(value: []const u8) bool {
    if (value.len == 0 or jsTrim(value).len != value.len) return false;
    if (std.mem.findScalar(u8, "-?:!&*|>%@", value[0]) != null or value[value.len - 1] == ':') return false;
    if (std.mem.findAny(u8, value, "\"'[]{},#`") != null or std.mem.find(u8, value, ": ") != null) return false;
    for (value) |ch| if (ch < 32 or ch == 0x7f) return false;
    for ([_][]const u8{ "\u{85}", "\u{2028}", "\u{2029}" }) |line_sep| {
        if (std.mem.find(u8, value, line_sep) != null) return false;
    }
    for ([_][]const u8{ "~", "...", "null", "y", "n", "yes", "no", "on", "off", "true", "false", ".nan", ".inf", "inf", "nan" }) |word| {
        if (std.ascii.eqlIgnoreCase(value, word)) return false;
    }
    if (std.fmt.parseFloat(f64, value)) |_| return false else |_| {}
    if (std.ascii.isDigit(value[0]) and std.ascii.toLower(value[value.len - 1]) == 'e') {
        if (std.fmt.parseFloat(f64, value[0 .. value.len - 1])) |_| return false else |_| {}
    }
    if (std.fmt.parseInt(u64, value, 0)) |_| return false else |_| {}
    return true;
}

fn stripFences(arena: Allocator, body: []const u8) ![]const u8 {
    var rest = body;
    var out: std.ArrayList(u8) = .empty;
    while (std.mem.find(u8, rest, "```")) |open| {
        const after_open = rest[open + 3 ..];
        const close = std.mem.find(u8, after_open, "```") orelse break;
        try out.appendSlice(arena, rest[0..open]);
        rest = after_open[close + 3 ..];
    }
    if (rest.len == body.len) return body;
    try out.appendSlice(arena, rest);
    return out.toOwnedSlice(arena);
}

fn heading(body: []const u8) ?[]const u8 {
    var start: usize = 0;
    for (body, 0..) |ch, i| {
        const separator: usize = switch (ch) {
            '\r', '\n' => 1,
            0xe2 => if (std.mem.startsWith(u8, body[i..], "\u{2028}") or
                std.mem.startsWith(u8, body[i..], "\u{2029}")) 3 else 0,
            else => 0,
        };
        if (separator == 0) continue;
        if (i >= start) {
            if (headingLine(body[start..i])) |title| return title;
            start = i + separator;
        }
    }
    return headingLine(body[start..]);
}

fn headingLine(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "# ") or line.len < 3) return null;
    var first: usize = 2;
    while (first + 1 < line.len and line[first] == ' ') first += 1;
    var end = line.len;
    while (end > first) {
        var tail = end - 1;
        while (tail > first and line[tail] & 0xc0 == 0x80) tail -= 1;
        if (tail == first or jsTrim(line[tail..end]).len != 0) break;
        end = tail;
    }
    return line[first..end];
}

fn lowerKey(arena: Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, value.len);
    var it = (std.unicode.Utf8View.init(value) catch unreachable).iterator();
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            0x0130 => try out.appendSlice(arena, "i\u{0307}"),
            0x212a => try out.append(arena, 'k'),
            else => try text.appendUtf8(&out, arena, text.lowerCp(cp)),
        }
    }
    return out.toOwnedSlice(arena);
}

fn links(arena: Allocator, body: []const u8) ![]const []const u8 {
    var found: std.StringHashMapUnmanaged(void) = .empty;
    defer found.deinit(arena);
    var out: std.ArrayList([]const u8) = .empty;
    var rest = body;
    while (std.mem.find(u8, rest, "[[")) |open| {
        const candidate = rest[open + 2 ..];
        const delim = std.mem.findAny(u8, candidate, "]|") orelse break;
        const close = if (candidate[delim] == '|')
            std.mem.findScalarPos(u8, candidate, delim + 1, ']') orelse break
        else
            delim;
        if (delim == 0 or !std.mem.startsWith(u8, candidate[close..], "]]")) {
            rest = candidate[delim + 1 ..];
            continue;
        }
        rest = candidate[close + 2 ..];
        const target = candidate[0..delim];
        const anchor = std.mem.findScalar(u8, target, '#') orelse target.len;
        const name = jsTrim(target[0..anchor]);
        if (name.len == 0) continue;
        const key = try lowerKey(arena, name);
        const entry = try found.getOrPut(arena, key);
        if (entry.found_existing) {
            arena.free(key);
        } else {
            try out.append(arena, key);
        }
    }
    return out.toOwnedSlice(arena);
}

const testing = std.testing;
const fixture_now = "2026-12-08T11:00:00.000Z";
const fixture_id = "019f0000-0000-7000-8000-000000000000";

test "create format matches Bun bytes, hash, and ASCII index metadata" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const body = "```\n# Hidden\n[[Hidden Link]]\n```\n# Example TITLE  \n[[Good_Link#section|ignored]][[good_link]] [[ Other ]]\n\n";
    const formatted = try format(allocator, .{
        .disk = "orgs/Example/projects/Project/notes/new.md",
        .id = fixture_id,
        .source_agent = "u-xy",
        .now = fixture_now,
        .body = body,
        .tags = &.{ "simple", "true", "a: b", "multi\nline", "---", "quote\"", "back\\slash" },
    });
    const expected = "---\nid: " ++ fixture_id ++ "\ntype: fact\nscope: project\ntags:\n" ++
        "  - simple\n  - \"true\"\n  - \"a: b\"\n  - \"multi\\nline\"\n  - \"---\"\n  - \"quote\\\"\"\n  - back\\slash\n" ++
        "source_agent: u-xy\ncreated: " ++ fixture_now ++ "\nupdated: " ++ fixture_now ++ "\nconfidence: 0.5\n---\n\n" ++
        body[0 .. body.len - 1];
    try testing.expectEqualStrings(expected, formatted.bytes);
    try testing.expectEqualStrings("b85e37f7da80e2b77ea44b8fad68cf6cd7e9bcbbe98eae0d7026b3a2d044a7ed", &formatted.hash);
    try testing.expectEqualStrings(body, formatted.body);
    try testing.expectEqualStrings(body[0 .. body.len - 1], formatted.indexed_body);
    try testing.expectEqualStrings("Example TITLE", formatted.title);
    try testing.expectEqualStrings("example title", formatted.title_key);
    try testing.expectEqualStrings("new", formatted.slug);
    try testing.expectEqual(Scope.project, formatted.scope);
    try testing.expectEqual(@as(usize, 2), formatted.link_keys.len);
    try testing.expectEqualStrings("good_link", formatted.link_keys[0]);
    try testing.expectEqualStrings("other", formatted.link_keys[1]);
    try testing.expect(!formatted.redacted);
}

test "create format sanitizes body, actor, and tags before encoding or indexing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fake_key = "AKIAIOSFODNN7EXAMPLE";
    const formatted = try format(arena.allocator(), .{
        .disk = "global/plain-name.md",
        .id = fixture_id,
        .source_agent = fake_key,
        .now = fixture_now,
        .body = fake_key,
        .tags = &.{ fake_key, "tag\n---\ntype: lesson" },
        .confidence = 0,
    });
    try testing.expect(formatted.redacted);
    try testing.expectEqualStrings("[REDACTED:aws-key]", formatted.body);
    try testing.expectEqualStrings("[REDACTED:aws-key]", formatted.source_agent);
    try testing.expectEqualStrings("[REDACTED:aws-key]", formatted.tags[0]);
    try testing.expectEqualStrings("plain-name", formatted.title);
    try testing.expect(std.mem.find(u8, formatted.bytes, fake_key) == null);
    try testing.expect(std.mem.find(u8, formatted.bytes, "\"tag\\n---\\ntype: lesson\"") != null);
    try testing.expect(std.mem.find(u8, formatted.bytes, "\nconfidence: +0\n") != null);
}

test "create format validates input and preserves Unicode text with approximate lookup keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var input: Input = .{
        .disk = "global/../outside.md",
        .id = fixture_id,
        .source_agent = "u-xy",
        .now = fixture_now,
        .body = "#  Ė City\u{2028}[[E\u{0307}]] [[É]] [[#anchor]] [[|no target]]",
        .confidence = 1e-7,
    };
    try testing.expectError(error.InvalidNotePath, format(allocator, input));
    input.disk = "global/new.md";
    const finished = try format(allocator, input);
    try testing.expectEqualStrings("Ė City", finished.title);
    try testing.expectEqualStrings("ė city", finished.title_key);
    try testing.expectEqual(@as(usize, 2), finished.link_keys.len);
    try testing.expectEqualStrings("e\u{0307}", finished.link_keys[0]);
    try testing.expectEqualStrings("é", finished.link_keys[1]);
    try testing.expect(std.mem.find(u8, finished.bytes, "\nconfidence: 1e-7\n") != null);
    input.confidence = std.math.nan(f64);
    try testing.expectError(error.InvalidConfidence, format(allocator, input));
    input.confidence = 1;
    input.body = "\xff";
    try testing.expectError(error.InvalidUtf8, format(allocator, input));
}

test "create format writes canonical empty tags and one final newline" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const formatted = try format(arena.allocator(), .{
        .disk = "orgs/Example/agents/U/sub/empty.md",
        .id = fixture_id,
        .source_agent = "u-xy",
        .now = fixture_now,
        .body = "",
        .note_type = .howto,
        .confidence = 1,
    });
    const expected = "---\nid: " ++ fixture_id ++ "\ntype: howto\nscope: agent\ntags: []\nsource_agent: u-xy\ncreated: " ++
        fixture_now ++ "\nupdated: " ++ fixture_now ++ "\nconfidence: 1\n---\n\n\n";
    try testing.expectEqualStrings(expected, formatted.bytes);
    try testing.expectEqualStrings("", formatted.body);
    try testing.expectEqualStrings("\n", formatted.indexed_body);
    try testing.expectEqualStrings("empty", formatted.title);
    try testing.expectEqual(@as(usize, 0), formatted.link_keys.len);
}
