const std = @import("std");
const builtin = @import("builtin");

pub const max_frame_bytes = 131072;
pub const max_integer = 9007199254740991;
const Token = [8]u32;
const Address = extern struct { len: u8, family: u8 = 1, path: [104]u8 = @splat(0) };
const PollFd = extern struct { fd: c_int, events: i16, revents: i16 = 0 };
extern "c" fn socket(c_int, c_int, c_int) c_int;
const darwin = struct {
    extern "c" fn connect(c_int, *const Address, u32) c_int;
    extern "c" fn close(c_int) c_int;
};
extern "c" fn getsockopt(c_int, c_int, c_int, *anyopaque, *u32) c_int;
extern "c" fn setsockopt(c_int, c_int, c_int, *const anyopaque, u32) c_int;
extern "c" fn fcntl(c_int, c_int, ...) c_int;
extern "c" fn getppid() i32;
extern "c" fn geteuid() u32;
extern "c" fn kill(i32, c_int) c_int;
extern "c" fn poll([*]PollFd, u32, c_int) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn recv(c_int, [*]u8, usize, c_int) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn __error() *c_int;
extern "c" var mach_task_self_: u32;
extern "c" fn task_name_for_pid(u32, i32, *u32) c_int;
extern "c" fn task_info(u32, u32, *Token, *u32) c_int;
extern "c" fn mach_port_deallocate(u32, u32) c_int;

pub const Error = error{
    UnsupportedPlatform,
    InvalidPath,
    InvalidEpoch,
    InvalidGeneration,
    SocketFailed,
    DescriptorConfigurationFailed,
    ConnectFailed,
    Timeout,
    Closed,
    PeerQueryFailed,
    PeerIdentityMismatch,
    ParentChanged,
    ParentUnavailable,
    TaskNameQueryFailed,
    TaskAuditQueryFailed,
    InvalidState,
    InvalidVersion,
    InvalidCommit,
    InvalidPort,
    InvalidInstanceId,
    InvalidFrame,
    InvalidReply,
    TransportFailed,
} || std.mem.Allocator.Error;

pub const Connection = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    fd: c_int,
    parent: i32,
    identity: Token,
    epoch: [32]u8,
    generation: u64,
    state: enum { connected, hello, ready, closed } = .connected,
    version: ?[]u8 = null,
    commit: ?[]u8 = null,

    pub fn close(self: *Connection) void {
        if (builtin.os.tag != .windows and builtin.os.tag != .wasi and self.fd >= 0) _ = closeFd(self.fd);
        self.fd = -1;
        self.state = .closed;
        if (self.version) |version| self.gpa.free(version);
        if (self.commit) |commit| self.gpa.free(commit);
        self.version = null;
        self.commit = null;
    }

    pub fn hello(self: *Connection, version: []const u8, commit: ?[]const u8) Error!void {
        if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
        errdefer self.close();
        if (self.state != .connected) return error.InvalidState;
        try validateVersion(version);
        try validateCommit(commit);
        self.version = try self.gpa.dupe(u8, version);
        if (commit) |oid| self.commit = try self.gpa.dupe(u8, oid);
        try self.exchange("HELLO", "HELLO_ACK", 1, .{ .backend = "zig", .version = version, .commit = commit, .controlProtocol = @as(u8, 1) });
        self.state = .hello;
    }

    pub fn activeReady(self: *Connection, port: u16, instance_id: []const u8) Error!void {
        if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
        errdefer self.close();
        if (self.state != .hello) return error.InvalidState;
        if (port == 0) return error.InvalidPort;
        try validateInstanceId(instance_id);
        try self.exchange("ACTIVE_READY", "ACTIVE_READY_ACK", 2, .{ .port = port, .instanceId = instance_id, .version = self.version.?, .commit = self.commit });
        self.state = .ready;
    }

    pub fn authenticatePeerForDrain(self: *Connection) Error!void {
        if (self.state == .closed or self.fd < 0) return error.Closed;
        if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
        try self.authenticate();
    }

    pub fn authenticateLive(self: *Connection) Error!void {
        if (self.state == .closed or self.fd < 0) return error.Closed;
        if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
        try self.authenticateOpen();
        var descriptor = PollFd{ .fd = self.fd, .events = 1 };
        const status = poll(@ptrCast(&descriptor), 1, 0);
        if (status < 0) return error.TransportFailed;
        if (descriptor.revents & (8 | 16 | 32) != 0) return error.Closed;
        var byte: [1]u8 = undefined;
        const count = recv(self.fd, &byte, byte.len, 2 | 0x80);
        if (count == 0) return error.Closed;
        if (count < 0 and __error().* != 35) return error.TransportFailed;
        try self.authenticateOpen();
    }

    fn authenticateOpen(self: *Connection) Error!void {
        self.authenticate() catch |err| {
            if (err == error.PeerQueryFailed) {
                var byte: [1]u8 = undefined;
                if (recv(self.fd, &byte, byte.len, 2 | 0x80) == 0) return error.Closed;
            }
            return err;
        };
    }

    fn authenticate(self: *Connection) Error!void {
        if (self.fd < 0) return error.Closed;
        if (getppid() != self.parent) return error.ParentChanged;
        if (kill(self.parent, 0) != 0) return error.ParentUnavailable;
        const identity = try peerIdentity(self.fd, self.parent);
        if (!std.mem.eql(u32, &identity, &self.identity)) return error.PeerIdentityMismatch;
        if (getppid() != self.parent) return error.ParentChanged;
    }

    fn exchange(self: *Connection, operation: []const u8, ack: []const u8, seq: u64, body: anytype) Error!void {
        try self.authenticate();
        const deadline = std.Io.Clock.Timestamp.now(self.io, .awake).addDuration(.{ .raw = .fromMilliseconds(5000), .clock = .awake });
        const encoded = try std.json.Stringify.valueAlloc(self.gpa, .{ .v = @as(u8, 1), .op = operation, .epoch = self.epoch[0..], .tx = "", .generation = self.generation, .seq = seq, .body = body }, .{});
        defer self.gpa.free(encoded);
        if (encoded.len == 0 or encoded.len > max_frame_bytes) return error.InvalidFrame;
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(encoded.len), .big);
        try self.writeAll(&header, deadline);
        try self.writeAll(encoded, deadline);
        try self.readAll(&header, deadline);
        const length = std.mem.readInt(u32, &header, .big);
        if (length == 0 or length > max_frame_bytes) return error.InvalidFrame;
        const reply = try self.gpa.alloc(u8, length);
        defer self.gpa.free(reply);
        try self.readAll(reply, deadline);
        try self.authenticate();
        try validateReply(self.gpa, reply, ack, &self.epoch, self.generation, seq);
    }

    fn wait(self: *Connection, events: i16, deadline: std.Io.Clock.Timestamp) Error!void {
        while (true) {
            const now = std.Io.Clock.Timestamp.now(self.io, .awake);
            if (now.compare(.gte, deadline)) return error.Timeout;
            const remaining = now.durationTo(deadline).raw.toMilliseconds();
            var descriptor = PollFd{ .fd = self.fd, .events = events };
            const status = poll(@ptrCast(&descriptor), 1, @intCast(@min(remaining + 1, 5000)));
            if (status == 0) return error.Timeout;
            if (status < 0) {
                if (__error().* == 4) continue;
                return error.TransportFailed;
            }
            if (descriptor.revents & events != 0) return;
            return error.Closed;
        }
    }

    fn readAll(self: *Connection, destination: []u8, deadline: std.Io.Clock.Timestamp) Error!void {
        var offset: usize = 0;
        while (offset < destination.len) {
            try self.wait(1, deadline);
            const count = read(self.fd, destination[offset..].ptr, destination.len - offset);
            if (count == 0) return error.Closed;
            if (count < 0) {
                if (__error().* == 4 or __error().* == 35) continue;
                return error.TransportFailed;
            }
            offset += @intCast(count);
        }
    }

    fn writeAll(self: *Connection, source: []const u8, deadline: std.Io.Clock.Timestamp) Error!void {
        var offset: usize = 0;
        while (offset < source.len) {
            try self.wait(4, deadline);
            const count = write(self.fd, source[offset..].ptr, source.len - offset);
            if (count <= 0) {
                if (count < 0 and (__error().* == 4 or __error().* == 35)) continue;
                return error.TransportFailed;
            }
            offset += @intCast(count);
        }
    }
};

const closeFd = darwin.close;
const connectFd = darwin.connect;

pub fn connect(io: std.Io, gpa: std.mem.Allocator, socket_path: []const u8, epoch: []const u8, generation: u64) Error!Connection {
    if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
    if (socket_path.len == 0 or socket_path.len >= 104 or socket_path[0] != '/' or std.mem.indexOfScalar(u8, socket_path, 0) != null or !std.unicode.utf8ValidateSlice(socket_path)) return error.InvalidPath;
    try validateEpoch(epoch);
    if (generation == 0 or generation > max_integer) return error.InvalidGeneration;
    const parent = getppid();
    if (parent <= 1) return error.ParentUnavailable;
    const fd = socket(1, 1, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = closeFd(fd);
    if (fcntl(fd, 2, @as(c_int, 1)) < 0 or fcntl(fd, 4, @as(c_int, 4)) < 0) return error.DescriptorConfigurationFailed;
    const enabled: c_int = 1;
    if (setsockopt(fd, 0xffff, 0x1022, &enabled, @sizeOf(c_int)) != 0) return error.DescriptorConfigurationFailed;
    var address = Address{ .len = @intCast(socket_path.len + 3) };
    @memcpy(address.path[0..socket_path.len], socket_path);
    var connection = Connection{ .io = io, .gpa = gpa, .fd = fd, .parent = parent, .identity = undefined, .epoch = epoch[0..32].*, .generation = generation };
    if (connectFd(fd, &address, address.len) != 0) {
        if (__error().* != 36) return error.ConnectFailed;
        const deadline = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(5000), .clock = .awake });
        try connection.wait(4, deadline);
        var socket_error: c_int = -1;
        var size: u32 = @sizeOf(c_int);
        if (getsockopt(fd, 0xffff, 0x1007, &socket_error, &size) != 0 or size != @sizeOf(c_int) or socket_error != 0) return error.ConnectFailed;
    }
    connection.identity = try peerIdentity(fd, parent);
    try connection.authenticate();
    return connection;
}

fn peerIdentity(fd: c_int, parent: i32) Error!Token {
    var peer_pid: i32 = -1;
    var size: u32 = @sizeOf(i32);
    if (getsockopt(fd, 0, 2, &peer_pid, &size) != 0 or size != @sizeOf(i32)) return error.PeerQueryFailed;
    var token: Token = undefined;
    size = @sizeOf(Token);
    if (getsockopt(fd, 0, 6, &token, &size) != 0 or size != @sizeOf(Token)) return error.PeerQueryFailed;
    if (peer_pid != parent or token[5] != @as(u32, @intCast(parent)) or token[1] != geteuid()) return error.PeerIdentityMismatch;
    var task: u32 = 0;
    if (task_name_for_pid(mach_task_self_, parent, &task) != 0 or task == 0) return error.TaskNameQueryFailed;
    defer _ = mach_port_deallocate(mach_task_self_, task);
    var fresh: Token = undefined;
    var count: u32 = 8;
    if (task_info(task, 15, &fresh, &count) != 0 or count != 8) return error.TaskAuditQueryFailed;
    if (!std.mem.eql(u32, &token, &fresh)) return error.PeerIdentityMismatch;
    return token;
}

pub fn validateEpoch(epoch: []const u8) Error!void {
    if (epoch.len != 32 or !lowerHex(epoch)) return error.InvalidEpoch;
}

pub fn validateVersion(version: []const u8) Error!void {
    if (version.len == 0 or !std.unicode.utf8ValidateSlice(version)) return error.InvalidVersion;
    const count = std.unicode.utf8CountCodepoints(version) catch return error.InvalidVersion;
    if (count > 128) return error.InvalidVersion;
}

pub fn validateCommit(commit: ?[]const u8) Error!void {
    if (commit) |oid| {
        if ((oid.len != 40 and oid.len != 64) or !lowerHex(oid)) return error.InvalidCommit;
    }
}

pub fn validateInstanceId(instance_id: []const u8) Error!void {
    if (instance_id.len != 36) return error.InvalidInstanceId;
    for (instance_id, 0..) |byte, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) {
            if (byte != '-') return error.InvalidInstanceId;
        } else if (!lowerHex(&.{byte})) return error.InvalidInstanceId;
    }
}

fn lowerHex(bytes: []const u8) bool {
    for (bytes) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return false;
    return true;
}

pub fn validateReply(gpa: std.mem.Allocator, encoded: []const u8, operation: []const u8, epoch: []const u8, generation: u64, seq: u64) Error!void {
    if (encoded.len == 0 or encoded.len > max_frame_bytes or !std.unicode.utf8ValidateSlice(encoded) or std.mem.startsWith(u8, encoded, "\xef\xbb\xbf")) return error.InvalidFrame;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, encoded, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always, .parse_numbers = false }) catch return error.InvalidReply;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidReply;
    const fields = parsed.value.object;
    if (fields.count() != 7) return error.InvalidReply;
    const version = fields.get("v") orelse return error.InvalidReply;
    const received_generation = fields.get("generation") orelse return error.InvalidReply;
    const received_sequence = fields.get("seq") orelse return error.InvalidReply;
    if (!integerEquals(version, 1) or !integerEquals(received_generation, generation) or !integerEquals(received_sequence, seq)) return error.InvalidReply;
    if (!stringEquals(fields.get("op"), operation) or !stringEquals(fields.get("epoch"), epoch) or !stringEquals(fields.get("tx"), "")) return error.InvalidReply;
    const body = fields.get("body") orelse return error.InvalidReply;
    if (body != .object or body.object.count() != 0) return error.InvalidReply;
}

fn integerEquals(value: std.json.Value, expected: u64) bool {
    if (value != .number_string) return false;
    const lexeme = value.number_string;
    if (lexeme.len == 0 or lexeme[0] < '1' or lexeme[0] > '9') return false;
    for (lexeme) |byte| if (byte < '0' or byte > '9') return false;
    const integer = std.fmt.parseInt(u64, lexeme, 10) catch return false;
    return integer <= max_integer and integer == expected;
}

fn stringEquals(value: ?std.json.Value, expected: []const u8) bool {
    const actual = value orelse return false;
    return actual == .string and std.mem.eql(u8, actual.string, expected);
}
