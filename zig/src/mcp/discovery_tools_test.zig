const std = @import("std");
const discovery = @import("discovery_tools.zig");
const testing = std.testing;

test "mcp discovery tools: actual Bun matcher fixtures agree on the embedded catalog" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const Fixture = struct { query: []const u8, names: []const []const u8 };
    const fixtures = try std.json.parseFromSliceLeaky([]const Fixture, gpa, @embedFile("discovery_tools_fixtures.json"), .{});
    for (fixtures) |fixture| {
        const matches = try discovery.search(gpa, fixture.query, null);
        try testing.expectEqual(fixture.names.len, matches.len);
        for (fixture.names, matches) |expected, actual| try testing.expectEqualStrings(expected, actual.name);
    }
}

test "mcp discovery tools: ranking deduplicates query terms and respects exposed names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const first = try discovery.search(gpa, "board", null);
    const repeated = try discovery.search(gpa, "BOARD board !! board", null);
    try testing.expect(first.len > 0 and first.len <= 8);
    try testing.expectEqualStrings("board_list", first[0].name);
    try testing.expectEqual(first.len, repeated.len);
    for (first, repeated) |left, right| try testing.expectEqualDeep(left, right);
    try testing.expectEqual(@as(usize, 0), (try discovery.search(gpa, "+++", null)).len);
    const local = try discovery.search(gpa, "board", &.{"board_list"});
    try testing.expectEqual(@as(usize, 1), local.len);
    try testing.expectEqualStrings("board_list", local[0].name);
    try testing.expectEqual(@as(usize, 0), (try discovery.search(gpa, "board", &.{})).len);
}

test "mcp discovery tools: exact descriptions preserve wire schema and hide scopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const schema = (try discovery.describe(gpa, "report", null)).?;
    try testing.expectEqualStrings("report", schema.object.get("name").?.string);
    try testing.expect(schema.object.get("description") != null);
    try testing.expect(schema.object.get("inputSchema") != null);
    try testing.expect(schema.object.get("scope") == null);
    try testing.expect(schema.object.get("candidate_scope") == null);
    try testing.expect(try discovery.describe(gpa, "REPORT", null) == null);
    try testing.expect(try discovery.describe(gpa, "external_tool", null) == null);
    try testing.expect(try discovery.describe(gpa, "report", &.{"whoami"}) == null);
}

test "mcp discovery tools: actual SDK wrapper validation and delegation fixtures" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const fixtures = try std.json.parseFromSliceLeaky(std.json.Value, gpa, @embedFile("discovery_rpc_fixtures.json"), .{});
    for (fixtures.array.items) |fixture| {
        const request = fixture.object.get("request").?.object;
        const prepared = (try discovery.prepare(gpa, request.get("name").?.string, request.get("arguments"), null)).?;
        if (fixture.object.get("delegated")) |delegated| {
            try testing.expect(prepared == .call);
            try testing.expectEqualStrings(delegated.object.get("name").?.string, prepared.call.name);
            const expected = fixture.object.get("delegated_json").?.string;
            const actual = try @import("../runtimes/job_json.zig").encode(gpa, prepared.call.arguments);
            try testing.expectEqualStrings(expected, actual);
            for (fixture.object.get("delegated_numbers").?.array.items) |numeric| {
                var value = prepared.call.arguments;
                for (numeric.object.get("path").?.array.items) |key| {
                    value = if (value == .object) value.object.get(key.string).? else value.array.items[try std.fmt.parseInt(usize, key.string, 10)];
                }
                const number: f64 = if (value == .integer) @floatFromInt(value.integer) else value.float;
                const bits: u64 = @bitCast(number);
                try testing.expectEqual(try std.fmt.parseInt(u64, numeric.object.get("bits").?.string, 16), bits);
            }
        } else {
            try testing.expect(prepared == .reply);
            const reply = fixture.object.get("reply").?.object;
            const expected = reply.get("content").?.array.items[0].object.get("text").?.string;
            try testing.expectEqualStrings(expected, prepared.reply.text);
            try testing.expectEqual(if (reply.get("isError")) |flag| flag.bool else false, prepared.reply.is_error);
        }
    }
}

test "mcp discovery tools: wrappers cannot delegate unknown names or replace inner validation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const missing = try std.json.parseFromSliceLeaky(std.json.Value, gpa, "{\"name\":\"whoami\",\"arguments_json\":\"{}\"}", .{});
    try testing.expect(try discovery.prepare(gpa, "whoami", missing, null) == null);
    const invocation = (try discovery.prepare(gpa, "call_tool", missing, &.{})).?;
    try testing.expect(invocation == .call);
    try testing.expectEqualStrings("whoami", invocation.call.name);
    try testing.expectEqual(@as(usize, 0), invocation.call.arguments.object.count());
    const wrong_inner = try std.json.parseFromSliceLeaky(std.json.Value, gpa, "{\"name\":\"report\",\"arguments_json\":\"{\\\"text\\\":7}\"}", .{});
    const unvalidated = (try discovery.prepare(gpa, "call_tool", wrong_inner, null)).?;
    try testing.expect(unvalidated == .call);
    try testing.expectEqual(@as(i64, 7), unvalidated.call.arguments.object.get("text").?.integer);
}
