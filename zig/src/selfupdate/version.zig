const std = @import("std");
const builtin = @import("builtin");
const health = @import("../health.zig");
const options = @import("build_options");

pub fn json(allocator: std.mem.Allocator) ![]u8 {
    const metadata = .{
        .backend = "zig",
        .version = health.version,
        .commit = if (options.running_commit.len == 0) @as(?[]const u8, null) else options.running_commit,
        .freshLinuxRuns = options.fresh_linux_runs,
    };
    if (builtin.os.tag == .macos) return std.json.Stringify.valueAlloc(allocator, .{
        .backend = metadata.backend,
        .version = metadata.version,
        .commit = metadata.commit,
        .freshLinuxRuns = metadata.freshLinuxRuns,
        .controlProtocol = @as(u8, 1),
    }, .{});
    return std.json.Stringify.valueAlloc(allocator, metadata, .{});
}

pub fn run(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    if (args.len != 3 or !std.mem.eql(u8, args[2], "--json")) {
        std.debug.print("usage: harness version --json\n", .{});
        return 2;
    }
    const metadata = json(init.arena.allocator()) catch return 1;
    var buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    out.interface.writeAll(metadata) catch return 1;
    out.interface.writeByte('\n') catch return 1;
    out.interface.flush() catch return 1;
    return 0;
}

test "selfupdate version: metadata describes the compiled native candidate" {
    const testing = std.testing;
    const encoded = try json(testing.allocator);
    defer testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, encoded, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try testing.expectEqualStrings("zig", fields.get("backend").?.string);
    try testing.expectEqualStrings(health.version, fields.get("version").?.string);
    try testing.expectEqual(options.fresh_linux_runs, fields.get("freshLinuxRuns").?.bool);
    if (builtin.os.tag == .macos) {
        try testing.expectEqual(@as(i64, 1), fields.get("controlProtocol").?.integer);
    } else {
        try testing.expect(fields.get("controlProtocol") == null);
    }
    try testing.expect(fields.get("embeddedSelfupdate") == null);
    if (options.running_commit.len == 0) {
        try testing.expect(fields.get("commit").? == .null);
    } else {
        try testing.expectEqualStrings(options.running_commit, fields.get("commit").?.string);
    }
}
