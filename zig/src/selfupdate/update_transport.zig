const std = @import("std");
const builtin = @import("builtin");
const control = @import("control_startup.zig");
pub const wire = @import("update_wire.zig");

pub const Mode = enum { initial_previous, coordinator, gated_standby };
pub fn connect(io: std.Io, gpa: std.mem.Allocator, socket_path: []const u8, epoch: []const u8, generation: u64, mode: Mode) Error!Transport {
    var connection = try control.connect(io, gpa, socket_path, epoch, generation);
    errdefer connection.close();
    return Transport.init(connection, mode);
}
pub const Event = union(enum) { idle, received: wire.Parsed, written: wire.Parsed, drained };
pub const Error = control.Error || wire.Error || error{ Cancelled, Unavailable, UnexpectedEOF };
const PollFd = extern struct { fd: c_int, events: i16, revents: i16 = 0 };
extern "c" fn poll([*]PollFd, u32, c_int) c_int;
extern "c" fn recv(c_int, [*]u8, usize, c_int) isize;
extern "c" fn send(c_int, [*]const u8, usize, c_int) isize;
extern "c" fn shutdown(c_int, c_int) c_int;

pub const Transport = struct {
    connection: control.Connection,
    mode: Mode,
    session: wire.Session,
    incoming: wire.FrameQueue = .{},
    outgoing: wire.Outbox = .{},
    startup: enum { connected, hello_pending, hello, active_pending, ready, capabilities_pending, capable } = .connected,
    last_timestamp_ns: ?u64 = null,
    expect_eof: bool = false,
    discard_drain: bool = false,
    drained: bool = false,
    failed: bool = false,
    host_command_digest: ?[32]u8 = null,
    handoff_claimed: bool = false,
    response_queued: bool = false,
    binding_digest: ?[32]u8 = null,
    binding_transaction: [32]u8 = @splat(0),
    binding_claimed: bool = false,
    response_digest: ?[32]u8 = null,
    written_digest: ?[32]u8 = null,
    test_authentication: if (builtin.is_test) ?*const fn () Error!void else void = if (builtin.is_test) null else {},

    pub fn init(connection: control.Connection, mode: Mode) Error!Transport {
        if (connection.state != .connected) return error.InvalidState;
        return .{ .connection = connection, .mode = mode, .session = try wire.Session.init(&connection.epoch, connection.generation, if (mode == .coordinator) .coordinator else .previous) };
    }

    pub fn deinit(self: *Transport) void {
        self.incoming.deinit(self.connection.gpa);
        self.outgoing.deinit(self.connection.gpa);
        self.connection.close();
        self.failed = true;
        self.host_command_digest = null;
        self.binding_digest = null;
        self.response_digest = null;
        self.written_digest = null;
    }

    fn fail(self: *Transport) void {
        self.failed = true;
        self.host_command_digest = null;
        self.binding_digest = null;
        self.response_digest = null;
        self.written_digest = null;
        self.connection.close();
    }

    fn authenticate(self: *Transport) Error!void {
        if (self.failed or self.drained) return error.Unavailable;
        errdefer self.fail();
        if (builtin.is_test) {
            if (self.test_authentication) |authenticate_peer| return authenticate_peer();
        }
        if (self.expect_eof) return self.connection.authenticatePeerForDrain();
        return self.connection.authenticateLive();
    }

    pub fn authenticateEffect(self: *Transport, request: wire.Envelope) Error!void {
        try self.authenticate();
        errdefer self.fail();
        if (self.expect_eof or self.session.host.pending == null or wire.isResponse(request.op) or wire.commandDirection(request.op) != .host) return error.InvalidState;
        const expected = self.host_command_digest orelse return error.InvalidState;
        const actual = try self.commandDigest(request);
        if (!std.mem.eql(u8, &expected, &actual)) return error.InvalidCorrelation;
    }

    pub fn authenticateResponse(self: *Transport, response: wire.Envelope) Error!void {
        try self.authenticate();
        errdefer self.fail();
        if (self.expect_eof or !wire.isResponse(response.op)) return error.InvalidState;
        const expected = self.response_digest orelse return error.InvalidState;
        if (!std.mem.eql(u8, &expected, &try self.commandDigest(response))) return error.InvalidCorrelation;
        self.response_digest = null;
    }

    pub fn authenticateWritten(self: *Transport, envelope: wire.Envelope) Error!void {
        try self.authenticate();
        errdefer self.fail();
        if (self.expect_eof) return error.InvalidState;
        const expected = self.written_digest orelse return error.InvalidState;
        if (!std.mem.eql(u8, &expected, &try self.commandDigest(envelope))) return error.InvalidCorrelation;
        self.written_digest = null;
    }

    pub fn claimBinding(self: *Transport, envelope: wire.Envelope) Error!void {
        try self.authenticate();
        errdefer self.fail();
        if (self.expect_eof or self.binding_claimed) return error.InvalidState;
        const expected = self.binding_digest orelse return error.InvalidState;
        const actual = try self.commandDigest(envelope);
        if (!std.mem.eql(u8, &expected, &actual)) return error.InvalidCorrelation;
        const current = if (self.session.tx_len != 0) self.session.transaction() else if (self.session.staged_tx) |*staged| staged[0..] else return error.InvalidTransaction;
        if (!std.mem.eql(u8, current, &self.binding_transaction)) return error.InvalidTransaction;
        self.binding_claimed = true;
    }

    pub fn claimHandoff(self: *Transport, request: wire.Envelope) Error!void {
        try self.authenticateEffect(request);
        errdefer self.fail();
        if ((request.op != .LOCK_TRANSFER and request.op != .LOCK_GRANTED) or self.handoff_claimed) return error.InvalidState;
        self.handoff_claimed = true;
    }

    fn commandDigest(self: *Transport, envelope: wire.Envelope) Error![32]u8 {
        const encoded = try wire.encode(self.connection.gpa, envelope);
        defer self.connection.gpa.free(encoded);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(encoded, &digest, .{});
        return digest;
    }

    pub fn begin(self: *Transport, version: []const u8, commit: ?[]const u8) Error!void {
        try self.enqueueCommand(.{ .HELLO = .{ .backend = .zig, .version = version, .commit = commit, .controlProtocol = 1 } });
    }

    pub fn activeReady(self: *Transport, port: u16, instance_id: []const u8, version: []const u8, commit: ?[]const u8) Error!void {
        try self.enqueueCommand(.{ .ACTIVE_READY = .{ .port = port, .instanceId = instance_id, .version = version, .commit = commit } });
    }

    pub fn capabilities(self: *Transport) Error!void {
        try self.enqueueCommand(.{ .UPDATE_CAPABILITIES = .{ .embeddedSelfupdate = 1, .updateRequestsABI = 1 } });
    }

    pub fn enqueueCommand(self: *Transport, body: wire.Body) Error!void {
        try self.authenticate();
        errdefer self.fail();
        if (self.expect_eof) return error.InvalidState;
        const operation = std.meta.activeTag(body);
        if (wire.isResponse(operation) or wire.commandDirection(operation) != .child) return error.InvalidDirection;
        const next_startup: @FieldType(Transport, "startup") = switch (operation) {
            .HELLO => if (self.startup == .connected) .hello_pending else return error.InvalidState,
            .ACTIVE_READY => if (self.startup == .hello and self.mode == .initial_previous) .active_pending else if (self.startup == .capable and self.session.tx_len != 0 and self.session.role != .coordinator) .capable else return error.InvalidState,
            .UPDATE_CAPABILITIES => if ((self.mode == .initial_previous and self.startup == .ready) or (self.mode != .initial_previous and self.startup == .hello)) .capabilities_pending else return error.InvalidState,
            else => if (self.startup == .capable and (self.mode == .initial_previous or self.session.tx_len != 0)) .capable else return error.InvalidState,
        };
        const envelope = wire.Envelope{ .op = operation, .epoch = &self.session.epoch, .generation = self.session.generation, .tx = self.session.transaction(), .seq = self.session.child.next, .body = body };
        var observed = self.session;
        try observed.observe(.child, envelope);
        try self.outgoing.enqueue(self.connection.gpa, envelope);
        self.session = observed;
        self.startup = next_startup;
    }

    pub fn respond(self: *Transport, request: wire.Envelope, body: wire.Body) Error!void {
        try self.authenticateEffect(request);
        errdefer self.fail();
        if (self.response_queued) return error.OutstandingCommand;
        const operation = std.meta.activeTag(body);
        if (self.expect_eof or !wire.isResponse(operation) or wire.isResponse(request.op) or wire.commandDirection(request.op) != .host or !wire.respondsTo(request.op, operation)) return error.InvalidDirection;
        const envelope = wire.Envelope{ .op = operation, .epoch = request.epoch, .generation = request.generation, .tx = request.tx, .seq = request.seq, .body = body };
        var observed = self.session;
        try observed.observe(.child, envelope);
        try self.outgoing.enqueue(self.connection.gpa, envelope);
        self.response_queued = true;
    }

    pub fn expectDrain(self: *Transport) Error!void {
        try self.authenticate();
        errdefer self.fail();
        if (self.session.child.pending != null or self.session.host.pending != null or self.outgoing.queued_bytes != 0) return error.OutstandingCommand;
        self.expect_eof = true;
        self.response_digest = null;
        self.written_digest = null;
    }

    pub fn beginDiscardDrain(self: *Transport, envelope: wire.Envelope) Error!void {
        errdefer self.fail();
        if (envelope.op != .DISCARDED or self.session.role != .coordinator or self.discard_drain or self.incoming.bytes.items.len != 0) return error.InvalidState;
        try self.authenticateWritten(envelope);
        try self.expectDrain();
        self.binding_digest = null;
        self.host_command_digest = null;
        self.discard_drain = true;
        if (shutdown(self.connection.fd, 1) != 0) return error.TransportFailed;
    }

    fn pumpDiscardDrain(self: *Transport) Error!Event {
        if (!self.expect_eof or self.outgoing.queued_bytes != 0 or self.incoming.bytes.items.len != 0 or self.session.host.pending != null or self.session.child.pending != null or self.written_digest != null or self.response_digest != null or self.binding_digest != null or self.host_command_digest != null) return error.InvalidState;
        var byte: [1]u8 = undefined;
        const received = recv(self.connection.fd, &byte, byte.len, std.c.MSG.DONTWAIT);
        if (received == 0) {
            self.drained = true;
            return .drained;
        }
        if (received > 0) return error.InvalidFrame;
        if (std.c._errno().* == @backingInt(std.c.E.INTR) or std.c._errno().* == @backingInt(std.c.E.AGAIN)) return .idle;
        return error.TransportFailed;
    }

    fn receive(self: *Transport, now_ns: u64) Error!?wire.Parsed {
        var parsed = (try self.incoming.next(self.connection.gpa, now_ns)) orelse return null;
        errdefer parsed.deinit();
        try self.authenticate();
        if (self.expect_eof) return error.InvalidState;
        const envelope = parsed.envelope;
        var observed = self.session;
        if (envelope.op == .BIND) {
            if (self.startup != .capable or self.mode == .initial_previous or observed.tx_len != 0) return error.InvalidState;
            const role = envelope.body.BIND.role;
            if ((self.mode == .coordinator and role != .coordinator) or (self.mode == .gated_standby and role == .coordinator)) return error.InvalidDirection;
            observed.role = role;
            try observed.stageBinding(envelope.tx);
        } else if (!wire.isResponse(envelope.op) and self.startup != .capable) return error.InvalidState;
        try observed.observe(.host, envelope);
        switch (envelope.op) {
            .HELLO_ACK => if (self.startup == .hello_pending) {
                self.startup = .hello;
            } else return error.InvalidState,
            .ACTIVE_READY_ACK => if (self.startup == .active_pending) {
                self.startup = .ready;
            } else if (self.startup != .capable) return error.InvalidState,
            .UPDATE_CAPABILITIES_ACK => if (self.startup == .capabilities_pending) {
                self.startup = .capable;
            } else return error.InvalidState,
            else => {},
        }
        const binding_tx: ?[]const u8 = if (envelope.op == .BIND) envelope.tx else if (envelope.op == .PREPARED) switch (envelope.body.PREPARED) {
            .reserved => |reserved| reserved.transaction,
            .rejected => null,
        } else null;
        if (binding_tx) |transaction| {
            self.binding_digest = try self.commandDigest(envelope);
            self.binding_transaction = transaction[0..32].*;
            self.binding_claimed = false;
        }
        if (envelope.op == .CANCEL_ACK) self.binding_digest = null;
        if (!wire.isResponse(envelope.op)) {
            self.host_command_digest = try self.commandDigest(envelope);
            self.handoff_claimed = false;
        } else self.response_digest = try self.commandDigest(envelope);
        self.session = observed;
        return parsed;
    }

    pub fn pump(self: *Transport, now_ns: u64, deadline_ns: u64, cancelled: bool) Error!Event {
        if (self.failed) return error.Unavailable;
        errdefer self.fail();
        if (cancelled) return error.Cancelled;
        if (self.last_timestamp_ns) |last| if (now_ns < last) return error.ClockRegression;
        self.last_timestamp_ns = now_ns;
        if (now_ns >= deadline_ns) return error.Timeout;
        try self.incoming.checkDeadline(now_ns);
        if (self.drained) return .drained;
        if (self.discard_drain) return self.pumpDiscardDrain();
        try self.authenticate();
        if (try self.receive(now_ns)) |parsed| return .{ .received = parsed };
        var descriptor = PollFd{ .fd = self.connection.fd, .events = 1 | if (self.outgoing.queued_bytes != 0) @as(i16, 4) else @as(i16, 0) };
        const status = poll(@ptrCast(&descriptor), 1, 0);
        if (status < 0) {
            if (std.c._errno().* == @backingInt(std.c.E.INTR)) return .idle;
            return error.TransportFailed;
        }
        if (descriptor.revents & (8 | 32) != 0) return error.TransportFailed;
        if (descriptor.revents & (1 | 16) != 0) {
            var bytes: [4096]u8 = undefined;
            const available = wire.max_queue_bytes - self.incoming.bytes.items.len;
            if (available == 0) return error.QueueFull;
            try self.authenticate();
            const count = recv(self.connection.fd, &bytes, @min(bytes.len, available), std.c.MSG.DONTWAIT);
            if (count == 0) {
                try self.incoming.finish();
                if (!self.expect_eof or self.outgoing.queued_bytes != 0 or self.session.host.pending != null or self.session.child.pending != null) return error.UnexpectedEOF;
                try self.authenticate();
                self.drained = true;
                return .drained;
            }
            if (count < 0) {
                if (std.c._errno().* != @backingInt(std.c.E.INTR) and std.c._errno().* != @backingInt(std.c.E.AGAIN)) return error.TransportFailed;
            } else {
                try self.authenticate();
                try self.incoming.feed(self.connection.gpa, bytes[0..@intCast(count)], now_ns);
                if (try self.receive(now_ns)) |parsed| return .{ .received = parsed };
            }
        }
        if (descriptor.revents & 4 != 0) {
            if (self.outgoing.next()) |remaining| {
                const full = self.outgoing.active.?;
                var parsed = try wire.decode(self.connection.gpa, full[4..]);
                var transferred = false;
                defer if (!transferred) parsed.deinit();
                try self.authenticate();
                const count = send(self.connection.fd, remaining.ptr, remaining.len, std.c.MSG.DONTWAIT | std.c.MSG.NOSIGNAL);
                if (count <= 0) {
                    if (count < 0 and (std.c._errno().* == @backingInt(std.c.E.INTR) or std.c._errno().* == @backingInt(std.c.E.AGAIN))) return .idle;
                    return error.TransportFailed;
                }
                try self.authenticate();
                if (try self.outgoing.consume(self.connection.gpa, @intCast(count))) {
                    self.written_digest = try self.commandDigest(parsed.envelope);
                    if (wire.isResponse(parsed.envelope.op)) {
                        try self.session.observe(.child, parsed.envelope);
                        self.host_command_digest = null;
                        self.handoff_claimed = false;
                        self.response_queued = false;
                        if (parsed.envelope.op == .RETIRED_ACK) {
                            self.mode = .initial_previous;
                            self.binding_digest = null;
                        }
                    }
                    transferred = true;
                    return .{ .written = parsed };
                }
            }
        }
        return .idle;
    }
};
