const std = @import("std");

const Allocator = std.mem.Allocator;
pub const Parsed = struct { handles: []const []const u8, task_numbers: []const i64 };

fn isDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn isLower(byte: u8) bool {
    return byte >= 'a' and byte <= 'z';
}

fn isWord(byte: u8) bool {
    return isDigit(byte) or isLower(byte) or (byte >= 'A' and byte <= 'Z') or byte == '_';
}

fn isMentionLeft(byte: u8) bool {
    return isDigit(byte) or isLower(byte) or (byte >= 'A' and byte <= 'Z') or byte == '_' or byte == '@' or byte == '.' or byte == '-';
}

fn isMentionRight(byte: u8) bool {
    return isDigit(byte) or isLower(byte) or byte == '_' or byte == '-';
}

fn closedFenceEnd(body: []const u8, start: usize) ?usize {
    var cursor = start + 3;
    while (cursor + 2 < body.len) : (cursor += 1) {
        if (body[cursor] == '`' and body[cursor + 1] == '`' and body[cursor + 2] == '`') return cursor + 3;
    }
    return null;
}

fn inlineEnd(body: []const u8, start: usize) ?usize {
    var cursor = start + 1;
    while (cursor < body.len and body[cursor] != '\n') : (cursor += 1) {
        if (body[cursor] == '`') return cursor + 1;
    }
    return null;
}

fn withoutClosedCode(arena: Allocator, body: []const u8) ![]const u8 {
    var clean = try std.ArrayList(u8).initCapacity(arena, body.len);
    var cursor: usize = 0;
    while (cursor < body.len) {
        if (body[cursor] == '`') {
            if (cursor + 2 < body.len and body[cursor + 1] == '`' and body[cursor + 2] == '`') {
                if (closedFenceEnd(body, cursor)) |end| {
                    try clean.append(arena, ' ');
                    cursor = end;
                    continue;
                }
            }
            if (inlineEnd(body, cursor)) |end| {
                try clean.append(arena, ' ');
                cursor = end;
                continue;
            }
        }
        try clean.append(arena, body[cursor]);
        cursor += 1;
    }
    return clean.items;
}

pub fn parseMessage(arena: Allocator, body: []const u8) !Parsed {
    const text = try withoutClosedCode(arena, body);
    var handles: std.ArrayList([]const u8) = .empty;
    var task_numbers: std.ArrayList(i64) = .empty;
    var seen_handles = std.StringHashMap(void).init(arena);
    var seen_tasks = std.AutoHashMap(i64, void).init(arena);

    var cursor: usize = 0;
    while (cursor < text.len) {
        if (text[cursor] == '@' and (cursor == 0 or !isMentionLeft(text[cursor - 1]))) {
            const start = cursor + 1;
            if (start < text.len and (isLower(text[start]) or isDigit(text[start]))) {
                var end = start + 1;
                while (end < text.len and end - start < 32 and (isLower(text[end]) or isDigit(text[end]) or text[end] == '_' or text[end] == '-')) : (end += 1) {}
                if (end - start >= 2 and (end == text.len or !isMentionRight(text[end]))) {
                    const handle = text[start..end];
                    const entry = try seen_handles.getOrPut(handle);
                    if (!entry.found_existing) try handles.append(arena, handle);
                    cursor = end;
                    continue;
                }
            }
        }

        if (text[cursor] == '#' and (cursor == 0 or (!isWord(text[cursor - 1]) and text[cursor - 1] != '&'))) {
            const start = cursor + 1;
            var end = start;
            while (end < text.len and isDigit(text[end]) and end - start < 9) : (end += 1) {}
            if (end > start and (end == text.len or !isWord(text[end]))) {
                const number = std.fmt.parseInt(i64, text[start..end], 10) catch unreachable;
                const entry = try seen_tasks.getOrPut(number);
                if (!entry.found_existing) try task_numbers.append(arena, number);
                cursor = end;
                continue;
            }
        }
        cursor += 1;
    }
    return .{ .handles = handles.items, .task_numbers = task_numbers.items };
}

test "chat parse: matches TypeScript code, mention, and task token boundaries" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseMessage(arena_state.allocator(), "email a@bob.io, (@ab) @ab @ab-c @AB @xyZ @toolong_123456789012345678901234567890123 @a @foo.bar @-aa @éaa `@no #12` ```@hidden #13``` #000 #4 #000 #1234567890 &#5 x#6 #7x 😀@ok😀 😀#8😀");
    const expected_handles = [_][]const u8{ "ab", "ab-c", "xy", "foo", "ok" };
    try testing.expectEqual(expected_handles.len, parsed.handles.len);
    for (expected_handles, parsed.handles) |expected, actual| try testing.expectEqualStrings(expected, actual);
    try testing.expectEqualSlices(i64, &.{ 0, 4, 8 }, parsed.task_numbers);
}

test "chat parse: keeps unclosed code and replaces only closed spans" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseMessage(arena_state.allocator(), "`@one` @two ```@three``` `unclosed @four");
    try testing.expectEqual(@as(usize, 2), parsed.handles.len);
    try testing.expectEqualStrings("two", parsed.handles[0]);
    try testing.expectEqualStrings("four", parsed.handles[1]);
}

test "chat parse: matches existing TypeScript parser examples" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const direct = try parseMessage(arena, "@codex please fix #12");
    try testing.expectEqual(@as(usize, 1), direct.handles.len);
    try testing.expectEqualStrings("codex", direct.handles[0]);
    try testing.expectEqualSlices(i64, &.{12}, direct.task_numbers);
    const email = try parseMessage(arena, "write to a@b.com");
    try testing.expectEqual(@as(usize, 0), email.handles.len);
    const code = try parseMessage(arena, "`@x` and `#5`");
    try testing.expectEqual(@as(usize, 0), code.handles.len);
    try testing.expectEqual(@as(usize, 0), code.task_numbers.len);
    const fence = try parseMessage(arena, "```\n@x #5\n```\n@yy");
    try testing.expectEqual(@as(usize, 1), fence.handles.len);
    try testing.expectEqualStrings("yy", fence.handles[0]);
    try testing.expectEqual(@as(usize, 0), fence.task_numbers.len);
    const duplicates = try parseMessage(arena, "@bob, @bob! #3 #3.");
    try testing.expectEqual(@as(usize, 1), duplicates.handles.len);
    try testing.expectEqualStrings("bob", duplicates.handles[0]);
    try testing.expectEqualSlices(i64, &.{3}, duplicates.task_numbers);
    const attached = try parseMessage(arena, "@a abc#4 &#39;");
    try testing.expectEqual(@as(usize, 0), attached.handles.len);
    try testing.expectEqual(@as(usize, 0), attached.task_numbers.len);
}
