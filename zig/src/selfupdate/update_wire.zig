const std = @import("std");
pub const max_frame_bytes: usize = 131072;
pub const max_queue_bytes: usize = 2 * (max_frame_bytes + 4);
pub const partial_frame_timeout_ns: u64 = 5_000_000_000;
pub const max_integer: u64 = 9007199254740991;
pub const Error = error{ InvalidFrame, InvalidValue, InvalidOperation, InvalidCorrelation, InvalidSequence, InvalidTransaction, InvalidDirection, InvalidState, OutstandingCommand, QueueFull, SequenceExhausted, Timeout, ClockRegression } || std.mem.Allocator.Error;
pub const U53 = u64;
pub const UInt0 = u64;
pub const U32 = u32;
pub const PID = u32;
pub const DecU64 = []const u8;
pub const OID = []const u8;
pub const UUID = []const u8;
pub const Version = []const u8;
pub const VersionRef = []const u8;
pub const Tx = []const u8;
pub const Role = enum { previous, coordinator, candidate };
pub const GatedRole = enum { previous, candidate };
pub const Handoff = enum { previous_to_coordinator, coordinator_to_candidate, candidate_to_coordinator, coordinator_to_previous };
pub const Outcome = enum { done, rolled_back };
pub const FsID = struct { device: DecU64, inode: DecU64 };
pub const Participant = struct { role: Role, generation: U53, pid: PID, uid: U32, auditToken: [8]U32, birthSeconds: DecU64, birthMicroseconds: UInt0 };
pub const Release = struct { ref: VersionRef, version: Version, commit: OID, directoryId: FsID };
pub const Pin = struct { id: []const u8, repo: []const u8, branch: []const u8, commitSha: []const u8, createdBy: []const u8, createdAt: u64, decidedBy: ?[]const u8, decidedAt: ?u64, flaggedPathsJson: []const u8 };
pub const Plan = struct { pin: Pin, previous: Release, candidate: Release, homeId: FsID, instanceId: []const u8, port: u16, snapshotDirectoryId: FsID, updateRequestsABI: u8 };
pub const GrantFacts = struct { handoff: Handoff, source: Participant, recipient: Participant, homeId: FsID };
pub const Empty = struct {};
pub const Hello = struct { backend: enum { zig }, version: []const u8, commit: ?[]const u8, controlProtocol: u8 };
pub const ActiveReady = struct { port: u16, instanceId: []const u8, version: []const u8, commit: ?[]const u8 };
pub const Capabilities = struct { embeddedSelfupdate: u8, updateRequestsABI: u8 };
pub const Prepare = struct { pin: Pin, candidateRef: []const u8 };
pub const Reserved = struct { result: enum { reserved }, transaction: []const u8, plan: Plan };
pub const Rejected = struct { result: enum { rejected }, reason: enum { busy, ineligible, resources, control_abi } };
pub const Prepared = union(enum) { reserved: Reserved, rejected: Rejected };
pub const Bind = struct { role: Role, plan: Plan };
pub const Swapping = struct { swappingAt: u64 };
pub const HandoffBody = struct { handoff: Handoff };
pub const OldReaped = struct { generation: u64, swappingAt: u64 };
pub const SnapshotReady = struct { snapshotId: FsID, schemaVersion: u64, updateRequestsABI: u8 };
pub const Launch = struct { role: GatedRole };
pub const Spawned = struct { child: Participant };
pub const StandbyReady = struct { instanceId: []const u8, version: []const u8, commit: []const u8, schemaVersion: u64, updateRequestsABI: u8 };
pub const StandbyFailed = struct { reason: enum { migration, control_abi, instance, home, resources } };
pub const Generation = struct { generation: u64 };
pub const Restored = struct { schemaVersion: u64, updateRequestsABI: u8 };
pub const ActiveConfirmed = struct { child: Participant, outcome: Outcome };
pub const OutcomeBody = struct { outcome: Outcome };
pub const Complete = struct { pin: Pin, swappingAt: u64, outcome: Outcome };
pub const Op = enum { HELLO, HELLO_ACK, ACTIVE_READY, ACTIVE_READY_ACK, UPDATE_CAPABILITIES, UPDATE_CAPABILITIES_ACK, PREPARE, PREPARED, BIND, BOUND, COORDINATOR_READY, COORDINATOR_READY_ACK, COMMIT, COMMIT_ACK, CANCEL, CANCEL_ACK, DISCARD, DISCARDED, QUIESCE, QUIESCED, LOCK_TRANSFER, PUBLISHED, LOCK_GRANTED, ADOPTED, LOCK_CONFIRMED, LOCK_CONFIRMED_ACK, DRAINED, DRAINED_ACK, OLD_REAPED, SNAPSHOT_READY, LAUNCH, SPAWNED, STANDBY_PREPARE, STANDBY_READY, STANDBY_FAILED, ABORT, CANDIDATE_REAPED, RESTORED, ACTIVATE, ACTIVATE_ACK, ACTIVE_CONFIRMED, ACTIVE_CONFIRMED_ACK, TERMINAL_PROPOSE, TERMINAL_ACCEPTED, COMPLETE, COMPLETE_ACK, CLEANED, CLEANED_ACK, RETIRED, RETIRED_ACK };
pub const Body = union(Op) {
    HELLO: Hello,
    HELLO_ACK: Empty,
    ACTIVE_READY: ActiveReady,
    ACTIVE_READY_ACK: Empty,
    UPDATE_CAPABILITIES: Capabilities,
    UPDATE_CAPABILITIES_ACK: Empty,
    PREPARE: Prepare,
    PREPARED: Prepared,
    BIND: Bind,
    BOUND: Empty,
    COORDINATOR_READY: Empty,
    COORDINATOR_READY_ACK: Empty,
    COMMIT: Swapping,
    COMMIT_ACK: Empty,
    CANCEL: Empty,
    CANCEL_ACK: Empty,
    DISCARD: Empty,
    DISCARDED: Empty,
    QUIESCE: Empty,
    QUIESCED: Empty,
    LOCK_TRANSFER: GrantFacts,
    PUBLISHED: HandoffBody,
    LOCK_GRANTED: GrantFacts,
    ADOPTED: HandoffBody,
    LOCK_CONFIRMED: HandoffBody,
    LOCK_CONFIRMED_ACK: Empty,
    DRAINED: HandoffBody,
    DRAINED_ACK: Empty,
    OLD_REAPED: OldReaped,
    SNAPSHOT_READY: SnapshotReady,
    LAUNCH: Launch,
    SPAWNED: Spawned,
    STANDBY_PREPARE: Swapping,
    STANDBY_READY: StandbyReady,
    STANDBY_FAILED: StandbyFailed,
    ABORT: Empty,
    CANDIDATE_REAPED: Generation,
    RESTORED: Restored,
    ACTIVATE: Empty,
    ACTIVATE_ACK: Empty,
    ACTIVE_CONFIRMED: ActiveConfirmed,
    ACTIVE_CONFIRMED_ACK: Empty,
    TERMINAL_PROPOSE: OutcomeBody,
    TERMINAL_ACCEPTED: Empty,
    COMPLETE: Complete,
    COMPLETE_ACK: Complete,
    CLEANED: Empty,
    CLEANED_ACK: Empty,
    RETIRED: Empty,
    RETIRED_ACK: Empty,
};
pub const Envelope = struct { v: u8 = 1, op: Op, epoch: []const u8, tx: []const u8, generation: u64, seq: u64, body: Body };
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    envelope: Envelope,
    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn decode(gpa: std.mem.Allocator, encoded: []const u8) Error!Parsed {
    if (encoded.len == 0 or encoded.len > max_frame_bytes or !std.unicode.utf8ValidateSlice(encoded) or std.mem.startsWith(u8, encoded, "\xef\xbb\xbf")) return error.InvalidFrame;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, allocator, encoded, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always, .parse_numbers = false }) catch |err| return jsonError(err);
    try keys(root, &.{ "v", "op", "epoch", "tx", "generation", "seq", "body" });
    const version = try uint(root.object.get("v").?, 1, 1);
    const operation = try typed(Op, allocator, root.object.get("op").?);
    const epoch = try text(root.object.get("epoch").?);
    try hex(epoch, 32, 32);
    const tx = try text(root.object.get("tx").?);
    if (tx.len != 0) try hex(tx, 32, 32);
    const generation = try uint(root.object.get("generation").?, 1, max_integer);
    const seq = try uint(root.object.get("seq").?, 1, max_integer);
    const body = root.object.get("body").?;
    const decoded: Body = switch (operation) {
        .HELLO => .{ .HELLO = try typed(Hello, allocator, body) },
        .HELLO_ACK => .{ .HELLO_ACK = try typed(Empty, allocator, body) },
        .ACTIVE_READY => .{ .ACTIVE_READY = try typed(ActiveReady, allocator, body) },
        .ACTIVE_READY_ACK => .{ .ACTIVE_READY_ACK = try typed(Empty, allocator, body) },
        .UPDATE_CAPABILITIES => .{ .UPDATE_CAPABILITIES = try typed(Capabilities, allocator, body) },
        .UPDATE_CAPABILITIES_ACK => .{ .UPDATE_CAPABILITIES_ACK = try typed(Empty, allocator, body) },
        .PREPARE => .{ .PREPARE = try typed(Prepare, allocator, body) },
        .PREPARED => .{ .PREPARED = try prepared(allocator, body) },
        .BIND => .{ .BIND = try typed(Bind, allocator, body) },
        .BOUND => .{ .BOUND = try typed(Empty, allocator, body) },
        .COORDINATOR_READY => .{ .COORDINATOR_READY = try typed(Empty, allocator, body) },
        .COORDINATOR_READY_ACK => .{ .COORDINATOR_READY_ACK = try typed(Empty, allocator, body) },
        .COMMIT => .{ .COMMIT = try typed(Swapping, allocator, body) },
        .COMMIT_ACK => .{ .COMMIT_ACK = try typed(Empty, allocator, body) },
        .CANCEL => .{ .CANCEL = try typed(Empty, allocator, body) },
        .CANCEL_ACK => .{ .CANCEL_ACK = try typed(Empty, allocator, body) },
        .DISCARD => .{ .DISCARD = try typed(Empty, allocator, body) },
        .DISCARDED => .{ .DISCARDED = try typed(Empty, allocator, body) },
        .QUIESCE => .{ .QUIESCE = try typed(Empty, allocator, body) },
        .QUIESCED => .{ .QUIESCED = try typed(Empty, allocator, body) },
        .LOCK_TRANSFER => .{ .LOCK_TRANSFER = try typed(GrantFacts, allocator, body) },
        .PUBLISHED => .{ .PUBLISHED = try typed(HandoffBody, allocator, body) },
        .LOCK_GRANTED => .{ .LOCK_GRANTED = try typed(GrantFacts, allocator, body) },
        .ADOPTED => .{ .ADOPTED = try typed(HandoffBody, allocator, body) },
        .LOCK_CONFIRMED => .{ .LOCK_CONFIRMED = try typed(HandoffBody, allocator, body) },
        .LOCK_CONFIRMED_ACK => .{ .LOCK_CONFIRMED_ACK = try typed(Empty, allocator, body) },
        .DRAINED => .{ .DRAINED = try typed(HandoffBody, allocator, body) },
        .DRAINED_ACK => .{ .DRAINED_ACK = try typed(Empty, allocator, body) },
        .OLD_REAPED => .{ .OLD_REAPED = try typed(OldReaped, allocator, body) },
        .SNAPSHOT_READY => .{ .SNAPSHOT_READY = try typed(SnapshotReady, allocator, body) },
        .LAUNCH => .{ .LAUNCH = try typed(Launch, allocator, body) },
        .SPAWNED => .{ .SPAWNED = try typed(Spawned, allocator, body) },
        .STANDBY_PREPARE => .{ .STANDBY_PREPARE = try typed(Swapping, allocator, body) },
        .STANDBY_READY => .{ .STANDBY_READY = try typed(StandbyReady, allocator, body) },
        .STANDBY_FAILED => .{ .STANDBY_FAILED = try typed(StandbyFailed, allocator, body) },
        .ABORT => .{ .ABORT = try typed(Empty, allocator, body) },
        .CANDIDATE_REAPED => .{ .CANDIDATE_REAPED = try typed(Generation, allocator, body) },
        .RESTORED => .{ .RESTORED = try typed(Restored, allocator, body) },
        .ACTIVATE => .{ .ACTIVATE = try typed(Empty, allocator, body) },
        .ACTIVATE_ACK => .{ .ACTIVATE_ACK = try typed(Empty, allocator, body) },
        .ACTIVE_CONFIRMED => .{ .ACTIVE_CONFIRMED = try typed(ActiveConfirmed, allocator, body) },
        .ACTIVE_CONFIRMED_ACK => .{ .ACTIVE_CONFIRMED_ACK = try typed(Empty, allocator, body) },
        .TERMINAL_PROPOSE => .{ .TERMINAL_PROPOSE = try typed(OutcomeBody, allocator, body) },
        .TERMINAL_ACCEPTED => .{ .TERMINAL_ACCEPTED = try typed(Empty, allocator, body) },
        .COMPLETE => .{ .COMPLETE = try typed(Complete, allocator, body) },
        .COMPLETE_ACK => .{ .COMPLETE_ACK = try typed(Complete, allocator, body) },
        .CLEANED => .{ .CLEANED = try typed(Empty, allocator, body) },
        .CLEANED_ACK => .{ .CLEANED_ACK = try typed(Empty, allocator, body) },
        .RETIRED => .{ .RETIRED = try typed(Empty, allocator, body) },
        .RETIRED_ACK => .{ .RETIRED_ACK = try typed(Empty, allocator, body) },
    };
    return .{ .arena = arena, .envelope = .{ .v = @intCast(version), .op = operation, .epoch = epoch, .tx = tx, .generation = generation, .seq = seq, .body = decoded } };
}

pub fn encode(gpa: std.mem.Allocator, envelope: Envelope) Error![]u8 {
    if (envelope.op != std.meta.activeTag(envelope.body)) return error.InvalidOperation;
    const encoded = switch (envelope.body) {
        inline else => |body| switch (@TypeOf(body)) {
            Prepared => switch (body) {
                inline else => |variant| try encodeBody(gpa, envelope, variant),
            },
            else => try encodeBody(gpa, envelope, body),
        },
    };
    errdefer gpa.free(encoded);
    var checked = try decode(gpa, encoded);
    checked.deinit();
    return encoded;
}

fn encodeBody(gpa: std.mem.Allocator, envelope: Envelope, body: anytype) Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, .{ .v = envelope.v, .op = @tagName(envelope.op), .epoch = envelope.epoch, .tx = envelope.tx, .generation = envelope.generation, .seq = envelope.seq, .body = body }, .{}) catch |err| return jsonError(err);
}

fn jsonError(err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
}
fn keys(value: std.json.Value, expected: []const []const u8) Error!void {
    if (value != .object or value.object.count() != expected.len) return error.InvalidValue;
    for (expected) |name| if (!value.object.contains(name)) return error.InvalidValue;
}
fn text(value: std.json.Value) Error![]const u8 {
    if (value != .string or std.mem.indexOfScalar(u8, value.string, 0) != null or !std.unicode.utf8ValidateSlice(value.string)) return error.InvalidValue;
    return value.string;
}
fn decimal(bytes: []const u8, maximum: u64) Error!u64 {
    if (bytes.len == 0 or (bytes.len > 1 and bytes[0] == '0')) return error.InvalidValue;
    for (bytes) |byte| if (byte < '0' or byte > '9') return error.InvalidValue;
    const number = std.fmt.parseInt(u64, bytes, 10) catch return error.InvalidValue;
    if (number > maximum) return error.InvalidValue;
    return number;
}
fn uint(value: std.json.Value, minimum: u64, maximum: u64) Error!u64 {
    if (value != .number_string) return error.InvalidValue;
    const number = try decimal(value.number_string, maximum);
    if (number < minimum) return error.InvalidValue;
    return number;
}
fn hex(bytes: []const u8, first: usize, second: usize) Error!void {
    if (bytes.len != first and bytes.len != second) return error.InvalidValue;
    for (bytes) |byte| if (!(byte >= '0' and byte <= '9') and !(byte >= 'a' and byte <= 'f')) return error.InvalidValue;
}
fn limited(bytes: []const u8, minimum: usize, maximum: usize) Error!void {
    if (bytes.len < minimum or bytes.len > maximum) return error.InvalidValue;
}
fn field(comptime name: []const u8, value: std.json.Value) Error!void {
    if (value == .null) return;
    if (value == .number_string) {
        if (comptime std.mem.eql(u8, name, "generation") or std.mem.eql(u8, name, "swappingAt")) {
            _ = try uint(value, 1, max_integer);
        }
        if (comptime std.mem.eql(u8, name, "pid")) {
            _ = try uint(value, 2, 2147483647);
        }
        if (comptime std.mem.eql(u8, name, "birthMicroseconds")) {
            _ = try uint(value, 0, 999999);
        }
        if (comptime std.mem.eql(u8, name, "port")) {
            _ = try uint(value, 1, 65535);
        }
        if (comptime std.mem.eql(u8, name, "updateRequestsABI") or std.mem.eql(u8, name, "embeddedSelfupdate") or std.mem.eql(u8, name, "controlProtocol")) {
            _ = try uint(value, 1, 1);
        }
    }
    if (value != .string) return;
    const bytes = try text(value);
    if (comptime std.mem.eql(u8, name, "device") or std.mem.eql(u8, name, "inode") or std.mem.eql(u8, name, "birthSeconds")) {
        _ = try decimal(bytes, std.math.maxInt(u64));
    }
    if (comptime std.mem.eql(u8, name, "commit") or std.mem.eql(u8, name, "commitSha")) try hex(bytes, 40, 64);
    if (comptime std.mem.eql(u8, name, "transaction")) try hex(bytes, 32, 32);
    if (comptime std.mem.eql(u8, name, "version")) {
        const count = std.unicode.utf8CountCodepoints(bytes) catch return error.InvalidValue;
        if (count == 0 or count > 128) return error.InvalidValue;
    }
    if (comptime std.mem.eql(u8, name, "id") or std.mem.eql(u8, name, "createdBy") or std.mem.eql(u8, name, "decidedBy")) try limited(bytes, 1, 128);
    if (comptime std.mem.eql(u8, name, "repo")) try limited(bytes, 1, 4096);
    if (comptime std.mem.eql(u8, name, "branch")) try limited(bytes, 1, 1024);
    if (comptime std.mem.eql(u8, name, "ref") or std.mem.eql(u8, name, "candidateRef")) {
        try limited(bytes, 1, 128);
        if (!std.ascii.isAlphanumeric(bytes[0]) or std.mem.eql(u8, bytes, "current")) return error.InvalidValue;
        for (bytes) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') return error.InvalidValue;
    }
    if (comptime std.mem.eql(u8, name, "instanceId")) {
        if (bytes.len != 36) return error.InvalidValue;
        for (bytes, 0..) |byte, index| {
            if (index == 8 or index == 13 or index == 18 or index == 23) {
                if (byte != '-') return error.InvalidValue;
            } else if (!(byte >= '0' and byte <= '9') and !(byte >= 'a' and byte <= 'f')) return error.InvalidValue;
        }
    }
}
fn typed(comptime T: type, allocator: std.mem.Allocator, value: std.json.Value) Error!T {
    try validate(T, allocator, value);
    return std.json.parseFromValueLeaky(T, allocator, value, .{}) catch |err| return jsonError(err);
}
fn validate(comptime T: type, allocator: std.mem.Allocator, value: std.json.Value) Error!void {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (value != .object or value.object.count() != info.field_names.len) return error.InvalidValue;
            inline for (info.field_names, info.field_types) |member_name, member_type| {
                const child = value.object.get(member_name) orelse return error.InvalidValue;
                try validate(member_type, allocator, child);
                try field(member_name, child);
            }
            if (T == GrantFacts) {
                const handoff = try typed(Handoff, allocator, value.object.get("handoff").?);
                const source = try typed(Role, allocator, value.object.get("source").?.object.get("role").?);
                const recipient = try typed(Role, allocator, value.object.get("recipient").?.object.get("role").?);
                const expected: [2]Role = switch (handoff) {
                    .previous_to_coordinator => .{ .previous, .coordinator },
                    .coordinator_to_candidate => .{ .coordinator, .candidate },
                    .candidate_to_coordinator => .{ .candidate, .coordinator },
                    .coordinator_to_previous => .{ .coordinator, .previous },
                };
                if (source != expected[0] or recipient != expected[1]) return error.InvalidValue;
            }
            if (T == Pin) {
                if ((value.object.get("decidedBy").? == .null) != (value.object.get("decidedAt").? == .null)) return error.InvalidValue;
                const flagged = try text(value.object.get("flaggedPathsJson").?);
                try limited(flagged, 0, 32768);
                const paths = std.json.parseFromSliceLeaky(std.json.Value, allocator, flagged, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always, .parse_numbers = false }) catch |err| return jsonError(err);
                if (paths != .array or paths.array.items.len > 256) return error.InvalidValue;
                for (paths.array.items) |path| try limited(try text(path), 0, 4096);
            }
        },
        .optional => |info| if (value != .null) {
            try validate(info.child, allocator, value);
        },
        .int => |info| {
            _ = try uint(value, 0, if (info.bits >= 53) max_integer else std.math.maxInt(T));
        },
        .pointer => |info| {
            if (info.size != .slice or info.child != u8) @compileError("unsupported wire pointer");
            _ = try text(value);
        },
        .array => |info| {
            if (value != .array or value.array.items.len != info.len) return error.InvalidValue;
            for (value.array.items) |child| try validate(info.child, allocator, child);
        },
        .@"enum" => {
            const name = try text(value);
            _ = std.meta.stringToEnum(T, name) orelse return error.InvalidValue;
        },
        else => @compileError("unsupported wire type"),
    }
}
fn prepared(allocator: std.mem.Allocator, value: std.json.Value) Error!Prepared {
    if (value != .object) return error.InvalidValue;
    const variant = try text(value.object.get("result") orelse return error.InvalidValue);
    if (std.mem.eql(u8, variant, "reserved")) return .{ .reserved = try typed(Reserved, allocator, value) };
    if (std.mem.eql(u8, variant, "rejected")) return .{ .rejected = try typed(Rejected, allocator, value) };
    return error.InvalidValue;
}

pub fn validatePin(gpa: std.mem.Allocator, pin: Pin) Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const encoded = try std.json.Stringify.valueAlloc(allocator, pin, .{});
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, encoded, .{
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_always,
        .parse_numbers = false,
    }) catch |err| return jsonError(err);
    try validate(Pin, allocator, value);
}

pub const FrameQueue = struct {
    bytes: std.ArrayList(u8) = .empty,
    failed: bool = false,
    last_timestamp_ns: ?u64 = null,
    partial_started_at_ns: ?u64 = null,
    partial_frame_start: ?u64 = null,
    stream_offset: u64 = 0,

    pub fn deinit(self: *FrameQueue, gpa: std.mem.Allocator) void {
        self.bytes.deinit(gpa);
        self.* = .{};
    }

    pub fn checkDeadline(self: *FrameQueue, now_ns: u64) Error!void {
        if (self.failed) return error.InvalidFrame;
        errdefer self.failed = true;
        if (self.last_timestamp_ns) |last| if (now_ns < last) return error.ClockRegression;
        self.last_timestamp_ns = now_ns;
        if (self.partial_started_at_ns) |started| {
            if (now_ns - started >= partial_frame_timeout_ns) return error.Timeout;
        }
    }

    pub fn feed(self: *FrameQueue, gpa: std.mem.Allocator, incoming: []const u8, now_ns: u64) Error!void {
        try self.checkDeadline(now_ns);
        errdefer self.failed = true;
        if (incoming.len > max_queue_bytes - self.bytes.items.len) return error.QueueFull;
        try self.bytes.appendSlice(gpa, incoming);
        var offset: usize = 0;
        while (self.bytes.items.len - offset >= 4) {
            const length = std.mem.readInt(u32, self.bytes.items[offset..][0..4], .big);
            if (length == 0 or length > max_frame_bytes) return error.InvalidFrame;
            if (self.bytes.items.len - offset - 4 < length) break;
            offset += 4 + length;
        }
        if (offset == self.bytes.items.len) {
            self.partial_started_at_ns = null;
            self.partial_frame_start = null;
        } else {
            const frame_start = std.math.add(u64, self.stream_offset, @intCast(offset)) catch return error.InvalidFrame;
            if (self.partial_frame_start == null or self.partial_frame_start.? != frame_start) {
                self.partial_started_at_ns = now_ns;
                self.partial_frame_start = frame_start;
            }
        }
    }

    pub fn next(self: *FrameQueue, gpa: std.mem.Allocator, now_ns: u64) Error!?Parsed {
        try self.checkDeadline(now_ns);
        errdefer self.failed = true;
        if (self.bytes.items.len < 4) return null;
        const length = std.mem.readInt(u32, self.bytes.items[0..4], .big);
        if (length == 0 or length > max_frame_bytes) return error.InvalidFrame;
        if (self.bytes.items.len - 4 < length) return null;
        const next_offset = std.math.add(u64, self.stream_offset, @as(u64, length) + 4) catch return error.InvalidFrame;
        const parsed = try decode(gpa, self.bytes.items[4..][0..length]);
        const remaining = self.bytes.items.len - 4 - length;
        std.mem.copyForwards(u8, self.bytes.items[0..remaining], self.bytes.items[4 + length ..]);
        self.bytes.shrinkRetainingCapacity(remaining);
        self.stream_offset = next_offset;
        return parsed;
    }

    pub fn finish(self: *const FrameQueue) Error!void {
        if (self.failed or self.bytes.items.len != 0) return error.InvalidFrame;
    }
};

pub fn frame(gpa: std.mem.Allocator, envelope: Envelope) Error![]u8 {
    const encoded = try encode(gpa, envelope);
    defer gpa.free(encoded);
    const framed = try gpa.alloc(u8, encoded.len + 4);
    std.mem.writeInt(u32, framed[0..4], @intCast(encoded.len), .big);
    @memcpy(framed[4..], encoded);
    return framed;
}

pub const Outbox = struct {
    active: ?[]u8 = null,
    acknowledgement: ?[]u8 = null,
    command: ?[]u8 = null,
    offset: usize = 0,
    queued_bytes: usize = 0,
    active_is_ack: bool = false,

    pub fn deinit(self: *Outbox, gpa: std.mem.Allocator) void {
        if (self.active) |bytes| gpa.free(bytes);
        if (self.acknowledgement) |bytes| gpa.free(bytes);
        if (self.command) |bytes| gpa.free(bytes);
        self.* = .{};
    }

    pub fn enqueue(self: *Outbox, gpa: std.mem.Allocator, envelope: Envelope) Error!void {
        const is_ack = isResponse(envelope.op);
        if ((is_ack and self.acknowledgement != null) or (!is_ack and self.command != null)) return error.QueueFull;
        const bytes = try frame(gpa, envelope);
        errdefer gpa.free(bytes);
        if (bytes.len > max_queue_bytes - self.queued_bytes) return error.QueueFull;
        self.queued_bytes += bytes.len;
        if (is_ack and self.active != null and !self.active_is_ack and self.offset == 0) {
            if (self.command != null) {
                self.queued_bytes -= bytes.len;
                return error.QueueFull;
            }
            self.command = self.active;
            self.active = null;
        }
        if (is_ack) self.acknowledgement = bytes else self.command = bytes;
    }

    pub fn next(self: *Outbox) ?[]const u8 {
        if (self.active == null) {
            if (self.acknowledgement) |bytes| {
                self.active = bytes;
                self.acknowledgement = null;
                self.active_is_ack = true;
            } else if (self.command) |bytes| {
                self.active = bytes;
                self.command = null;
                self.active_is_ack = false;
            }
        }
        const active = self.active orelse return null;
        return active[self.offset..];
    }

    pub fn consume(self: *Outbox, gpa: std.mem.Allocator, count: usize) Error!bool {
        const active = self.active orelse return error.InvalidState;
        if (count > active.len - self.offset) return error.InvalidFrame;
        self.offset += count;
        if (self.offset != active.len) return false;
        self.queued_bytes -= active.len;
        gpa.free(active);
        self.active = null;
        self.offset = 0;
        return true;
    }
};

pub const Direction = enum { host, child };
const Pending = struct {
    op: Op,
    tx: [32]u8 = @splat(0),
    tx_len: usize,
    seq: u64,
    handoff: ?Handoff = null,
    complete_hash: ?[32]u8 = null,
};
const Counter = struct { next: u64 = 1, pending: ?Pending = null };
pub const Session = struct {
    epoch: [32]u8,
    generation: u64,
    role: Role,
    tx: [32]u8 = @splat(0),
    tx_len: usize = 0,
    staged_tx: ?[32]u8 = null,
    host: Counter = .{},
    child: Counter = .{},

    pub fn init(epoch: []const u8, generation: u64, role: Role) Error!Session {
        try hex(epoch, 32, 32);
        if (generation == 0 or generation > max_integer) return error.InvalidValue;
        return .{ .epoch = epoch[0..32].*, .generation = generation, .role = role };
    }

    pub fn transaction(self: *const Session) []const u8 {
        return self.tx[0..self.tx_len];
    }

    pub fn stageBinding(self: *Session, tx: []const u8) Error!void {
        try hex(tx, 32, 32);
        if (self.tx_len != 0 or self.staged_tx != null or self.host.pending != null or self.child.pending != null) return error.InvalidTransaction;
        self.staged_tx = tx[0..32].*;
    }

    pub fn observe(self: *Session, direction: Direction, envelope: Envelope) Error!void {
        if (envelope.v != 1 or envelope.op != std.meta.activeTag(envelope.body) or envelope.generation != self.generation or !std.mem.eql(u8, envelope.epoch, &self.epoch)) return error.InvalidCorrelation;
        if (isResponse(envelope.op)) return self.response(direction, envelope);
        if (commandDirection(envelope.op) != direction or !allowedRole(envelope.op, self.role)) return error.InvalidDirection;
        const counter = if (direction == .host) &self.host else &self.child;
        if (counter.pending != null) return error.OutstandingCommand;
        if (counter.next > max_integer) return error.SequenceExhausted;
        if (envelope.seq != counter.next) return error.InvalidSequence;
        if (envelope.op == .HELLO and envelope.seq != 1) return error.InvalidSequence;
        if (envelope.op == .ACTIVE_READY and self.tx_len == 0 and envelope.seq != 2) return error.InvalidSequence;
        if (envelope.op == .BIND) {
            const staged = self.staged_tx orelse return error.InvalidTransaction;
            if (self.tx_len != 0 or !std.mem.eql(u8, envelope.tx, &staged) or envelope.body.BIND.role != self.role) return error.InvalidTransaction;
        } else if (!std.mem.eql(u8, envelope.tx, self.transaction())) return error.InvalidTransaction;
        if (self.tx_len == 0 and envelope.op != .BIND and envelope.op != .PREPARE and envelope.op != .HELLO and envelope.op != .ACTIVE_READY and envelope.op != .UPDATE_CAPABILITIES) return error.InvalidTransaction;
        if ((envelope.op == .PREPARE or envelope.op == .HELLO) and self.tx_len != 0) return error.InvalidTransaction;
        if (envelope.tx.len != 0 and envelope.tx.len != 32) return error.InvalidTransaction;
        if (envelope.op == .LOCK_TRANSFER) {
            const source = envelope.body.LOCK_TRANSFER.source;
            if (source.generation != self.generation or source.role != self.role) return error.InvalidCorrelation;
        }
        if (envelope.op == .LOCK_GRANTED) {
            const recipient = envelope.body.LOCK_GRANTED.recipient;
            if (recipient.generation != self.generation or recipient.role != self.role) return error.InvalidCorrelation;
        }
        var pending = Pending{ .op = envelope.op, .tx_len = envelope.tx.len, .seq = envelope.seq };
        @memcpy(pending.tx[0..pending.tx_len], envelope.tx);
        if (envelope.op == .LOCK_TRANSFER) pending.handoff = envelope.body.LOCK_TRANSFER.handoff;
        if (envelope.op == .LOCK_GRANTED) pending.handoff = envelope.body.LOCK_GRANTED.handoff;
        if (envelope.op == .COMPLETE) pending.complete_hash = try completeHash(envelope.body.COMPLETE);
        counter.pending = pending;
        counter.next += 1;
    }

    fn response(self: *Session, direction: Direction, envelope: Envelope) Error!void {
        const counter = if (direction == .host) &self.child else &self.host;
        const pending = counter.pending orelse return error.InvalidCorrelation;
        if (!respondsTo(pending.op, envelope.op) or pending.seq != envelope.seq or !std.mem.eql(u8, pending.tx[0..pending.tx_len], envelope.tx)) return error.InvalidCorrelation;
        if (pending.op == .LOCK_TRANSFER and envelope.body.PUBLISHED.handoff != pending.handoff.?) return error.InvalidCorrelation;
        if (pending.op == .LOCK_GRANTED and envelope.body.ADOPTED.handoff != pending.handoff.?) return error.InvalidCorrelation;
        if (pending.op == .COMPLETE and !std.mem.eql(u8, &pending.complete_hash.?, &try completeHash(envelope.body.COMPLETE_ACK))) return error.InvalidCorrelation;
        const other = if (direction == .host) &self.host else &self.child;
        if (pending.op == .RETIRED or pending.op == .CANCEL) {
            if (other.pending != null or self.tx_len == 0) return error.OutstandingCommand;
            self.tx_len = 0;
            self.staged_tx = null;
            self.role = .previous;
        } else if (pending.op == .PREPARE) {
            switch (envelope.body.PREPARED) {
                .reserved => |reserved| {
                    if (self.tx_len != 0) return error.InvalidTransaction;
                    try hex(reserved.transaction, 32, 32);
                    self.tx = reserved.transaction[0..32].*;
                    self.tx_len = 32;
                },
                .rejected => {},
            }
        } else if (pending.op == .BIND) {
            self.tx = self.staged_tx orelse return error.InvalidTransaction;
            self.tx_len = 32;
            self.staged_tx = null;
        }
        counter.pending = null;
    }
};

pub fn isResponse(operation: Op) bool {
    return switch (operation) {
        .HELLO_ACK, .ACTIVE_READY_ACK, .UPDATE_CAPABILITIES_ACK, .PREPARED, .BOUND, .COORDINATOR_READY_ACK, .COMMIT_ACK, .CANCEL_ACK, .DISCARDED, .QUIESCED, .PUBLISHED, .ADOPTED, .LOCK_CONFIRMED_ACK, .DRAINED_ACK, .SNAPSHOT_READY, .SPAWNED, .STANDBY_READY, .STANDBY_FAILED, .RESTORED, .ACTIVATE_ACK, .ACTIVE_CONFIRMED_ACK, .TERMINAL_ACCEPTED, .COMPLETE_ACK, .CLEANED_ACK, .RETIRED_ACK => true,
        else => false,
    };
}

pub fn respondsTo(command: Op, response_op: Op) bool {
    return switch (command) {
        .HELLO => response_op == .HELLO_ACK,
        .ACTIVE_READY => response_op == .ACTIVE_READY_ACK,
        .UPDATE_CAPABILITIES => response_op == .UPDATE_CAPABILITIES_ACK,
        .PREPARE => response_op == .PREPARED,
        .BIND => response_op == .BOUND,
        .COORDINATOR_READY => response_op == .COORDINATOR_READY_ACK,
        .COMMIT => response_op == .COMMIT_ACK,
        .CANCEL => response_op == .CANCEL_ACK,
        .DISCARD => response_op == .DISCARDED,
        .QUIESCE, .ABORT => response_op == .QUIESCED,
        .LOCK_TRANSFER => response_op == .PUBLISHED,
        .LOCK_GRANTED => response_op == .ADOPTED,
        .LOCK_CONFIRMED => response_op == .LOCK_CONFIRMED_ACK,
        .DRAINED => response_op == .DRAINED_ACK,
        .OLD_REAPED => response_op == .SNAPSHOT_READY,
        .LAUNCH => response_op == .SPAWNED,
        .STANDBY_PREPARE => response_op == .STANDBY_READY or response_op == .STANDBY_FAILED,
        .CANDIDATE_REAPED => response_op == .RESTORED,
        .ACTIVATE => response_op == .ACTIVATE_ACK,
        .ACTIVE_CONFIRMED => response_op == .ACTIVE_CONFIRMED_ACK,
        .TERMINAL_PROPOSE => response_op == .TERMINAL_ACCEPTED,
        .COMPLETE => response_op == .COMPLETE_ACK,
        .CLEANED => response_op == .CLEANED_ACK,
        .RETIRED => response_op == .RETIRED_ACK,
        else => false,
    };
}

pub fn commandDirection(operation: Op) Direction {
    return switch (operation) {
        .HELLO, .ACTIVE_READY, .UPDATE_CAPABILITIES, .PREPARE, .COORDINATOR_READY, .COMMIT, .CANCEL, .DRAINED, .LAUNCH, .TERMINAL_PROPOSE, .CLEANED => .child,
        else => .host,
    };
}

fn allowedRole(operation: Op, role: Role) bool {
    return switch (operation) {
        .PREPARE, .COMMIT, .CANCEL, .QUIESCE => role == .previous,
        .COORDINATOR_READY, .LAUNCH, .TERMINAL_PROPOSE, .CLEANED, .DISCARD, .OLD_REAPED, .CANDIDATE_REAPED, .ACTIVE_CONFIRMED => role == .coordinator,
        .STANDBY_PREPARE, .ACTIVATE, .ACTIVE_READY, .COMPLETE, .RETIRED => role != .coordinator,
        .ABORT => role == .candidate,
        else => true,
    };
}

fn completeHash(complete: Complete) Error![32]u8 {
    var buffer: [256]u8 = undefined;
    var hashing = std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256).init(&buffer);
    std.json.Stringify.value(complete, .{}, &hashing.writer) catch return error.InvalidValue;
    hashing.writer.flush() catch return error.InvalidValue;
    var digest: [32]u8 = undefined;
    hashing.hasher.final(&digest);
    return digest;
}
