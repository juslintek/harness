const std = @import("std");
const builtin = @import("builtin");
const control = @import("../selfupdate/control_startup.zig");
const update_transport = @import("../selfupdate/update_transport.zig");
const wire = @import("../selfupdate/update_wire.zig");
const fs_identity = @import("../fs_identity.zig");

const Audit = [8]u32;
const ProcessInfo = extern struct {
    flags: u32,
    status: u32,
    exit_status: u32,
    pid: u32,
    parent: u32,
    uid: u32,
    gid: u32,
    real_uid: u32,
    real_gid: u32,
    saved_uid: u32,
    saved_gid: u32,
    reserved: u32,
    command: [16]u8,
    name: [32]u8,
    files: u32,
    process_group: u32,
    job_control: u32,
    terminal: u32,
    terminal_group: u32,
    nice: i32,
    born_seconds: u64,
    born_microseconds: u64,
};
extern "c" var mach_task_self_: u32;
extern "c" fn task_name_for_pid(u32, i32, *u32) c_int;
extern "c" fn task_info(u32, u32, *Audit, *u32) c_int;
extern "c" fn mach_port_deallocate(u32, u32) c_int;
extern "c" fn proc_pidinfo(i32, c_int, u64, *anyopaque, c_int) c_int;
extern "c" fn geteuid() u32;

const Identity = struct {
    pid: i32,
    uid: u32,
    parent: u32,
    audit: Audit,
    born_seconds: u64,
    born_microseconds: u64,
};

const Role = enum { previous, coordinator, candidate };
const Participant = struct { identity: Identity, generation: u64, role: Role };
const Direction = enum { publication, adoption };
const Phase = enum { previous_to_coordinator, coordinator_to_candidate, candidate_to_coordinator, coordinator_to_previous };

const Context = struct {
    connection: *control.Connection,
    source: Participant,
    recipient: Participant,
    home: fs_identity.DirectoryIdentity,
    epoch: [32]u8,
    transaction: [32]u8,
    phase: Phase,
    active: bool = true,
};

const Backing = struct {
    transport: ?*update_transport.Transport = null,
    command: ?*const wire.Envelope = null,
    controller: ?*const Context = null,
    connection: *control.Connection,
    source: Participant,
    recipient: Participant,
    home: fs_identity.DirectoryIdentity,
    epoch: [32]u8,
    transaction: [32]u8,
    phase: Phase,
    direction: Direction,
    consumed: std.atomic.Value(bool) = .init(false),

    fn validate(self: *Backing, home: std.Io.Dir, direction: Direction) !void {
        if (self.consumed.load(.acquire)) return error.AuthorizationConsumed;
        if (self.direction != direction) return error.AuthorizationDirectionMismatch;
        if (self.transport) |transport| {
            try transport.authenticateEffect((self.command orelse return error.MissingController).*);
        } else if (!builtin.is_test) return error.MissingController;
        try self.connection.authenticateLive();
        const registered = self.controller orelse return error.MissingController;
        if (!registered.active or registered.connection != self.connection or registered.phase != self.phase) return error.InvalidTransferState;
        if (registered.source.role != self.source.role or registered.recipient.role != self.recipient.role) return error.ParticipantRoleMismatch;
        if (registered.source.generation != self.source.generation or registered.recipient.generation != self.recipient.generation) return error.GenerationMismatch;
        if (!std.meta.eql(registered.source.identity, self.source.identity) or !std.meta.eql(registered.recipient.identity, self.recipient.identity)) return error.ParticipantMismatch;
        if (!std.mem.eql(u8, &registered.epoch, &self.epoch)) return error.EpochMismatch;
        if (!std.mem.eql(u8, &registered.transaction, &self.transaction)) return error.TransactionMismatch;
        if (!std.meta.eql(registered.home, self.home)) return error.HomeIdentityMismatch;
        if (!std.mem.eql(u8, &self.epoch, &self.connection.epoch)) return error.EpochMismatch;
        try control.validateEpoch(&self.transaction);
        const local = if (direction == .publication) self.source else self.recipient;
        if (local.identity.pid != std.c.getpid()) return error.ParticipantMismatch;
        if (local.generation != self.connection.generation) return error.GenerationMismatch;
        const expected: [2]Role = switch (self.phase) {
            .previous_to_coordinator => .{ .previous, .coordinator },
            .coordinator_to_candidate => .{ .coordinator, .candidate },
            .candidate_to_coordinator => .{ .candidate, .coordinator },
            .coordinator_to_previous => .{ .coordinator, .previous },
        };
        if (self.source.role != expected[0] or self.recipient.role != expected[1]) return error.ParticipantRoleMismatch;
        if (self.source.generation == 0 or self.recipient.generation == 0 or self.source.identity.pid == self.recipient.identity.pid) return error.InvalidParticipant;
        const parent = std.math.cast(u32, self.connection.parent) orelse return error.ParticipantMismatch;
        if (self.source.identity.parent != parent or self.recipient.identity.parent != parent) return error.ParticipantMismatch;
        try unchanged(self.source.identity);
        try unchanged(self.recipient.identity);
        const actual = try fs_identity.descriptorIdentity(home);
        if (!std.meta.eql(actual, self.home)) return error.HomeIdentityMismatch;
    }
};

pub const Authorization = opaque {
    pub fn consumePublication(self: *Authorization, home: std.Io.Dir) !u64 {
        const backing: *Backing = @ptrCast(@alignCast(self));
        try backing.validate(home, .publication);
        if (backing.consumed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return error.AuthorizationConsumed;
        return @intCast(backing.recipient.identity.pid);
    }

    pub fn consumeAdoption(self: *Authorization, home: std.Io.Dir) !u64 {
        const backing: *Backing = @ptrCast(@alignCast(self));
        try backing.validate(home, .adoption);
        if (backing.consumed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return error.AuthorizationConsumed;
        return @intCast(backing.recipient.identity.pid);
    }
};

fn identity(pid: i32) !Identity {
    if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
    if (pid <= 1) return error.InvalidParticipant;
    var task: u32 = 0;
    if (task_name_for_pid(mach_task_self_, pid, &task) != 0 or task == 0) return error.ParticipantUnavailable;
    defer _ = mach_port_deallocate(mach_task_self_, task);
    var audit: Audit = undefined;
    var count: u32 = 8;
    if (task_info(task, 15, &audit, &count) != 0 or count != 8) return error.ParticipantUnavailable;
    var info: ProcessInfo = undefined;
    if (proc_pidinfo(pid, 3, 0, &info, @sizeOf(ProcessInfo)) != @sizeOf(ProcessInfo)) return error.ParticipantUnavailable;
    if (info.pid != @as(u32, @intCast(pid)) or audit[5] != info.pid or audit[1] != info.uid or info.uid != geteuid()) return error.ParticipantMismatch;
    return .{
        .pid = pid,
        .uid = info.uid,
        .parent = info.parent,
        .audit = audit,
        .born_seconds = info.born_seconds,
        .born_microseconds = info.born_microseconds,
    };
}

fn unchanged(expected: Identity) !void {
    if (!std.meta.eql(expected, try identity(expected.pid))) return error.ParticipantMismatch;
}

const NativeStage = enum { bound, commit_possible, quiescing, quiesced, publishing, published, adopting, holding, preparing, standby, activation_possible };
const Issued = struct { request: wire.Parsed, registered: Context, backing: Backing };
const Native = struct {
    gpa: std.mem.Allocator,
    transport: *update_transport.Transport,
    binding: wire.Parsed,
    home: fs_identity.DirectoryIdentity,
    stage: NativeStage = .bound,
    swapping_at: ?u64 = null,
    adopted_from: ?wire.Handoff = null,
    published_to: ?wire.Handoff = null,
    confirmed: bool = false,
    snapshot_ready: bool = false,
    restore_ready: bool = false,
    snapshot_started_seq: ?u64 = null,
    restore_started_seq: ?u64 = null,
    issued: [4]?*Issued = @splat(null),
    issued_count: usize = 0,
    current: ?*Issued = null,

    fn plan(self: *Native) *const wire.Plan {
        return switch (self.binding.envelope.body) {
            .BIND => |*bound| &bound.plan,
            .PREPARED => |*prepared| &prepared.reserved.plan,
            else => unreachable,
        };
    }

    fn check(self: *Native, home: std.Io.Dir) !void {
        try self.transport.connection.authenticateLive();
        if (!std.mem.eql(u8, self.transport.session.transaction(), self.transaction())) return error.TransactionMismatch;
        if (!std.meta.eql(try fs_identity.descriptorIdentity(home), self.home)) return error.HomeIdentityMismatch;
    }

    fn transaction(self: *Native) []const u8 {
        return switch (self.binding.envelope.body) {
            .BIND => self.binding.envelope.tx,
            .PREPARED => |prepared| prepared.reserved.transaction,
            else => unreachable,
        };
    }

    fn command(self: *Native, envelope: wire.Envelope) !void {
        try self.transport.authenticateEffect(envelope);
        if (!std.mem.eql(u8, envelope.tx, self.transaction())) return error.TransactionMismatch;
    }
};

pub const Controller = opaque {
    pub fn create(gpa: std.mem.Allocator, transport: *update_transport.Transport, binding: wire.Envelope, home: std.Io.Dir, version: []const u8, compiled_commit: []const u8) !*Controller {
        if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
        const role = transport.session.role;
        const plan = switch (binding.body) {
            .BIND => |bound| if (bound.role == role) bound.plan else return error.ParticipantRoleMismatch,
            .PREPARED => |prepared| switch (prepared) {
                .reserved => |reserved| if (transport.mode == .initial_previous and role == .previous) reserved.plan else return error.InvalidTransferState,
                .rejected => return error.InvalidTransferState,
            },
            else => return error.InvalidTransferState,
        };
        const local_release = if (role == .candidate) plan.candidate else plan.previous;
        if (!std.mem.eql(u8, local_release.version, version) or !std.mem.eql(u8, local_release.commit, compiled_commit) or
            !std.mem.eql(u8, plan.pin.commitSha, plan.candidate.commit)) return error.ReleaseMismatch;
        const actual_home = try fs_identity.descriptorIdentity(home);
        if (try std.fmt.parseInt(u64, plan.homeId.device, 10) != actual_home.device or
            try std.fmt.parseInt(u64, plan.homeId.inode, 10) != actual_home.inode) return error.HomeIdentityMismatch;
        const encoded = try wire.encode(gpa, binding);
        defer gpa.free(encoded);
        var owned = try wire.decode(gpa, encoded);
        errdefer owned.deinit();
        const native = try gpa.create(Native);
        errdefer gpa.destroy(native);
        try transport.claimBinding(binding);
        native.* = .{ .gpa = gpa, .transport = transport, .binding = owned, .home = actual_home };
        return @ptrCast(native);
    }

    pub fn deinit(self: *Controller) void {
        const native: *Native = @ptrCast(@alignCast(self));
        for (native.issued[0..native.issued_count]) |entry| {
            const issued = entry.?;
            issued.registered.active = false;
            issued.request.deinit();
            native.gpa.destroy(issued);
        }
        native.binding.deinit();
        native.gpa.destroy(native);
    }

    pub fn frozenPlan(self: *Controller) *const wire.Plan {
        const native: *Native = @ptrCast(@alignCast(self));
        return native.plan();
    }

    pub fn acceptedSwappingAt(self: *Controller) !u64 {
        const native: *Native = @ptrCast(@alignCast(self));
        return native.swapping_at orelse error.InvalidTransferState;
    }

    pub fn commit(self: *Controller, home: std.Io.Dir, swapping_at: u64) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        if (native.transport.mode != .initial_previous or native.stage != .bound or swapping_at == 0 or swapping_at > wire.max_integer) return error.InvalidTransferState;
        native.stage = .commit_possible;
        native.swapping_at = swapping_at;
        try native.transport.enqueueCommand(.{ .COMMIT = .{ .swappingAt = swapping_at } });
    }

    pub fn beginQuiesce(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (request.op == .QUIESCE) {
            if (native.stage != .commit_possible or native.transport.mode != .initial_previous or native.transport.session.child.pending != null) return error.InvalidTransferState;
        } else if (request.op == .ABORT) {
            if ((native.stage != .standby and native.stage != .preparing) or native.transport.session.role != .candidate) return error.InvalidTransferState;
        } else return error.InvalidTransferState;
        native.stage = .quiescing;
    }

    pub fn finishQuiesce(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (native.stage != .quiescing or (request.op != .QUIESCE and request.op != .ABORT)) return error.InvalidTransferState;
        native.stage = .quiesced;
    }

    pub fn authorize(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !*Authorization {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        const direction: Direction = switch (request.op) {
            .LOCK_TRANSFER => .publication,
            .LOCK_GRANTED => .adoption,
            else => return error.AuthorizationDirectionMismatch,
        };
        const facts = if (direction == .publication) request.body.LOCK_TRANSFER else request.body.LOCK_GRANTED;
        const role = native.transport.session.role;
        const allowed = if (direction == .publication) switch (facts.handoff) {
            .previous_to_coordinator => role == .previous and native.transport.mode == .initial_previous and native.stage == .quiesced,
            .candidate_to_coordinator => role == .candidate and native.stage == .quiesced,
            .coordinator_to_candidate => role == .coordinator and native.stage == .holding and native.confirmed and native.snapshot_ready and native.adopted_from == .previous_to_coordinator,
            .coordinator_to_previous => role == .coordinator and native.stage == .holding and native.confirmed and native.restore_ready and native.adopted_from == .candidate_to_coordinator,
        } else switch (facts.handoff) {
            .previous_to_coordinator => role == .coordinator and native.stage == .bound,
            .candidate_to_coordinator => role == .coordinator and native.stage == .published and native.published_to == .coordinator_to_candidate,
            .coordinator_to_candidate => role == .candidate and native.stage == .bound,
            .coordinator_to_previous => role == .previous and native.transport.mode == .gated_standby and native.stage == .bound,
        };
        if (!allowed) return error.InvalidTransferState;
        if (try std.fmt.parseInt(u64, facts.homeId.device, 10) != native.home.device or
            try std.fmt.parseInt(u64, facts.homeId.inode, 10) != native.home.inode) return error.HomeIdentityMismatch;
        const source = try observedParticipant(facts.source, native.transport.connection.parent);
        const recipient = try observedParticipant(facts.recipient, native.transport.connection.parent);
        const local = if (direction == .publication) source else recipient;
        if (local.identity.pid != std.c.getpid() or local.generation != native.transport.connection.generation or
            !std.mem.eql(u8, @tagName(local.role), @tagName(role)) or source.identity.pid == recipient.identity.pid) return error.ParticipantMismatch;
        const encoded = try wire.encode(native.gpa, request);
        defer native.gpa.free(encoded);
        var owned = try wire.decode(native.gpa, encoded);
        errdefer owned.deinit();
        if (native.issued_count == native.issued.len) return error.AuthorizationLimit;
        const issued = try native.gpa.create(Issued);
        errdefer native.gpa.destroy(issued);
        try native.transport.claimHandoff(request);
        if (native.current) |previous| previous.registered.active = false;
        issued.request = owned;
        const phase = std.meta.stringToEnum(Phase, @tagName(facts.handoff)) orelse unreachable;
        issued.registered = .{ .connection = &native.transport.connection, .source = source, .recipient = recipient, .home = native.home, .epoch = native.transport.connection.epoch, .transaction = native.transaction()[0..32].*, .phase = phase };
        issued.backing = .{ .controller = &issued.registered, .transport = native.transport, .command = &issued.request.envelope, .connection = &native.transport.connection, .source = source, .recipient = recipient, .home = native.home, .epoch = native.transport.connection.epoch, .transaction = native.transaction()[0..32].*, .phase = phase, .direction = direction };
        native.issued[native.issued_count] = issued;
        native.issued_count += 1;
        native.current = issued;
        native.stage = if (direction == .publication) .publishing else .adopting;
        native.confirmed = false;
        return @ptrCast(&issued.backing);
    }

    pub fn finishTransfer(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        const issued = native.current orelse return error.InvalidTransferState;
        const previous = issued.request.envelope;
        if (previous.op != request.op or previous.seq != request.seq or !issued.backing.consumed.load(.acquire)) return error.InvalidTransferState;
        if (native.stage == .publishing and request.op == .LOCK_TRANSFER) {
            native.published_to = request.body.LOCK_TRANSFER.handoff;
            native.stage = .published;
        } else if (native.stage == .adopting and request.op == .LOCK_GRANTED) {
            native.adopted_from = request.body.LOCK_GRANTED.handoff;
            native.stage = .holding;
        } else return error.InvalidTransferState;
    }

    pub fn confirm(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (request.op != .LOCK_CONFIRMED or (native.stage != .holding and native.stage != .published)) return error.InvalidTransferState;
        const expected = if (native.stage == .holding) native.adopted_from else native.published_to;
        if (request.body.LOCK_CONFIRMED.handoff != expected) return error.InvalidTransferState;
        native.confirmed = true;
    }

    pub fn beginSnapshot(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        const issued = native.current orelse return error.InvalidTransferState;
        if (request.op != .OLD_REAPED or native.transport.session.role != .coordinator or native.stage != .holding or
            !native.confirmed or native.adopted_from != .previous_to_coordinator or native.snapshot_ready or native.snapshot_started_seq != null or
            request.body.OLD_REAPED.generation != issued.registered.source.generation) return error.InvalidTransferState;
        try requireGone(issued.registered.source.identity.pid);
        native.swapping_at = request.body.OLD_REAPED.swappingAt;
        native.snapshot_started_seq = request.seq;
    }

    pub fn finishSnapshot(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (request.op != .OLD_REAPED or native.swapping_at == null or native.snapshot_ready or native.snapshot_started_seq != request.seq) return error.InvalidTransferState;
        native.snapshot_ready = true;
        native.snapshot_started_seq = null;
    }

    pub fn beginRestore(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        const issued = native.current orelse return error.InvalidTransferState;
        if (request.op != .CANDIDATE_REAPED or native.transport.session.role != .coordinator or native.stage != .holding or
            !native.confirmed or native.adopted_from != .candidate_to_coordinator or !native.snapshot_ready or native.restore_ready or native.restore_started_seq != null or
            request.body.CANDIDATE_REAPED.generation != issued.registered.source.generation) return error.InvalidTransferState;
        try requireGone(issued.registered.source.identity.pid);
        native.restore_started_seq = request.seq;
    }

    pub fn finishRestore(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (request.op != .CANDIDATE_REAPED or native.stage != .holding or native.restore_ready or native.restore_started_seq != request.seq) return error.InvalidTransferState;
        native.restore_ready = true;
        native.restore_started_seq = null;
    }

    pub fn beginStandby(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (request.op != .STANDBY_PREPARE or native.transport.session.role == .coordinator or native.stage != .holding or !native.confirmed) return error.InvalidTransferState;
        native.swapping_at = request.body.STANDBY_PREPARE.swappingAt;
        native.stage = .preparing;
    }

    pub fn finishStandby(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (request.op != .STANDBY_PREPARE or native.stage != .preparing) return error.InvalidTransferState;
        native.stage = .standby;
    }

    pub fn beginActivation(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !void {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        if (request.op != .ACTIVATE or native.stage != .standby or native.transport.session.role == .coordinator) return error.InvalidTransferState;
        native.stage = .activation_possible;
    }

    pub fn activeConfirmed(self: *Controller, home: std.Io.Dir, request: wire.Envelope) !wire.Outcome {
        const native: *Native = @ptrCast(@alignCast(self));
        try native.check(home);
        try native.command(request);
        const issued = native.current orelse return error.InvalidTransferState;
        if (request.op != .ACTIVE_CONFIRMED or native.transport.session.role != .coordinator or
            native.stage != .published or !native.confirmed or issued.backing.direction != .publication or
            !issued.backing.consumed.load(.acquire)) return error.InvalidTransferState;
        const expected: wire.Outcome = switch (native.published_to orelse return error.InvalidTransferState) {
            .coordinator_to_candidate => .done,
            .coordinator_to_previous => .rolled_back,
            else => return error.InvalidTransferState,
        };
        const body = request.body.ACTIVE_CONFIRMED;
        if (body.outcome != expected or !std.meta.eql(try observedParticipant(body.child, native.transport.connection.parent), issued.registered.recipient)) return error.ParticipantMismatch;
        native.stage = .activation_possible;
        return expected;
    }
};

fn requireGone(pid: i32) !void {
    const result = std.posix.system.kill(pid, @fromBackingInt(@intCast(0)));
    if (std.posix.errno(result) != .SRCH) return error.ParticipantStillPresent;
}

fn observedParticipant(facts: wire.Participant, parent: i32) !Participant {
    const pid = std.math.cast(i32, facts.pid) orelse return error.InvalidParticipant;
    const actual = try identity(pid);
    const parent_pid = std.math.cast(u32, parent) orelse return error.InvalidParticipant;
    if (actual.parent != parent_pid) return error.ParticipantMismatch;
    if (actual.uid != facts.uid or !std.mem.eql(u32, &actual.audit, &facts.auditToken) or
        actual.born_seconds != try std.fmt.parseInt(u64, facts.birthSeconds, 10) or actual.born_microseconds != facts.birthMicroseconds) return error.ParticipantMismatch;
    return .{ .identity = actual, .generation = facts.generation, .role = std.meta.stringToEnum(Role, @tagName(facts.role)) orelse unreachable };
}

pub const TestIssuer = if (builtin.is_test) struct {
    backing: Backing,
    registered: Context,

    pub fn init(connection: *control.Connection, home: std.Io.Dir, source_pid: i32, recipient_pid: i32, direction: Direction) !@This() {
        try connection.authenticateLive();
        var issuer: @This() = .{ .registered = undefined, .backing = .{
            .connection = connection,
            .source = .{ .identity = try identity(source_pid), .generation = 1, .role = .previous },
            .recipient = .{ .identity = try identity(recipient_pid), .generation = 2, .role = .coordinator },
            .home = try fs_identity.descriptorIdentity(home),
            .epoch = connection.epoch,
            .transaction = "11111111111111111111111111111111".*,
            .phase = .previous_to_coordinator,
            .direction = direction,
        } };
        issuer.registered = .{
            .connection = connection,
            .source = issuer.backing.source,
            .recipient = issuer.backing.recipient,
            .home = issuer.backing.home,
            .epoch = issuer.backing.epoch,
            .transaction = issuer.backing.transaction,
            .phase = issuer.backing.phase,
        };
        issuer.backing.controller = &issuer.registered;
        try issuer.backing.validate(home, direction);
        issuer.backing.controller = null;
        return issuer;
    }

    pub fn authorization(self: *@This()) *Authorization {
        self.backing.controller = &self.registered;
        return @ptrCast(&self.backing);
    }
} else struct {};
