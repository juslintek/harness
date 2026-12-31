const std = @import("std");
const transport = @import("update_transport.zig");
const wire = transport.wire;
const testing = std.testing;
const epoch = "0123456789abcdef0123456789abcdef";
const tx = "abcdef0123456789abcdef0123456789";
extern "c" fn socketpair(c_int, c_int, c_int, *[2]c_int) c_int;
extern "c" fn fcntl(c_int, c_int, ...) c_int;
extern "c" fn setsockopt(c_int, c_int, c_int, *const anyopaque, u32) c_int;
extern "c" fn close(c_int) c_int;
extern "c" fn shutdown(c_int, c_int) c_int;
extern "c" fn send(c_int, [*]const u8, usize, c_int) isize;
extern "c" fn read(c_int, [*]u8, usize) isize;
var authentication_count: usize = 0;
var authentication_failure: bool = false;

fn authenticate() transport.Error!void {
    authentication_count += 1;
    if (authentication_failure) return error.PeerIdentityMismatch;
}

const Fixture = struct {
    client: transport.Transport,
    peer: c_int,

    fn init(mode: transport.Mode) !Fixture {
        authentication_failure = false;
        var pair: [2]c_int = undefined;
        try testing.expectEqual(@as(c_int, 0), socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
        errdefer _ = close(pair[0]);
        errdefer _ = close(pair[1]);
        for (pair) |descriptor| {
            const flags = fcntl(descriptor, std.c.F.GETFL);
            try testing.expect(flags >= 0);
            const nonblocking: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            try testing.expectEqual(@as(c_int, 0), fcntl(descriptor, std.c.F.SETFL, flags | nonblocking));
        }
        var client = try transport.Transport.init(.{ .io = testing.io, .gpa = testing.allocator, .fd = pair[0], .parent = 1, .identity = @splat(0), .epoch = epoch.*, .generation = 7 }, mode);
        client.test_authentication = authenticate;
        return .{ .client = client, .peer = pair[1] };
    }

    fn deinit(self: *Fixture) void {
        self.client.deinit();
        _ = close(self.peer);
    }

    fn sendBytes(self: *Fixture, bytes: []const u8) !void {
        try testing.expectEqual(@as(isize, @intCast(bytes.len)), send(self.peer, bytes.ptr, bytes.len, std.c.MSG.NOSIGNAL));
    }

    fn sendEnvelope(self: *Fixture, envelope: wire.Envelope) !void {
        const framed = try wire.frame(testing.allocator, envelope);
        defer testing.allocator.free(framed);
        try self.sendBytes(framed);
    }

    fn pump(self: *Fixture, now: u64) !transport.Event {
        return self.client.pump(now, 20_000_000_000, false);
    }

    fn written(self: *Fixture, operation: wire.Op) !void {
        var event = try self.pump(1);
        defer deinitEvent(&event);
        try testing.expect(event == .written);
        try testing.expectEqual(operation, event.written.envelope.op);
        var bytes: [wire.max_queue_bytes]u8 = undefined;
        try testing.expect(read(self.peer, &bytes, bytes.len) > 0);
    }

    fn receive(self: *Fixture, envelope: wire.Envelope) !void {
        try self.sendEnvelope(envelope);
        var event = try self.pump(1);
        defer deinitEvent(&event);
        try testing.expect(event == .received);
        try testing.expectEqual(envelope.op, event.received.envelope.op);
    }

    fn ready(self: *Fixture) !void {
        try self.client.begin("fixture", null);
        try self.written(.HELLO);
        try self.receive(message(.{ .HELLO_ACK = .{} }, 1, ""));
        if (self.client.mode == .initial_previous) {
            try self.client.activeReady(8080, "01234567-89ab-cdef-0123-456789abcdef", "fixture", null);
            try self.written(.ACTIVE_READY);
            try self.receive(message(.{ .ACTIVE_READY_ACK = .{} }, 2, ""));
        }
        try self.client.capabilities();
        try self.written(.UPDATE_CAPABILITIES);
        try self.receive(message(.{ .UPDATE_CAPABILITIES_ACK = .{} }, if (self.client.mode == .initial_previous) 3 else 2, ""));
    }
};

fn deinitEvent(event: *transport.Event) void {
    switch (event.*) {
        .received => |*parsed| parsed.deinit(),
        .written => |*parsed| parsed.deinit(),
        else => {},
    }
}

fn message(body: wire.Body, seq: u64, transaction: []const u8) wire.Envelope {
    return .{ .op = std.meta.activeTag(body), .epoch = epoch, .generation = 7, .tx = transaction, .seq = seq, .body = body };
}

fn plan() wire.Plan {
    const release = wire.Release{ .ref = "v1", .version = "fixture", .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .directoryId = .{ .device = "1", .inode = "2" } };
    return .{ .pin = .{ .id = "pin", .repo = "repo", .branch = "main", .commitSha = release.commit, .createdBy = "owner", .createdAt = 1, .decidedBy = null, .decidedAt = null, .flaggedPathsJson = "[]" }, .previous = release, .candidate = release, .homeId = .{ .device = "1", .inode = "3" }, .instanceId = "01234567-89ab-cdef-0123-456789abcdef", .port = 8080, .snapshotDirectoryId = .{ .device = "1", .inode = "4" }, .updateRequestsABI = 1 };
}

test "startup uses persistent contiguous counters and independent frame lifetimes" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    try testing.expectEqual(@as(u64, 4), fixture.client.session.child.next);
    try testing.expectEqual(@as(u64, 1), fixture.client.session.host.next);
    try testing.expectEqualStrings("", fixture.client.session.transaction());
    try testing.expect(authentication_count > 20);
}

test "coalesced ACK and BIND resolves standby only after authenticated startup" {
    var fixture = try Fixture.init(.gated_standby);
    defer fixture.deinit();
    try fixture.client.begin("fixture", null);
    try fixture.written(.HELLO);
    try fixture.receive(message(.{ .HELLO_ACK = .{} }, 1, ""));
    try fixture.client.capabilities();
    try fixture.written(.UPDATE_CAPABILITIES);
    const ack = try wire.frame(testing.allocator, message(.{ .UPDATE_CAPABILITIES_ACK = .{} }, 2, ""));
    defer testing.allocator.free(ack);
    const binding = try wire.frame(testing.allocator, message(.{ .BIND = .{ .role = .candidate, .plan = plan() } }, 1, tx));
    defer testing.allocator.free(binding);
    const combined = try std.mem.concat(testing.allocator, u8, &.{ ack, binding });
    defer testing.allocator.free(combined);
    try fixture.sendBytes(combined);
    var event = try fixture.pump(1);
    try testing.expect(event == .received);
    deinitEvent(&event);
    event = try fixture.pump(1);
    defer deinitEvent(&event);
    try testing.expect(event == .received);
    try testing.expectEqual(wire.Role.candidate, fixture.client.session.role);
    try fixture.client.respond(event.received.envelope, .{ .BOUND = .{} });
    try testing.expectEqualStrings("", fixture.client.session.transaction());
    try fixture.written(.BOUND);
    try testing.expectEqualStrings(tx, fixture.client.session.transaction());
}

test "standby cannot issue PREPARE before BIND and coordinator cannot bind candidate" {
    var standby = try Fixture.init(.gated_standby);
    defer standby.deinit();
    try standby.ready();
    try testing.expectError(error.InvalidState, standby.client.enqueueCommand(.{ .PREPARE = .{ .pin = plan().pin, .candidateRef = "v2" } }));
    var coordinator = try Fixture.init(.coordinator);
    defer coordinator.deinit();
    try coordinator.ready();
    try coordinator.sendEnvelope(message(.{ .BIND = .{ .role = .candidate, .plan = plan() } }, 1, tx));
    try testing.expectError(error.InvalidDirection, coordinator.pump(1));
}

test "partial header idle timeout and clock regression fail closed" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.sendBytes("\x00\x00");
    try testing.expect((try fixture.pump(1)) == .idle);
    try testing.expectError(error.Timeout, fixture.pump(5_000_000_001));
    try testing.expect(fixture.client.failed);
    var regressed = try Fixture.init(.initial_previous);
    defer regressed.deinit();
    try testing.expect((try regressed.pump(10)) == .idle);
    try testing.expectError(error.ClockRegression, regressed.pump(9));
}

test "unknown ACK replay and early BIND fail closed" {
    var unknown = try Fixture.init(.initial_previous);
    defer unknown.deinit();
    try unknown.sendEnvelope(message(.{ .HELLO_ACK = .{} }, 1, ""));
    try testing.expectError(error.InvalidCorrelation, unknown.pump(1));
    var replay = try Fixture.init(.initial_previous);
    defer replay.deinit();
    try replay.ready();
    try replay.sendEnvelope(message(.{ .UPDATE_CAPABILITIES_ACK = .{} }, 3, ""));
    try testing.expectError(error.InvalidCorrelation, replay.pump(1));
    var early = try Fixture.init(.gated_standby);
    defer early.deinit();
    try early.sendEnvelope(message(.{ .BIND = .{ .role = .candidate, .plan = plan() } }, 1, tx));
    try testing.expectError(error.InvalidState, early.pump(1));
}

test "crossed commands prioritize response and retirement occurs after full write" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    fixture.client.session.tx = tx.*;
    fixture.client.session.tx_len = 32;
    try fixture.client.enqueueCommand(.{ .CANCEL = .{} });
    try fixture.receive(message(.{ .QUIESCE = .{} }, 1, tx));
    const request = message(.{ .QUIESCE = .{} }, 1, tx);
    try fixture.client.respond(request, .{ .QUIESCED = .{} });
    try testing.expect(fixture.client.session.host.pending != null);
    try fixture.written(.QUIESCED);
    try testing.expect(fixture.client.session.host.pending == null);
    try testing.expect(fixture.client.session.child.pending != null);
    try fixture.written(.CANCEL);
    try fixture.receive(message(.{ .CANCEL_ACK = .{} }, 4, tx));
    try testing.expectEqualStrings("", fixture.client.session.transaction());
    try fixture.client.enqueueCommand(.{ .PREPARE = .{ .pin = plan().pin, .candidateRef = "v2" } });
    try testing.expectEqual(@as(u64, 6), fixture.client.session.child.next);
}

test "retirement written event owns body and preserves counters for next update" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    fixture.client.session.tx = tx.*;
    fixture.client.session.tx_len = 32;
    fixture.client.session.role = .candidate;
    try fixture.receive(message(.{ .RETIRED = .{} }, 1, tx));
    try fixture.client.respond(message(.{ .RETIRED = .{} }, 1, tx), .{ .RETIRED_ACK = .{} });
    try testing.expectEqualStrings(tx, fixture.client.session.transaction());
    var event = try fixture.pump(1);
    defer deinitEvent(&event);
    try testing.expect(event == .written);
    try testing.expectEqualStrings(tx, event.written.envelope.tx);
    try testing.expectEqualStrings("", fixture.client.session.transaction());
    try testing.expectEqual(wire.Role.previous, fixture.client.session.role);
    try fixture.client.enqueueCommand(.{ .PREPARE = .{ .pin = plan().pin, .candidateRef = "v2" } });
    try testing.expectEqual(@as(u64, 5), fixture.client.session.child.next);
    try testing.expectEqual(@as(u64, 2), fixture.client.session.host.next);
}

test "EOF requires explicit drain and incomplete drain is rejected" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try testing.expectEqual(@as(c_int, 0), shutdown(fixture.peer, 1));
    try testing.expectError(error.UnexpectedEOF, fixture.pump(1));
    var expected = try Fixture.init(.initial_previous);
    defer expected.deinit();
    try expected.client.expectDrain();
    try testing.expectEqual(@as(c_int, 0), shutdown(expected.peer, 1));
    try testing.expect((try expected.pump(1)) == .drained);
    var partial = try Fixture.init(.initial_previous);
    defer partial.deinit();
    try partial.client.expectDrain();
    try partial.sendBytes("\x00");
    try testing.expect((try partial.pump(1)) == .idle);
    try testing.expectEqual(@as(c_int, 0), shutdown(partial.peer, 1));
    try testing.expectError(error.InvalidFrame, partial.pump(1));
}

test "cancellation deadline and changed peer prevent effects and writes" {
    var cancelled = try Fixture.init(.initial_previous);
    defer cancelled.deinit();
    try testing.expectError(error.Cancelled, cancelled.client.pump(1, 2, true));
    var expired = try Fixture.init(.initial_previous);
    defer expired.deinit();
    try testing.expectError(error.Timeout, expired.client.pump(2, 2, false));
    var changed = try Fixture.init(.initial_previous);
    defer changed.deinit();
    try changed.client.begin("fixture", null);
    authentication_failure = true;
    defer authentication_failure = false;
    try testing.expectError(error.PeerIdentityMismatch, changed.pump(1));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), read(changed.peer, &byte, byte.len));
}

test "partial response retains pending command and queue owns caller body" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    fixture.client.session.tx = tx.*;
    fixture.client.session.tx_len = 32;
    const buffer_size: c_int = 1024;
    try testing.expectEqual(@as(c_int, 0), setsockopt(fixture.client.connection.fd, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &buffer_size, @sizeOf(c_int)));
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(testing.allocator);
    try paths.append(testing.allocator, '[');
    for (0..7) |index| {
        if (index != 0) try paths.append(testing.allocator, ',');
        try paths.append(testing.allocator, '"');
        try paths.appendNTimes(testing.allocator, 'x', 4000);
        try paths.append(testing.allocator, '"');
    }
    try paths.append(testing.allocator, ']');
    var pin = plan().pin;
    pin.flaggedPathsJson = paths.items;
    const complete = wire.Complete{ .pin = pin, .swappingAt = 123, .outcome = .done };
    const request = message(.{ .COMPLETE = complete }, 1, tx);
    const framed = try wire.frame(testing.allocator, request);
    defer testing.allocator.free(framed);
    var offset: usize = 0;
    var received: ?wire.Parsed = null;
    defer if (received) |*parsed| parsed.deinit();
    while (offset < framed.len) {
        const end = @min(offset + 2048, framed.len);
        try fixture.sendBytes(framed[offset..end]);
        offset = end;
        var event = try fixture.pump(1);
        if (event == .received) {
            received = event.received;
        } else {
            try testing.expect(event == .idle);
            deinitEvent(&event);
        }
    }
    try testing.expect(received != null);
    try fixture.client.respond(received.?.envelope, .{ .COMPLETE_ACK = complete });
    @memset(paths.items, 'z');
    var event = try fixture.pump(1);
    try testing.expect(event == .idle);
    try testing.expect(fixture.client.outgoing.offset > 0);
    try testing.expect(fixture.client.session.host.pending != null);
    var collected: std.ArrayList(u8) = .empty;
    defer collected.deinit(testing.allocator);
    var completed = false;
    for (0..100) |_| {
        var bytes: [4096]u8 = undefined;
        const count = read(fixture.peer, &bytes, bytes.len);
        if (count > 0) try collected.appendSlice(testing.allocator, bytes[0..@intCast(count)]);
        event = try fixture.pump(1);
        if (event == .written) {
            try testing.expectEqual(wire.Op.COMPLETE_ACK, event.written.envelope.op);
            try testing.expectEqual(@as(u8, '['), event.written.envelope.body.COMPLETE_ACK.pin.flaggedPathsJson[0]);
            deinitEvent(&event);
            completed = true;
            break;
        }
        try testing.expect(fixture.client.session.host.pending != null);
    }
    try testing.expect(completed);
    try testing.expect(fixture.client.session.host.pending == null);
}

test "effect proof requires exact authenticated command and handoff claim is single use" {
    var missing = try Fixture.init(.initial_previous);
    defer missing.deinit();
    try missing.ready();
    const source = wire.Participant{ .role = .previous, .generation = 7, .pid = 2, .uid = 501, .auditToken = @splat(1), .birthSeconds = "1", .birthMicroseconds = 0 };
    var recipient = source;
    recipient.role = .coordinator;
    recipient.generation = 8;
    const facts = wire.GrantFacts{ .handoff = .previous_to_coordinator, .source = source, .recipient = recipient, .homeId = plan().homeId };
    const request = message(.{ .LOCK_TRANSFER = facts }, 1, tx);
    try testing.expectError(error.InvalidState, missing.client.claimHandoff(request));
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    fixture.client.session.tx = tx.*;
    fixture.client.session.tx_len = 32;
    try fixture.client.enqueueCommand(.{ .CANCEL = .{} });
    try fixture.receive(request);
    try fixture.client.authenticateEffect(request);
    try fixture.client.claimHandoff(request);
    try testing.expectError(error.InvalidState, fixture.client.claimHandoff(request));
    var changed = try Fixture.init(.initial_previous);
    defer changed.deinit();
    try changed.ready();
    changed.client.session.tx = tx.*;
    changed.client.session.tx_len = 32;
    try changed.receive(request);
    var forged = request;
    forged.body.LOCK_TRANSFER.homeId.inode = "999";
    try testing.expectError(error.InvalidCorrelation, changed.client.claimHandoff(forged));
}

test "effect proof survives opposite response and expires after response full write" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    fixture.client.session.tx = tx.*;
    fixture.client.session.tx_len = 32;
    try fixture.client.enqueueCommand(.{ .DRAINED = .{ .handoff = .previous_to_coordinator } });
    try fixture.written(.DRAINED);
    const request = message(.{ .QUIESCE = .{} }, 1, tx);
    try fixture.receive(request);
    try fixture.receive(message(.{ .DRAINED_ACK = .{} }, 4, tx));
    try fixture.client.authenticateEffect(request);
    try fixture.client.respond(request, .{ .QUIESCED = .{} });
    try fixture.client.authenticateEffect(request);
    try fixture.written(.QUIESCED);
    try testing.expectError(error.InvalidState, fixture.client.authenticateEffect(request));
}

test "input size limit and expected drain forbid late commands" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, wire.max_frame_bytes + 1, .big);
    try fixture.sendBytes(&header);
    try testing.expectError(error.InvalidFrame, fixture.pump(1));
    var drained = try Fixture.init(.initial_previous);
    defer drained.deinit();
    try drained.client.expectDrain();
    try testing.expectError(error.InvalidState, drained.client.begin("fixture", null));
    var capped = try Fixture.init(.initial_previous);
    defer capped.deinit();
    const oversized = try testing.allocator.alloc(u8, wire.max_queue_bytes + 1);
    defer testing.allocator.free(oversized);
    try testing.expectError(error.QueueFull, capped.client.incoming.feed(testing.allocator, oversized, 1));
}

test "gated survivor is promoted only after full retirement acknowledgement" {
    var fixture = try Fixture.init(.gated_standby);
    defer fixture.deinit();
    try fixture.ready();
    const binding = message(.{ .BIND = .{ .role = .candidate, .plan = plan() } }, 1, tx);
    try fixture.receive(binding);
    try fixture.client.respond(binding, .{ .BOUND = .{} });
    try fixture.written(.BOUND);
    const retirement = message(.{ .RETIRED = .{} }, 2, tx);
    try fixture.receive(retirement);
    try fixture.client.respond(retirement, .{ .RETIRED_ACK = .{} });
    try testing.expectEqual(transport.Mode.gated_standby, fixture.client.mode);
    try fixture.written(.RETIRED_ACK);
    try testing.expectEqual(transport.Mode.initial_previous, fixture.client.mode);
    try fixture.client.enqueueCommand(.{ .PREPARE = .{ .pin = plan().pin, .candidateRef = "v2" } });
    try testing.expectEqual(@as(u64, 4), fixture.client.session.child.next);
}

test "one authenticated command cannot queue two responses" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    fixture.client.session.tx = tx.*;
    fixture.client.session.tx_len = 32;
    const request = message(.{ .QUIESCE = .{} }, 1, tx);
    try fixture.receive(request);
    try fixture.client.respond(request, .{ .QUIESCED = .{} });
    try testing.expectError(error.OutstandingCommand, fixture.client.respond(request, .{ .QUIESCED = .{} }));
}

test "binding proof survives BOUND full write and rejects second claim" {
    var fixture = try Fixture.init(.gated_standby);
    defer fixture.deinit();
    try fixture.ready();
    const binding = message(.{ .BIND = .{ .role = .candidate, .plan = plan() } }, 1, tx);
    try fixture.receive(binding);
    try fixture.client.respond(binding, .{ .BOUND = .{} });
    try fixture.written(.BOUND);
    try fixture.client.claimBinding(binding);
    try testing.expectError(error.InvalidState, fixture.client.claimBinding(binding));
}

test "binding proof is minted by authenticated reserved response and cleared by cancel" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    try fixture.client.enqueueCommand(.{ .PREPARE = .{ .pin = plan().pin, .candidateRef = "v2" } });
    try fixture.written(.PREPARE);
    const reserved = message(.{ .PREPARED = .{ .reserved = .{ .result = .reserved, .transaction = tx, .plan = plan() } } }, 4, "");
    try fixture.receive(reserved);
    try fixture.client.claimBinding(reserved);
    try fixture.client.enqueueCommand(.{ .CANCEL = .{} });
    try fixture.written(.CANCEL);
    try fixture.receive(message(.{ .CANCEL_ACK = .{} }, 5, tx));
    try testing.expect(fixture.client.binding_digest == null);
}

test "binding proof rejects raw metadata and altered plan" {
    var missing = try Fixture.init(.coordinator);
    defer missing.deinit();
    try missing.ready();
    const binding = message(.{ .BIND = .{ .role = .coordinator, .plan = plan() } }, 1, tx);
    try testing.expectError(error.InvalidState, missing.client.claimBinding(binding));
    var changed = try Fixture.init(.coordinator);
    defer changed.deinit();
    try changed.ready();
    try changed.receive(binding);
    var forged = binding;
    forged.body.BIND.plan.port = 9090;
    try testing.expectError(error.InvalidCorrelation, changed.client.claimBinding(forged));
}

fn responseEffect(client: *transport.Transport, envelope: wire.Envelope, effects: *usize) !void {
    try client.authenticateResponse(envelope);
    effects.* += 1;
}

fn writtenEffect(client: *transport.Transport, envelope: wire.Envelope, effects: *usize) !void {
    try client.authenticateWritten(envelope);
    effects.* += 1;
}

test "response provenance requires an observed matching response and is consumed once" {
    var missing = try Fixture.init(.initial_previous);
    defer missing.deinit();
    const response = message(.{ .PREPARED = .{ .rejected = .{ .result = .rejected, .reason = .busy } } }, 4, "");
    var effects: usize = 0;
    try testing.expectError(error.InvalidState, responseEffect(&missing.client, response, &effects));
    try testing.expectEqual(@as(usize, 0), effects);
    try testing.expect(missing.client.failed);
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    try fixture.client.enqueueCommand(.{ .PREPARE = .{ .pin = plan().pin, .candidateRef = "v2" } });
    try fixture.written(.PREPARE);
    try fixture.receive(response);
    try responseEffect(&fixture.client, response, &effects);
    try testing.expectEqual(@as(usize, 1), effects);
    try testing.expect(fixture.client.response_digest == null);
    try testing.expectError(error.InvalidState, responseEffect(&fixture.client, response, &effects));
    try testing.expectEqual(@as(usize, 1), effects);
    try testing.expect(fixture.client.failed);
}

test "response provenance rejects a forged body after actual matching receipt" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    try fixture.client.enqueueCommand(.{ .PREPARE = .{ .pin = plan().pin, .candidateRef = "v2" } });
    try fixture.written(.PREPARE);
    const response = message(.{ .PREPARED = .{ .rejected = .{ .result = .rejected, .reason = .busy } } }, 4, "");
    try fixture.receive(response);
    var forged = response;
    forged.body.PREPARED.rejected.reason = .ineligible;
    var effects: usize = 0;
    try testing.expectError(error.InvalidCorrelation, responseEffect(&fixture.client, forged, &effects));
    try testing.expectEqual(@as(usize, 0), effects);
    try testing.expect(fixture.client.failed);
    try testing.expectEqual(@as(c_int, -1), fixture.client.connection.fd);
}

test "response provenance checks live peer before consuming actual response" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    const response = message(.{ .UPDATE_CAPABILITIES_ACK = .{} }, 3, "");
    authentication_failure = true;
    defer authentication_failure = false;
    var effects: usize = 0;
    try testing.expectError(error.PeerIdentityMismatch, responseEffect(&fixture.client, response, &effects));
    try testing.expectEqual(@as(usize, 0), effects);
    try testing.expect(fixture.client.failed);
}

test "write provenance cannot be claimed for an enqueued unsent frame" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.client.begin("fixture", null);
    const queued = message(.{ .HELLO = .{ .backend = .zig, .version = "fixture", .commit = null, .controlProtocol = 1 } }, 1, "");
    try testing.expect(fixture.client.outgoing.queued_bytes > 0);
    try testing.expect(fixture.client.written_digest == null);
    var effects: usize = 0;
    try testing.expectError(error.InvalidState, writtenEffect(&fixture.client, queued, &effects));
    try testing.expectEqual(@as(usize, 0), effects);
    try testing.expect(fixture.client.failed);
}

test "write provenance remains unavailable while actual socket write is partial" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.ready();
    try fixture.client.authenticateWritten(message(.{ .UPDATE_CAPABILITIES = .{ .embeddedSelfupdate = 1, .updateRequestsABI = 1 } }, 3, ""));
    const buffer_size: c_int = 1024;
    try testing.expectEqual(@as(c_int, 0), setsockopt(fixture.client.connection.fd, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &buffer_size, @sizeOf(c_int)));
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(testing.allocator);
    try paths.append(testing.allocator, '[');
    for (0..7) |index| {
        if (index != 0) try paths.append(testing.allocator, ',');
        try paths.append(testing.allocator, '"');
        try paths.appendNTimes(testing.allocator, 'x', 4000);
        try paths.append(testing.allocator, '"');
    }
    try paths.append(testing.allocator, ']');
    var pin = plan().pin;
    pin.flaggedPathsJson = paths.items;
    const prepare = wire.Body{ .PREPARE = .{ .pin = pin, .candidateRef = "v2" } };
    try fixture.client.enqueueCommand(prepare);
    var event = try fixture.pump(1);
    defer deinitEvent(&event);
    try testing.expect(event == .idle);
    try testing.expect(fixture.client.outgoing.offset > 0);
    try testing.expect(fixture.client.outgoing.offset < fixture.client.outgoing.active.?.len);
    try testing.expect(fixture.client.session.child.pending != null);
    try testing.expect(fixture.client.written_digest == null);
    var effects: usize = 0;
    try testing.expectError(error.InvalidState, writtenEffect(&fixture.client, message(prepare, 4, ""), &effects));
    try testing.expectEqual(@as(usize, 0), effects);
    try testing.expect(fixture.client.failed);
}

test "write provenance accepts an independent copied arena after caller mutation and rejects replay" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    const version = try testing.allocator.dupe(u8, "fixture");
    defer testing.allocator.free(version);
    try fixture.client.begin(version, null);
    @memset(version, 'x');
    var event = try fixture.pump(1);
    try testing.expect(event == .written);
    try testing.expectEqualStrings("fixture", event.written.envelope.body.HELLO.version);
    const encoded = try wire.encode(testing.allocator, event.written.envelope);
    defer testing.allocator.free(encoded);
    var copied = try wire.decode(testing.allocator, encoded);
    defer copied.deinit();
    try testing.expect(copied.envelope.body.HELLO.version.ptr != event.written.envelope.body.HELLO.version.ptr);
    deinitEvent(&event);
    var effects: usize = 0;
    try writtenEffect(&fixture.client, copied.envelope, &effects);
    try testing.expectEqual(@as(usize, 1), effects);
    try testing.expect(fixture.client.written_digest == null);
    try testing.expectError(error.InvalidState, writtenEffect(&fixture.client, copied.envelope, &effects));
    try testing.expectEqual(@as(usize, 1), effects);
    try testing.expect(fixture.client.failed);
}

test "write provenance rejects body mutation of actual fully written event" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    try fixture.client.begin("fixture", null);
    var event = try fixture.pump(1);
    defer deinitEvent(&event);
    try testing.expect(event == .written);
    var forged = event.written.envelope;
    forged.body.HELLO.version = "changed";
    var effects: usize = 0;
    try testing.expectError(error.InvalidCorrelation, writtenEffect(&fixture.client, forged, &effects));
    try testing.expectEqual(@as(usize, 0), effects);
    try testing.expect(fixture.client.failed);
}

test "crossed response and host command preserve separate provenance in either stream order" {
    for ([_]bool{ false, true }) |response_first| {
        var fixture = try Fixture.init(.initial_previous);
        defer fixture.deinit();
        try fixture.ready();
        fixture.client.session.tx = tx.*;
        fixture.client.session.tx_len = 32;
        const drained = message(.{ .DRAINED = .{ .handoff = .previous_to_coordinator } }, 4, tx);
        try fixture.client.enqueueCommand(drained.body);
        try fixture.written(.DRAINED);
        const response = message(.{ .DRAINED_ACK = .{} }, 4, tx);
        const request = message(.{ .QUIESCE = .{} }, 1, tx);
        const response_frame = try wire.frame(testing.allocator, response);
        defer testing.allocator.free(response_frame);
        const request_frame = try wire.frame(testing.allocator, request);
        defer testing.allocator.free(request_frame);
        const combined = try std.mem.concat(testing.allocator, u8, if (response_first) &.{ response_frame, request_frame } else &.{ request_frame, response_frame });
        defer testing.allocator.free(combined);
        try fixture.sendBytes(combined);
        for (0..2) |_| {
            var event = try fixture.pump(1);
            defer deinitEvent(&event);
            try testing.expect(event == .received);
        }
        var effects: usize = 0;
        try responseEffect(&fixture.client, response, &effects);
        try fixture.client.authenticateEffect(request);
        try writtenEffect(&fixture.client, drained, &effects);
        try fixture.client.authenticateEffect(request);
        try testing.expectEqual(@as(usize, 2), effects);
        try fixture.client.respond(request, .{ .QUIESCED = .{} });
        var completed = try fixture.pump(1);
        defer deinitEvent(&completed);
        try testing.expect(completed == .written);
        try writtenEffect(&fixture.client, completed.written.envelope, &effects);
        try testing.expectEqual(@as(usize, 3), effects);
    }
}

test "cleanup metadata alone cannot authenticate a response or written effect" {
    var response_fixture = try Fixture.init(.coordinator);
    defer response_fixture.deinit();
    try response_fixture.ready();
    var cleanups: usize = 0;
    try testing.expectError(error.InvalidCorrelation, responseEffect(&response_fixture.client, message(.{ .CLEANED_ACK = .{} }, 3, tx), &cleanups));
    try testing.expectEqual(@as(usize, 0), cleanups);
    try testing.expect(response_fixture.client.failed);
    var written_fixture = try Fixture.init(.coordinator);
    defer written_fixture.deinit();
    try written_fixture.ready();
    try testing.expectError(error.InvalidCorrelation, writtenEffect(&written_fixture.client, message(.{ .CLEANED = .{} }, 3, tx), &cleanups));
    try testing.expectEqual(@as(usize, 0), cleanups);
    try testing.expect(written_fixture.client.failed);
}

test "explicit drain revokes copied actual written and response proofs before cleanup" {
    for ([_]bool{ false, true }) |claim_response| {
        var fixture = try Fixture.init(.initial_previous);
        defer fixture.deinit();
        try fixture.client.begin("fixture", null);
        try fixture.written(.HELLO);
        try fixture.receive(message(.{ .HELLO_ACK = .{} }, 1, ""));
        try fixture.client.activeReady(8080, "01234567-89ab-cdef-0123-456789abcdef", "fixture", null);
        try fixture.written(.ACTIVE_READY);
        try fixture.receive(message(.{ .ACTIVE_READY_ACK = .{} }, 2, ""));
        try fixture.client.capabilities();
        var written = try fixture.pump(1);
        try testing.expect(written == .written);
        try testing.expectEqual(wire.Op.UPDATE_CAPABILITIES, written.written.envelope.op);
        const written_encoded = try wire.encode(testing.allocator, written.written.envelope);
        defer testing.allocator.free(written_encoded);
        var copied_written = try wire.decode(testing.allocator, written_encoded);
        defer copied_written.deinit();
        deinitEvent(&written);
        try fixture.sendEnvelope(message(.{ .UPDATE_CAPABILITIES_ACK = .{} }, 3, ""));
        var received = try fixture.pump(1);
        try testing.expect(received == .received);
        try testing.expectEqual(wire.Op.UPDATE_CAPABILITIES_ACK, received.received.envelope.op);
        const response_encoded = try wire.encode(testing.allocator, received.received.envelope);
        defer testing.allocator.free(response_encoded);
        var copied_response = try wire.decode(testing.allocator, response_encoded);
        defer copied_response.deinit();
        deinitEvent(&received);
        try testing.expect(fixture.client.written_digest != null);
        try testing.expect(fixture.client.response_digest != null);
        try fixture.client.expectDrain();
        try testing.expect(fixture.client.written_digest == null);
        try testing.expect(fixture.client.response_digest == null);
        var cleanups: usize = 0;
        if (claim_response) {
            try testing.expectError(error.InvalidState, responseEffect(&fixture.client, copied_response.envelope, &cleanups));
        } else {
            try testing.expectError(error.InvalidState, writtenEffect(&fixture.client, copied_written.envelope, &cleanups));
        }
        try testing.expectEqual(@as(usize, 0), cleanups);
        try testing.expect(fixture.client.failed);
        try testing.expectEqual(@as(c_int, -1), fixture.client.connection.fd);
    }
}

fn discardedFixture() !Fixture {
    var fixture = try Fixture.init(.coordinator);
    errdefer fixture.deinit();
    try fixture.ready();
    const binding = message(.{ .BIND = .{ .role = .coordinator, .plan = plan() } }, 1, tx);
    try fixture.receive(binding);
    try fixture.client.respond(binding, .{ .BOUND = .{} });
    try fixture.written(.BOUND);
    try fixture.client.authenticateWritten(message(.{ .BOUND = .{} }, 1, tx));
    try fixture.receive(message(.{ .DISCARD = .{} }, 2, tx));
    try fixture.client.respond(message(.{ .DISCARD = .{} }, 2, tx), .{ .DISCARDED = .{} });
    return fixture;
}

test "discard drain keeps the owned descriptor until actual host EOF without effect authority" {
    var fixture = try discardedFixture();
    defer fixture.deinit();
    var written = try fixture.pump(1);
    defer deinitEvent(&written);
    try testing.expect(written == .written);
    try fixture.client.beginDiscardDrain(written.written.envelope);
    try testing.expect(fixture.client.expect_eof);
    try testing.expect(fixture.client.written_digest == null);
    try testing.expect(fixture.client.binding_digest == null);
    var bytes: [wire.max_queue_bytes]u8 = undefined;
    try testing.expect(read(fixture.peer, &bytes, bytes.len) > 0);
    try testing.expectEqual(@as(isize, 0), read(fixture.peer, &bytes, bytes.len));
    const authenticated = authentication_count;
    authentication_failure = true;
    defer authentication_failure = false;
    try testing.expect((try fixture.pump(2)) == .idle);
    try testing.expectEqual(@as(c_int, 0), close(fixture.peer));
    fixture.peer = -1;
    try testing.expect((try fixture.pump(3)) == .drained);
    try testing.expectEqual(authenticated, authentication_count);
    try testing.expectError(error.Unavailable, fixture.client.authenticateWritten(written.written.envelope));
}

test "discard drain requires actual fully written response and live authentication" {
    var unsent = try discardedFixture();
    defer unsent.deinit();
    try testing.expectError(error.InvalidState, unsent.client.beginDiscardDrain(message(.{ .DISCARDED = .{} }, 2, tx)));
    var changed = try discardedFixture();
    defer changed.deinit();
    var written = try changed.pump(1);
    defer deinitEvent(&written);
    authentication_failure = true;
    defer authentication_failure = false;
    try testing.expectError(error.PeerIdentityMismatch, changed.client.beginDiscardDrain(written.written.envelope));
}

test "discard drain rejects every extra byte and retains the original deadline" {
    for ([_]bool{ false, true }) |extra_byte| {
        var fixture = try discardedFixture();
        defer fixture.deinit();
        var written = try fixture.pump(1);
        defer deinitEvent(&written);
        try fixture.client.beginDiscardDrain(written.written.envelope);
        if (extra_byte) {
            try fixture.sendBytes("x");
            try testing.expectError(error.InvalidFrame, fixture.pump(2));
        } else {
            try testing.expect((try fixture.pump(2)) == .idle);
            try testing.expectError(error.Timeout, fixture.client.pump(3, 3, false));
        }
        try testing.expect(fixture.client.failed);
        try testing.expectEqual(@as(c_int, -1), fixture.client.connection.fd);
    }
}

test "connection owns descriptor and closed state precedes platform authentication" {
    var fixture = try Fixture.init(.initial_previous);
    defer fixture.deinit();
    const descriptor = fixture.client.connection.fd;
    fixture.client.connection.close();
    try testing.expectEqual(@as(c_int, -1), fcntl(descriptor, std.c.F.GETFD));
    try testing.expectEqual(@as(c_int, @backingInt(std.c.E.BADF)), std.c._errno().*);
    try testing.expectError(error.Closed, fixture.client.connection.authenticateLive());
    try testing.expectError(error.Closed, fixture.client.connection.authenticatePeerForDrain());
    fixture.client.connection.state = .connected;
    try testing.expectError(error.Closed, fixture.client.connection.authenticateLive());
    try testing.expectError(error.Closed, fixture.client.connection.authenticatePeerForDrain());
    if (@import("builtin").os.tag != .macos) {
        var live = try Fixture.init(.initial_previous);
        defer live.deinit();
        try testing.expectError(error.UnsupportedPlatform, live.client.connection.authenticateLive());
        try testing.expectError(error.UnsupportedPlatform, live.client.connection.authenticatePeerForDrain());
        try testing.expectError(error.UnsupportedPlatform, @import("control_startup.zig").connect(testing.io, testing.allocator, "/unused", epoch, 7));
    }
}
