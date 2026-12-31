const std = @import("std");
const control = @import("control_startup.zig");
const testing = std.testing;
const epoch = "0123456789abcdef0123456789abcdef";
const ack = "{\"v\":1,\"op\":\"HELLO_ACK\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":1,\"seq\":1,\"body\":{}}";
extern "c" fn socketpair(c_int, c_int, c_int, *[2]c_int) c_int;
extern "c" fn close(c_int) c_int;

test "startup live authentication: closed peer remains denial and reports actual EOF" {
    var connection: control.Connection = .{ .io = testing.io, .gpa = testing.allocator, .fd = -1, .parent = 1, .identity = @splat(0), .epoch = epoch.*, .generation = 1, .state = .ready };
    try testing.expectError(error.Closed, connection.authenticateLive());
    if (@import("builtin").os.tag != .macos) {
        var sockets: [2]c_int = undefined;
        try testing.expectEqual(@as(c_int, 0), socketpair(1, 1, 0, &sockets));
        defer _ = close(sockets[0]);
        defer _ = close(sockets[1]);
        connection.fd = sockets[0];
        try testing.expectError(error.UnsupportedPlatform, connection.authenticateLive());
        return;
    }
    var sockets: [2]c_int = undefined;
    try testing.expectEqual(@as(c_int, 0), socketpair(1, 1, 0, &sockets));
    defer _ = close(sockets[0]);
    var peer_open = true;
    defer {
        if (peer_open) _ = close(sockets[1]);
    }
    connection.fd = sockets[0];
    connection.parent = std.posix.getppid();
    const live_failure = connection.authenticateLive();
    if (live_failure) |_| return error.UnexpectedAuthentication else |err| {
        try testing.expect(err == error.PeerIdentityMismatch or err == error.PeerQueryFailed);
    }
    try testing.expectEqual(@as(c_int, 0), close(sockets[1]));
    peer_open = false;
    try testing.expectError(error.Closed, connection.authenticateLive());
    connection.parent = std.c.getpid();
    try testing.expectError(error.ParentChanged, connection.authenticateLive());
}

test "startup ACK requires exact schema and correlation" {
    try control.validateReply(testing.allocator, ack, "HELLO_ACK", epoch, 1, 1);
    try testing.expectError(error.InvalidReply, control.validateReply(testing.allocator, ack, "ACTIVE_READY_ACK", epoch, 1, 2));
    try testing.expectError(error.InvalidReply, control.validateReply(testing.allocator, ack, "HELLO_ACK", epoch, 2, 1));
    try testing.expectError(error.InvalidReply, control.validateReply(testing.allocator, ack, "HELLO_ACK", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 1, 1));
    for ([_][]const u8{
        "{\"v\":1,\"op\":\"HELLO_ACK\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":1,\"seq\":1,\"body\":{},\"extra\":true}",
        "{\"v\":1,\"op\":\"HELLO_ACK\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":1,\"seq\":1,\"body\":{\"extra\":true}}",
        "{\"v\":1,\"v\":1,\"op\":\"HELLO_ACK\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":1,\"seq\":1,\"body\":{}}",
        "{\"v\":1,\"\\u0076\":1,\"op\":\"HELLO_ACK\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":1,\"seq\":1,\"body\":{}}",
    }) |invalid| try testing.expectError(error.InvalidReply, control.validateReply(testing.allocator, invalid, "HELLO_ACK", epoch, 1, 1));
}

test "startup ACK rejects numeric coercion and signed lexemes" {
    for ([_][]const u8{ "1.0", "1e0", "true", "\"1\"", "-1", "0", "9007199254740992", "null" }) |numeric| {
        const encoded = try std.fmt.allocPrint(testing.allocator, "{{\"v\":{s},\"op\":\"HELLO_ACK\",\"epoch\":\"{s}\",\"tx\":\"\",\"generation\":1,\"seq\":1,\"body\":{{}}}}", .{ numeric, epoch });
        defer testing.allocator.free(encoded);
        try testing.expectError(error.InvalidReply, control.validateReply(testing.allocator, encoded, "HELLO_ACK", epoch, 1, 1));
    }
}

test "startup frames reject UTF8 BOM size and incomplete JSON" {
    for ([_][]const u8{ "", "\xef\xbb\xbf{}", "\xff" }) |invalid| try testing.expectError(error.InvalidFrame, control.validateReply(testing.allocator, invalid, "HELLO_ACK", epoch, 1, 1));
    const oversized = try testing.allocator.alloc(u8, control.max_frame_bytes + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, ' ');
    try testing.expectError(error.InvalidFrame, control.validateReply(testing.allocator, oversized, "HELLO_ACK", epoch, 1, 1));
    try testing.expectError(error.InvalidReply, control.validateReply(testing.allocator, "{", "HELLO_ACK", epoch, 1, 1));
}

test "startup metadata uses codepoints full Git OIDs and canonical UUIDs" {
    try control.validateEpoch(epoch);
    try testing.expectError(error.InvalidEpoch, control.validateEpoch("0123456789ABCDEF0123456789abcdef"));
    const ascii: [128]u8 = @splat('a');
    var accented: [258]u8 = undefined;
    for (0..129) |index| @memcpy(accented[index * 2 ..][0..2], "é");
    const oid40: [40]u8 = @splat('a');
    const oid64: [64]u8 = @splat('f');
    const upper_oid: [40]u8 = @splat('A');
    try control.validateVersion(&ascii);
    try control.validateVersion(accented[0..256]);
    try testing.expectError(error.InvalidVersion, control.validateVersion(&accented));
    try testing.expectError(error.InvalidVersion, control.validateVersion(""));
    try testing.expectError(error.InvalidVersion, control.validateVersion("\xff"));
    try control.validateCommit(null);
    try control.validateCommit(&oid40);
    try control.validateCommit(&oid64);
    try testing.expectError(error.InvalidCommit, control.validateCommit(oid40[0..39]));
    try testing.expectError(error.InvalidCommit, control.validateCommit(&upper_oid));
    try control.validateInstanceId("01234567-89ab-cdef-0123-456789abcdef");
    try testing.expectError(error.InvalidInstanceId, control.validateInstanceId("01234567-89AB-cdef-0123-456789abcdef"));
}

test "startup client validates routing before creating a descriptor" {
    if (@import("builtin").os.tag != .macos) return;
    try testing.expectError(error.InvalidPath, control.connect(testing.io, testing.allocator, "relative", epoch, 1));
    try testing.expectError(error.InvalidPath, control.connect(testing.io, testing.allocator, "/a\x00b", epoch, 1));
    try testing.expectError(error.InvalidGeneration, control.connect(testing.io, testing.allocator, "/nonexistent", epoch, 0));
}

test "startup connection owns metadata and closes idempotently on invalid transitions" {
    if (@import("builtin").os.tag != .macos) return;
    var connection = control.Connection{
        .io = testing.io,
        .gpa = testing.allocator,
        .fd = -1,
        .parent = 1,
        .identity = @splat(0),
        .epoch = epoch.*,
        .generation = 1,
        .state = .closed,
        .version = try testing.allocator.dupe(u8, "owned"),
        .commit = try testing.allocator.dupe(u8, "owned"),
    };
    try testing.expectError(error.InvalidState, connection.activeReady(8080, "01234567-89ab-cdef-0123-456789abcdef"));
    try testing.expect(connection.version == null and connection.commit == null);
    try testing.expectError(error.InvalidState, connection.hello("fixture-v1", null));
    connection.close();
}
