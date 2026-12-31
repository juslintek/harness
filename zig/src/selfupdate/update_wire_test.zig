const std = @import("std");
const wire = @import("update_wire.zig");
const testing = std.testing;
const epoch = "0123456789abcdef0123456789abcdef";
const tx = "abcdef0123456789abcdef0123456789";
const oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const uuid = "01234567-89ab-cdef-0123-456789abcdef";

fn fixture(comptime T: type, comptime name: []const u8) T {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| value: {
            var value: T = undefined;
            inline for (info.field_names, info.field_types) |member_name, member_type| @field(value, member_name) = fixture(member_type, member_name);
            if (T == wire.GrantFacts) value.recipient.role = .coordinator;
            break :value value;
        },
        .@"union" => |info| @unionInit(T, info.field_names[0], fixture(info.field_types[0], name)),
        .@"enum" => |info| @fromBackingInt(@intCast(info.field_values[0])),
        .optional => null,
        .int => if (std.mem.eql(u8, name, "pid")) 2 else 1,
        .array => |info| @splat(fixture(info.child, name)),
        .pointer => if (std.mem.eql(u8, name, "commit") or std.mem.eql(u8, name, "commitSha")) oid else if (std.mem.eql(u8, name, "instanceId")) uuid else if (std.mem.eql(u8, name, "transaction")) tx else if (std.mem.eql(u8, name, "flaggedPathsJson")) "[\"a\"]" else if (std.mem.eql(u8, name, "device") or std.mem.eql(u8, name, "inode") or std.mem.eql(u8, name, "birthSeconds")) "18446744073709551615" else "fixture",
        else => @compileError("unsupported fixture"),
    };
}

fn envelope(comptime operation: wire.Op, seq: u64, transaction: []const u8) wire.Envelope {
    const body_type = @FieldType(wire.Body, @tagName(operation));
    return .{ .op = operation, .epoch = epoch, .tx = transaction, .generation = 7, .seq = seq, .body = @unionInit(wire.Body, @tagName(operation), fixture(body_type, "body")) };
}

fn roundTrip(gpa: std.mem.Allocator, original: wire.Envelope) !void {
    const encoded = try wire.encode(gpa, original);
    defer gpa.free(encoded);
    var parsed = try wire.decode(gpa, encoded);
    defer parsed.deinit();
    const reencoded = try wire.encode(gpa, parsed.envelope);
    defer gpa.free(reencoded);
    try testing.expectEqualStrings(encoded, reencoded);
}

test "all closed operation bodies and PREPARED alternatives round trip" {
    inline for (@typeInfo(wire.Op).@"enum".field_values) |operation| try roundTrip(testing.allocator, envelope(@fromBackingInt(@intCast(operation)), 1, ""));
    var rejected = envelope(.PREPARED, 1, "");
    rejected.body = .{ .PREPARED = .{ .rejected = .{ .result = .rejected, .reason = .busy } } };
    try roundTrip(testing.allocator, rejected);
}

test "strict scalar grammar rejects coercion and semantic bounds" {
    const prefix = "{\"v\":1,\"op\":\"COMMIT\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":7,\"seq\":1,\"body\":{\"swappingAt\":";
    for ([_][]const u8{ "1.0", "1e0", "true", "\"1\"", "-0", "-1", "0", "9007199254740992", "null", "01" }) |numeric| {
        const encoded = try std.mem.concat(testing.allocator, u8, &.{ prefix, numeric, "}}" });
        defer testing.allocator.free(encoded);
        try testing.expectError(error.InvalidValue, wire.decode(testing.allocator, encoded));
    }
    var commit = envelope(.COMMIT, 1, "");
    commit.body.COMMIT.swappingAt = wire.max_integer;
    try roundTrip(testing.allocator, commit);
    commit.body.COMMIT.swappingAt += 1;
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, commit));
    var spawned = envelope(.SPAWNED, 1, tx);
    spawned.body.SPAWNED.child.pid = 1;
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, spawned));
    spawned.body.SPAWNED.child.pid = 2147483648;
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, spawned));
    spawned.body.SPAWNED.child.pid = 2;
    spawned.body.SPAWNED.child.birthMicroseconds = 1000000;
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, spawned));
    spawned.body.SPAWNED.child.birthMicroseconds = 999999;
    spawned.body.SPAWNED.child.birthSeconds = "18446744073709551616";
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, spawned));
    spawned.body.SPAWNED.child.birthSeconds = "00";
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, spawned));
}

test "decoded duplicate keys unknown fields invalid UTF8 and frames fail closed" {
    for ([_][]const u8{
        "{}",                                                                                                                                          "{",                                                                                                                            "[]", "{\"v\":1,\"v\":1}", "{\"v\":1,\"\\u0076\":1}",
        "{\"v\":1,\"op\":\"CANCEL\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":7,\"seq\":1,\"body\":{\"extra\":true}}", "{\"v\":1,\"op\":\"ERROR\",\"epoch\":\"0123456789abcdef0123456789abcdef\",\"tx\":\"\",\"generation\":7,\"seq\":1,\"body\":{}}",
    }) |encoded| try testing.expectError(error.InvalidValue, wire.decode(testing.allocator, encoded));
    for ([_][]const u8{ "", "\xff", "\xef\xbb\xbf{}" }) |encoded| try testing.expectError(error.InvalidFrame, wire.decode(testing.allocator, encoded));
    const oversized = try testing.allocator.alloc(u8, wire.max_frame_bytes + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, ' ');
    try testing.expectError(error.InvalidFrame, wire.decode(testing.allocator, oversized));
}

test "pin exact stored paths decision pairing versions refs and identifiers" {
    var prepare = envelope(.PREPARE, 1, "");
    for ([_][]const u8{ "current", ".", "..", "a/b", "a\\b", "_first", "-first", "" }) |ref| {
        prepare.body.PREPARE.candidateRef = ref;
        try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, prepare));
    }
    prepare.body.PREPARE.candidateRef = "release-1.0_2";
    prepare.body.PREPARE.pin.decidedBy = "reviewer";
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, prepare));
    prepare.body.PREPARE.pin.decidedAt = 0;
    for ([_][]const u8{ "{}", "[true]", "[1]", "[\"\\u0000\"]", "[" }) |paths| {
        prepare.body.PREPARE.pin.flaggedPathsJson = paths;
        try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, prepare));
    }
    prepare.body.PREPARE.pin.flaggedPathsJson = " [ \"a\\/b\", \"a\\u002fb\" ] ";
    const encoded = try wire.encode(testing.allocator, prepare);
    defer testing.allocator.free(encoded);
    var parsed = try wire.decode(testing.allocator, encoded);
    defer parsed.deinit();
    try testing.expectEqualStrings(prepare.body.PREPARE.pin.flaggedPathsJson, parsed.envelope.body.PREPARE.pin.flaggedPathsJson);
    var ready = envelope(.ACTIVE_READY, 1, "");
    var accents: [258]u8 = undefined;
    for (0..129) |index| @memcpy(accents[index * 2 ..][0..2], "é");
    ready.body.ACTIVE_READY.version = accents[0..256];
    try roundTrip(testing.allocator, ready);
    ready.body.ACTIVE_READY.version = &accents;
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, ready));
    ready.body.ACTIVE_READY.version = "a\x00b";
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, ready));
    ready.body.ACTIVE_READY.version = "fixture";
    ready.body.ACTIVE_READY.instanceId = "01234567-89AB-cdef-0123-456789abcdef";
    try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, ready));
}

test "frame decoder handles all fragmentation boundaries and coalesced frames" {
    const first = try wire.frame(testing.allocator, envelope(.HELLO_ACK, 1, ""));
    defer testing.allocator.free(first);
    const second = try wire.frame(testing.allocator, envelope(.UPDATE_CAPABILITIES, 2, ""));
    defer testing.allocator.free(second);
    const combined = try std.mem.concat(testing.allocator, u8, &.{ first, second });
    defer testing.allocator.free(combined);
    for (0..combined.len + 1) |cut| {
        var queue: wire.FrameQueue = .{};
        defer queue.deinit(testing.allocator);
        try queue.feed(testing.allocator, combined[0..cut], 0);
        try queue.feed(testing.allocator, combined[cut..], 0);
        var ack = (try queue.next(testing.allocator, 0)).?;
        defer ack.deinit();
        var capabilities = (try queue.next(testing.allocator, 0)).?;
        defer capabilities.deinit();
        try testing.expectEqual(wire.Op.HELLO_ACK, ack.envelope.op);
        try testing.expectEqual(wire.Op.UPDATE_CAPABILITIES, capabilities.envelope.op);
        try testing.expect((try queue.next(testing.allocator, 0)) == null);
        try queue.finish();
    }
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    try queue.feed(testing.allocator, first[0..3], 0);
    try testing.expect((try queue.next(testing.allocator, 0)) == null);
    try testing.expectError(error.InvalidFrame, queue.finish());
}

test "frame bounds cap queued input and reject invalid BE32 lengths" {
    for ([_]u32{ 0, wire.max_frame_bytes + 1, std.math.maxInt(u32) }) |length| {
        var queue: wire.FrameQueue = .{};
        defer queue.deinit(testing.allocator);
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, length, .big);
        try testing.expectError(error.InvalidFrame, queue.feed(testing.allocator, &header, 0));
    }
    const excessive = try testing.allocator.alloc(u8, wire.max_queue_bytes + 1);
    defer testing.allocator.free(excessive);
    @memset(excessive, 0);
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    try testing.expectError(error.QueueFull, queue.feed(testing.allocator, excessive, 0));
}

fn exchange(session: *wire.Session, direction: wire.Direction, command: wire.Envelope, ack: wire.Envelope) !void {
    try session.observe(direction, command);
    try session.observe(if (direction == .host) .child else .host, ack);
}

fn prepareSession(session: *wire.Session, sequence: u64) !void {
    try exchange(session, .child, envelope(.PREPARE, sequence, ""), envelope(.PREPARED, sequence, ""));
    try testing.expectEqualStrings(tx, session.transaction());
}

test "independent counters replies echo and demux while opposite command is pending" {
    var session = try wire.Session.init(epoch, 7, .previous);
    try session.observe(.child, envelope(.HELLO, 1, ""));
    try testing.expectError(error.OutstandingCommand, session.observe(.child, envelope(.UPDATE_CAPABILITIES, 2, "")));
    try testing.expectError(error.InvalidCorrelation, session.observe(.host, envelope(.ACTIVE_READY_ACK, 1, "")));
    try session.observe(.host, envelope(.HELLO_ACK, 1, ""));
    try testing.expectError(error.InvalidCorrelation, session.observe(.host, envelope(.HELLO_ACK, 1, "")));
    try testing.expectError(error.InvalidSequence, session.observe(.child, envelope(.PREPARE, 1, "")));
    try prepareSession(&session, 2);
    try session.observe(.child, envelope(.COMMIT, 3, tx));
    try session.observe(.host, envelope(.QUIESCE, 1, tx));
    try session.observe(.host, envelope(.COMMIT_ACK, 3, tx));
    try session.observe(.child, envelope(.QUIESCED, 1, tx));
    try testing.expectEqual(@as(u64, 4), session.child.next);
    try testing.expectEqual(@as(u64, 2), session.host.next);
    try testing.expect(session.host.pending == null and session.child.pending == null);
    var wrong = envelope(.COMMIT, 4, tx);
    wrong.generation = 8;
    try testing.expectError(error.InvalidCorrelation, session.observe(.child, wrong));
    try testing.expectError(error.InvalidDirection, session.observe(.host, envelope(.COMMIT, 4, tx)));
}

test "explicit BIND preserves role generation and counters through retirement and second transaction" {
    var session = try wire.Session.init(epoch, 7, .candidate);
    try exchange(&session, .child, envelope(.HELLO, 1, ""), envelope(.HELLO_ACK, 1, ""));
    try exchange(&session, .child, envelope(.UPDATE_CAPABILITIES, 2, ""), envelope(.UPDATE_CAPABILITIES_ACK, 2, ""));
    var bind = envelope(.BIND, 1, tx);
    bind.body.BIND.role = .candidate;
    try testing.expectError(error.InvalidTransaction, session.observe(.host, bind));
    try session.stageBinding(tx);
    try exchange(&session, .host, bind, envelope(.BOUND, 1, tx));
    try session.observe(.host, envelope(.RETIRED, 2, tx));
    try testing.expectEqualStrings(tx, session.transaction());
    try testing.expectError(error.InvalidCorrelation, session.observe(.child, envelope(.RETIRED_ACK, 2, "")));
    try session.observe(.child, envelope(.RETIRED_ACK, 2, tx));
    try testing.expectEqualStrings("", session.transaction());
    try testing.expectEqual(wire.Role.previous, session.role);
    try testing.expectEqual(@as(u64, 7), session.generation);
    try testing.expectEqual(@as(u64, 3), session.child.next);
    try testing.expectEqual(@as(u64, 3), session.host.next);
    try testing.expectError(error.InvalidTransaction, session.observe(.child, envelope(.COMMIT, 3, tx)));
    try prepareSession(&session, 3);
    try exchange(&session, .child, envelope(.CANCEL, 4, tx), envelope(.CANCEL_ACK, 4, tx));
    try prepareSession(&session, 5);
    try testing.expectEqual(@as(u64, 6), session.child.next);
}

test "rejected preparation stays unbound and unbinding forbids outstanding opposite command" {
    var session = try wire.Session.init(epoch, 7, .previous);
    var rejected = envelope(.PREPARED, 1, "");
    rejected.body = .{ .PREPARED = .{ .rejected = .{ .result = .rejected, .reason = .ineligible } } };
    try exchange(&session, .child, envelope(.PREPARE, 1, ""), rejected);
    try testing.expectEqualStrings("", session.transaction());
    try prepareSession(&session, 2);
    try session.observe(.child, envelope(.CANCEL, 3, tx));
    try session.observe(.host, envelope(.QUIESCE, 1, tx));
    try testing.expectError(error.OutstandingCommand, session.observe(.host, envelope(.CANCEL_ACK, 3, tx)));
    try session.observe(.child, envelope(.QUIESCED, 1, tx));
    try session.observe(.host, envelope(.CANCEL_ACK, 3, tx));
    try testing.expectEqualStrings("", session.transaction());
}

test "declared response alternatives and echoed handoff and completion match" {
    var session = try wire.Session.init(epoch, 7, .previous);
    try prepareSession(&session, 1);
    var transfer = envelope(.LOCK_TRANSFER, 1, tx);
    transfer.body.LOCK_TRANSFER.source.generation = 7;
    try session.observe(.host, transfer);
    var published = envelope(.PUBLISHED, 1, tx);
    published.body.PUBLISHED.handoff = .coordinator_to_candidate;
    try testing.expectError(error.InvalidCorrelation, session.observe(.child, published));
    try session.observe(.child, envelope(.PUBLISHED, 1, tx));
    try session.observe(.host, envelope(.COMPLETE, 2, tx));
    var complete_ack = envelope(.COMPLETE_ACK, 2, tx);
    complete_ack.body.COMPLETE_ACK.pin.branch = "different";
    try testing.expectError(error.InvalidCorrelation, session.observe(.child, complete_ack));
    try session.observe(.child, envelope(.COMPLETE_ACK, 2, tx));
    try session.observe(.host, envelope(.STANDBY_PREPARE, 3, tx));
    try session.observe(.child, envelope(.STANDBY_FAILED, 3, tx));
}

test "outbox prioritizes ACK and preserves partial frame before next ACK" {
    var outbox: wire.Outbox = .{};
    defer outbox.deinit(testing.allocator);
    try outbox.enqueue(testing.allocator, envelope(.QUIESCE, 1, tx));
    try outbox.enqueue(testing.allocator, envelope(.COMMIT_ACK, 4, tx));
    const first = outbox.next().?;
    var ack = try wire.decode(testing.allocator, first[4..]);
    defer ack.deinit();
    try testing.expectEqual(wire.Op.COMMIT_ACK, ack.envelope.op);
    try testing.expect(!(try outbox.consume(testing.allocator, 2)));
    try outbox.enqueue(testing.allocator, envelope(.DRAINED_ACK, 5, tx));
    try testing.expectEqualSlices(u8, first[2..], outbox.next().?);
    try testing.expect(try outbox.consume(testing.allocator, first.len - 2));
    const next_ack = outbox.next().?;
    var drained = try wire.decode(testing.allocator, next_ack[4..]);
    defer drained.deinit();
    try testing.expectEqual(wire.Op.DRAINED_ACK, drained.envelope.op);
    try testing.expect(try outbox.consume(testing.allocator, next_ack.len));
    const command = outbox.next().?;
    var quiesce = try wire.decode(testing.allocator, command[4..]);
    defer quiesce.deinit();
    try testing.expectEqual(wire.Op.QUIESCE, quiesce.envelope.op);
    try testing.expect(try outbox.consume(testing.allocator, command.len));
    try testing.expect(outbox.next() == null);
    try testing.expectEqual(@as(usize, 0), outbox.queued_bytes);
}

fn allocationRoundTrip(gpa: std.mem.Allocator) !void {
    try roundTrip(gpa, envelope(.PREPARED, 1, ""));
}

test "codec allocation failures release partial parse arenas" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationRoundTrip, .{});
}

test "retirement ACK then empty transaction PREPARE coalesce in stream order" {
    var session = try wire.Session.init(epoch, 7, .previous);
    try prepareSession(&session, 1);
    try session.observe(.host, envelope(.RETIRED, 1, tx));
    const ack = try wire.frame(testing.allocator, envelope(.RETIRED_ACK, 1, tx));
    defer testing.allocator.free(ack);
    const prepare = try wire.frame(testing.allocator, envelope(.PREPARE, 2, ""));
    defer testing.allocator.free(prepare);
    const combined = try std.mem.concat(testing.allocator, u8, &.{ ack, prepare });
    defer testing.allocator.free(combined);
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    try queue.feed(testing.allocator, combined, 0);
    var retired_ack = (try queue.next(testing.allocator, 0)).?;
    defer retired_ack.deinit();
    try session.observe(.child, retired_ack.envelope);
    var new_prepare = (try queue.next(testing.allocator, 0)).?;
    defer new_prepare.deinit();
    try session.observe(.child, new_prepare.envelope);
    var prepared = envelope(.PREPARED, 2, "");
    const second_tx = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    prepared.body.PREPARED.reserved.transaction = second_tx;
    try session.observe(.host, prepared);
    try testing.expectEqualStrings(second_tx, session.transaction());
    try testing.expectEqual(@as(u64, 3), session.child.next);
    try testing.expectEqual(@as(u64, 2), session.host.next);
    try testing.expectError(error.InvalidTransaction, session.observe(.child, envelope(.COMMIT, 3, tx)));
}

test "outbox ACK preempts a selected command before any byte and input errors remain closed" {
    var outbox: wire.Outbox = .{};
    defer outbox.deinit(testing.allocator);
    try outbox.enqueue(testing.allocator, envelope(.QUIESCE, 1, tx));
    _ = outbox.next();
    try outbox.enqueue(testing.allocator, envelope(.COMMIT_ACK, 1, tx));
    const next = outbox.next().?;
    var parsed = try wire.decode(testing.allocator, next[4..]);
    defer parsed.deinit();
    try testing.expectEqual(wire.Op.COMMIT_ACK, parsed.envelope.op);
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    try testing.expectError(error.InvalidFrame, queue.feed(testing.allocator, &.{ 0, 0, 0, 0 }, 0));
    const valid = try wire.frame(testing.allocator, envelope(.HELLO_ACK, 1, ""));
    defer testing.allocator.free(valid);
    try testing.expectError(error.InvalidFrame, queue.feed(testing.allocator, valid, 0));
    try testing.expectError(error.InvalidFrame, queue.next(testing.allocator, 0));
}

test "maximum JSON frame and two full queued frames are accepted exactly" {
    const encoded = try wire.encode(testing.allocator, envelope(.HELLO_ACK, 1, ""));
    defer testing.allocator.free(encoded);
    const framed = try testing.allocator.alloc(u8, wire.max_frame_bytes + 4);
    defer testing.allocator.free(framed);
    std.mem.writeInt(u32, framed[0..4], wire.max_frame_bytes, .big);
    @memcpy(framed[4..][0..encoded.len], encoded);
    @memset(framed[4 + encoded.len ..], ' ');
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    try queue.feed(testing.allocator, framed, 0);
    try queue.feed(testing.allocator, framed, 0);
    try testing.expectEqual(wire.max_queue_bytes, queue.bytes.items.len);
    var first = (try queue.next(testing.allocator, 0)).?;
    defer first.deinit();
    var second = (try queue.next(testing.allocator, 0)).?;
    defer second.deinit();
    try queue.finish();
}

test "GrantFacts encode static role pairs and never coerces identities" {
    var transfer = envelope(.LOCK_TRANSFER, 1, tx);
    const handoffs = [_]wire.Handoff{ .previous_to_coordinator, .coordinator_to_candidate, .candidate_to_coordinator, .coordinator_to_previous };
    const roles = [_][2]wire.Role{ .{ .previous, .coordinator }, .{ .coordinator, .candidate }, .{ .candidate, .coordinator }, .{ .coordinator, .previous } };
    for (handoffs, roles) |handoff, pair| {
        transfer.body.LOCK_TRANSFER.handoff = handoff;
        transfer.body.LOCK_TRANSFER.source.role = pair[0];
        transfer.body.LOCK_TRANSFER.recipient.role = pair[1];
        try roundTrip(testing.allocator, transfer);
        transfer.body.LOCK_TRANSFER.recipient.role = pair[0];
        try testing.expectError(error.InvalidValue, wire.encode(testing.allocator, transfer));
    }
}

fn allocationFrames(gpa: std.mem.Allocator) !void {
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(gpa);
    var outbox: wire.Outbox = .{};
    defer outbox.deinit(gpa);
    try outbox.enqueue(gpa, envelope(.PREPARED, 1, ""));
    const bytes = outbox.next().?;
    try queue.feed(gpa, bytes[0..3], 0);
    try queue.feed(gpa, bytes[3..], 0);
    var parsed = (try queue.next(gpa, 0)).?;
    defer parsed.deinit();
    try testing.expect(try outbox.consume(gpa, bytes.len));
}

test "partial framing and output allocation failures release owned buffers" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationFrames, .{});
}

test "connection generation and current role correlate GrantFacts data without authority" {
    var session = try wire.Session.init(epoch, 7, .previous);
    try prepareSession(&session, 1);
    var transfer = envelope(.LOCK_TRANSFER, 1, tx);
    try testing.expectError(error.InvalidCorrelation, session.observe(.host, transfer));
    transfer.body.LOCK_TRANSFER.source.generation = 7;
    transfer.body.LOCK_TRANSFER.source.role = .candidate;
    try testing.expectError(error.InvalidCorrelation, session.observe(.host, transfer));
    transfer.body.LOCK_TRANSFER.source.role = .previous;
    try session.observe(.host, transfer);
    try session.observe(.child, envelope(.PUBLISHED, 1, tx));
    var grant = envelope(.LOCK_GRANTED, 2, tx);
    grant.body.LOCK_GRANTED.handoff = .coordinator_to_previous;
    grant.body.LOCK_GRANTED.source.role = .coordinator;
    grant.body.LOCK_GRANTED.recipient.role = .previous;
    try testing.expectError(error.InvalidCorrelation, session.observe(.host, grant));
    grant.body.LOCK_GRANTED.recipient.generation = 7;
    try session.observe(.host, grant);
    var adopted = envelope(.ADOPTED, 2, tx);
    adopted.body.ADOPTED.handoff = .coordinator_to_previous;
    try session.observe(.child, adopted);
}

test "counter exhaustion cannot wrap or reset and original startup sequence is preserved" {
    var session = try wire.Session.init(epoch, 7, .previous);
    try exchange(&session, .child, envelope(.HELLO, 1, ""), envelope(.HELLO_ACK, 1, ""));
    try testing.expectError(error.InvalidSequence, session.observe(.child, envelope(.HELLO, 2, "")));
    try exchange(&session, .child, envelope(.ACTIVE_READY, 2, ""), envelope(.ACTIVE_READY_ACK, 2, ""));
    try exchange(&session, .child, envelope(.UPDATE_CAPABILITIES, 3, ""), envelope(.UPDATE_CAPABILITIES_ACK, 3, ""));
    try prepareSession(&session, 4);
    session.child.next = wire.max_integer;
    try exchange(&session, .child, envelope(.COMMIT, wire.max_integer, tx), envelope(.COMMIT_ACK, wire.max_integer, tx));
    try testing.expectError(error.SequenceExhausted, session.observe(.child, envelope(.CANCEL, wire.max_integer, tx)));
    try testing.expectEqual(wire.max_integer + 1, session.child.next);
}

test "partial header expires at fixed threshold without incoming bytes" {
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    const started: u64 = 123;
    try queue.feed(testing.allocator, &.{0}, started);
    try queue.checkDeadline(started + wire.partial_frame_timeout_ns - 1);
    try testing.expectError(error.Timeout, queue.checkDeadline(started + wire.partial_frame_timeout_ns));
    try testing.expectError(error.InvalidFrame, queue.checkDeadline(started + wire.partial_frame_timeout_ns + 1));
}

test "trickled partial payload and empty feeds do not extend frame lifetime" {
    const encoded = try wire.frame(testing.allocator, envelope(.HELLO_ACK, 1, ""));
    defer testing.allocator.free(encoded);
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    try queue.feed(testing.allocator, encoded[0..4], 0);
    try queue.feed(testing.allocator, encoded[4..5], 1);
    try queue.feed(testing.allocator, &.{}, wire.partial_frame_timeout_ns / 2);
    try queue.feed(testing.allocator, encoded[5..6], wire.partial_frame_timeout_ns - 1);
    try testing.expectEqual(@as(?u64, 0), queue.partial_started_at_ns);
    try testing.expectError(error.Timeout, queue.feed(testing.allocator, encoded[6..], wire.partial_frame_timeout_ns));
}

test "frame completing before deadline clears timeout while next partial starts its own deadline" {
    const encoded = try wire.frame(testing.allocator, envelope(.HELLO_ACK, 1, ""));
    defer testing.allocator.free(encoded);
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    try queue.feed(testing.allocator, encoded[0..1], 0);
    const completion_time = wire.partial_frame_timeout_ns - 1;
    const tail = try std.mem.concat(testing.allocator, u8, &.{ encoded[1..], encoded[0..2] });
    defer testing.allocator.free(tail);
    try queue.feed(testing.allocator, tail, completion_time);
    try testing.expectEqual(@as(?u64, completion_time), queue.partial_started_at_ns);
    var complete = (try queue.next(testing.allocator, completion_time)).?;
    defer complete.deinit();
    try testing.expectEqual(@as(?u64, completion_time), queue.partial_started_at_ns);
    try testing.expectEqual(@as(?u64, @intCast(encoded.len)), queue.partial_frame_start);
    try queue.checkDeadline(completion_time + wire.partial_frame_timeout_ns - 1);
    try testing.expectError(error.Timeout, queue.next(testing.allocator, completion_time + wire.partial_frame_timeout_ns));
}

test "complete coalesced frames do not expire and a partial tail cannot hide behind them" {
    const encoded = try wire.frame(testing.allocator, envelope(.HELLO_ACK, 1, ""));
    defer testing.allocator.free(encoded);
    const complete_frames = try std.mem.concat(testing.allocator, u8, &.{ encoded, encoded });
    defer testing.allocator.free(complete_frames);
    var complete_queue: wire.FrameQueue = .{};
    defer complete_queue.deinit(testing.allocator);
    try complete_queue.feed(testing.allocator, complete_frames, 0);
    try complete_queue.checkDeadline(wire.partial_frame_timeout_ns * 10);
    var first = (try complete_queue.next(testing.allocator, wire.partial_frame_timeout_ns * 10)).?;
    defer first.deinit();
    var second = (try complete_queue.next(testing.allocator, wire.partial_frame_timeout_ns * 10)).?;
    defer second.deinit();
    try complete_queue.finish();
    var partial_queue: wire.FrameQueue = .{};
    defer partial_queue.deinit(testing.allocator);
    const with_partial = try std.mem.concat(testing.allocator, u8, &.{ complete_frames, encoded[0..3] });
    defer testing.allocator.free(with_partial);
    try partial_queue.feed(testing.allocator, with_partial, 100);
    try testing.expectEqual(@as(?u64, 100), partial_queue.partial_started_at_ns);
    try testing.expectError(error.Timeout, partial_queue.next(testing.allocator, 100 + wire.partial_frame_timeout_ns));
}

test "partial tail deadline survives complete-head consumption and further coalescing" {
    const encoded = try wire.frame(testing.allocator, envelope(.HELLO_ACK, 1, ""));
    defer testing.allocator.free(encoded);
    var queue: wire.FrameQueue = .{};
    defer queue.deinit(testing.allocator);
    const with_tail = try std.mem.concat(testing.allocator, u8, &.{ encoded, encoded[0..1] });
    defer testing.allocator.free(with_tail);
    try queue.feed(testing.allocator, with_tail, 100);
    var complete = (try queue.next(testing.allocator, 101)).?;
    defer complete.deinit();
    try queue.feed(testing.allocator, encoded[1..2], 102);
    try testing.expectEqual(@as(?u64, 100), queue.partial_started_at_ns);
    try testing.expectError(error.Timeout, queue.checkDeadline(100 + wire.partial_frame_timeout_ns));
}

test "monotonic clock regression poisons idle and partial queues without reset" {
    var idle: wire.FrameQueue = .{};
    defer idle.deinit(testing.allocator);
    try idle.checkDeadline(100);
    try testing.expectError(error.ClockRegression, idle.checkDeadline(99));
    try testing.expectError(error.InvalidFrame, idle.checkDeadline(100));
    var partial: wire.FrameQueue = .{};
    defer partial.deinit(testing.allocator);
    try partial.feed(testing.allocator, &.{0}, 100);
    try testing.expectError(error.ClockRegression, partial.feed(testing.allocator, &.{0}, 99));
    try testing.expectEqual(@as(?u64, 100), partial.partial_started_at_ns);
    try testing.expectError(error.InvalidFrame, partial.next(testing.allocator, 101));
}

fn allocationValidatePin(gpa: std.mem.Allocator) !void {
    try wire.validatePin(gpa, fixture(wire.Pin, "pin"));
}

test "public Pin validation reuses closed immutable pin rules and releases allocations" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationValidatePin, .{});
    var pin = fixture(wire.Pin, "pin");
    pin.decidedBy = "reviewer";
    try testing.expectError(error.InvalidValue, wire.validatePin(testing.allocator, pin));
    pin.decidedAt = 0;
    try wire.validatePin(testing.allocator, pin);
    pin.flaggedPathsJson = "[1]";
    try testing.expectError(error.InvalidValue, wire.validatePin(testing.allocator, pin));
    pin.flaggedPathsJson = "[]";
    pin.commitSha = "uppercase-not-an-oid";
    try testing.expectError(error.InvalidValue, wire.validatePin(testing.allocator, pin));
    pin.commitSha = oid;
    pin.createdAt = wire.max_integer + 1;
    try testing.expectError(error.InvalidValue, wire.validatePin(testing.allocator, pin));
}
