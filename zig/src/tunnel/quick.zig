const std = @import("std");
const builtin = @import("builtin");
const process = @import("../runtimes/process.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Pid = std.posix.pid_t;

extern "c" fn harness_raw_waitid(pid: Pid, exited: *c_int, error_number: *c_int) c_int;
extern "c" fn harness_raw_group_state(pgid: Pid, leader: Pid, error_number: *c_int) c_int;
extern "c" fn harness_raw_signal_group(pgid: Pid, signal_number: c_int, error_number: *c_int) c_int;

pub const Quick = struct {
    gpa: Allocator,
    io: Io,
    child: std.process.Child,
    pgid: Pid,
    drain: Io.Group = .init,
    origin_ready: Io.Mutex = .init,
    origin: [96]u8 = undefined,
    origin_len: usize = 0,

    pub fn spawn(gpa: Allocator, io: Io, home: []const u8, env: *const std.process.Environ.Map, argv: []const []const u8) !*Quick {
        const quick = try gpa.create(Quick);
        errdefer gpa.destroy(quick);
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = home },
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
            .pgid = 0,
        });
        quick.* = .{ .gpa = gpa, .io = io, .child = child, .pgid = child.id.? };
        return quick;
    }

    pub fn drainOutput(quick: *Quick) !void {
        try quick.drain.concurrent(quick.io, consumeStderr, .{ quick, quick.child.stderr.? });
    }

    fn consumeStderr(quick: *Quick, stderr: Io.File) void {
        var buffer: [4096]u8 = undefined;
        var rolling: [8192]u8 = undefined;
        var len: usize = 0;
        var found = false;
        var stream = stderr.reader(quick.io, &buffer);
        const reader = &stream.interface;
        while (true) {
            const chunk = reader.peekGreedy(1) catch return;
            if (!found) {
                @memcpy(rolling[len..][0..chunk.len], chunk);
                len += chunk.len;
                if (findOrigin(rolling[0..len])) |origin| {
                    quick.origin_ready.lockUncancelable(quick.io);
                    @memcpy(quick.origin[0..origin.len], origin);
                    quick.origin_len = origin.len;
                    quick.origin_ready.unlock(quick.io);
                    found = true;
                }
                const retained = @min(len, quick.origin.len);
                std.mem.copyForwards(u8, rolling[0..retained], rolling[len - retained .. len]);
                len = retained;
            }
            reader.toss(chunk.len);
        }
    }

    pub fn alive(quick: *Quick) !bool {
        if (quick.child.id == null) return false;
        var exited: c_int = 0;
        var error_number: c_int = 0;
        if (harness_raw_waitid(quick.pgid, &exited, &error_number) != 0) return error.TunnelExitUnconfirmed;
        return exited == 0;
    }

    fn copyOrigin(quick: *Quick, arena: Allocator) !?[]const u8 {
        quick.origin_ready.lockUncancelable(quick.io);
        defer quick.origin_ready.unlock(quick.io);
        if (quick.origin_len == 0) return null;
        return try arena.dupe(u8, quick.origin[0..quick.origin_len]);
    }

    pub fn waitOrigin(quick: *Quick, arena: Allocator) !?[]const u8 {
        const io = quick.io;
        const clock = Io.Clock.awake;
        const deadline = Io.Clock.Timestamp.now(io, clock).addDuration(.{ .raw = .fromSeconds(20), .clock = clock });
        while (Io.Clock.Timestamp.now(io, clock).raw.nanoseconds < deadline.raw.nanoseconds) {
            if (!try quick.alive()) return null;
            if (try quick.copyOrigin(arena)) |origin| return origin;
            try io.sleep(.fromMilliseconds(25), clock);
        }
        return null;
    }

    fn signal(quick: *Quick, sig: std.posix.SIG) !void {
        std.debug.assert(quick.child.id != null);
        var error_number: c_int = 0;
        if (harness_raw_signal_group(quick.pgid, @intCast(@backingInt(sig)), &error_number) < 0)
            return error.TunnelGroupSignalFailed;
    }

    fn otherMembers(quick: *Quick) !bool {
        var error_number: c_int = 0;
        const status = harness_raw_group_state(quick.pgid, quick.pgid, &error_number);
        if (status < 0) return error.TunnelGroupStateUnconfirmed;
        return status != 0;
    }

    fn cleanupSignal(quick: *Quick, sig: std.posix.SIG) !void {
        quick.signal(sig) catch |err| {
            if (builtin.os.tag == .macos and !try quick.alive() and !try quick.otherMembers()) return;
            return err;
        };
    }

    fn reap(quick: *Quick) !void {
        quick.drain.cancel(quick.io);
        _ = try quick.child.wait(quick.io);
    }

    pub fn stop(quick: *Quick) !void {
        const io = quick.io;
        const previous = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(previous);
        const clock = Io.Clock.awake;
        const now = Io.Clock.Timestamp.now(io, clock);
        const grace = now.addDuration(.{ .raw = .fromMilliseconds(100), .clock = clock });
        const deadline = now.addDuration(.{ .raw = .fromMilliseconds(2100), .clock = clock });
        var signaled_term = false;
        var signaled_kill = false;
        while (quick.child.id != null) {
            const exited = !try quick.alive();
            if (exited and builtin.os.tag == .macos and !try quick.otherMembers()) {
                try quick.reap();
                quick.gpa.destroy(quick);
                return;
            }
            if (exited and builtin.os.tag != .macos and signaled_kill) {
                try quick.reap();
                break;
            }
            const elapsed = Io.Clock.Timestamp.now(io, clock).raw.nanoseconds;
            if (elapsed >= deadline.raw.nanoseconds) return error.TunnelGroupExitUnconfirmed;
            if (!signaled_term and !exited) {
                try quick.cleanupSignal(.TERM);
                signaled_term = true;
            }
            if (!signaled_kill and (exited or elapsed >= grace.raw.nanoseconds)) {
                try quick.cleanupSignal(.KILL);
                signaled_kill = true;
            }
            try io.sleep(.fromMilliseconds(10), clock);
        }
        while (process.groupExists(quick.pgid)) {
            if (Io.Clock.Timestamp.now(io, clock).raw.nanoseconds >= deadline.raw.nanoseconds)
                return error.TunnelGroupExitUnconfirmed;
            try io.sleep(.fromMilliseconds(10), clock);
        }
        quick.gpa.destroy(quick);
    }
};

fn findOrigin(data: []const u8) ?[]const u8 {
    const prefix = "https://";
    const suffix = ".trycloudflare.com";
    var offset: usize = 0;
    while (std.mem.findPos(u8, data, offset, prefix)) |start| {
        offset = start + prefix.len;
        var end = offset;
        while (end < data.len and (std.ascii.isAlphanumeric(data[end]) or data[end] == '-')) : (end += 1) {}
        if (end == offset or end - offset > 63 or data[offset] == '-' or data[end - 1] == '-') continue;
        if (!std.mem.startsWith(u8, data[end..], suffix)) continue;
        const after = end + suffix.len;
        if (after == data.len or std.mem.findScalar(u8, " \t\r\n|\"'<>()[]", data[after]) == null) continue;
        return data[start..after];
    }
    return null;
}

test "tunnel quick origins only select a complete vendor hostname" {
    const t = std.testing;
    try t.expectEqualStrings("https://safe-1.trycloudflare.com", findOrigin("| https://safe-1.trycloudflare.com |").?);
    try t.expect(findOrigin("https://safe-1.trycloudflare.com") == null);
    try t.expect(findOrigin("https://safe-1.trycloudflare.com.other.example") == null);
    try t.expect(findOrigin("https://other.example") == null);
}
