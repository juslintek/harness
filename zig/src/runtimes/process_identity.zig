const std = @import("std");

pub const awaiting_start_gate = "awaiting-linux-start-gate-v1";

pub const Scope = struct {
    boot: []const u8,
    pid_namespace: u64,
};

pub fn linuxScope(arena: std.mem.Allocator, io: std.Io) !Scope {
    const boot = std.mem.trim(u8, try readProc(arena, io, "/proc/sys/kernel/random/boot_id", 128), &std.ascii.whitespace);
    if (!validBootId(boot)) return error.InvalidBootIdentity;
    const status = try readProc(arena, io, "/proc/self/status", 16 * 1024);
    if (!pidViewMatches(status, std.c.getpid())) return error.UntrustedProcView;
    var link: [64]u8 = undefined;
    const len = try std.Io.Dir.cwd().readLink(io, "/proc/self/ns/pid", &link);
    return .{ .boot = boot, .pid_namespace = try parseNamespace(link[0..len]) };
}

fn pidViewMatches(status: []const u8, pid: std.posix.pid_t) bool {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        const values = std.mem.cutPrefix(u8, line, "NSpid:") orelse continue;
        var fields = std.mem.tokenizeAny(u8, values, &std.ascii.whitespace);
        const observed = std.fmt.parseUnsigned(std.posix.pid_t, fields.next() orelse return false, 10) catch return false;
        return observed == pid and fields.next() == null;
    }
    return false;
}

pub fn captureLinux(arena: std.mem.Allocator, io: std.Io, pid: std.posix.pid_t) ![]const u8 {
    if (pid <= 0) return error.InvalidProcessIdentity;
    const scope = try linuxScope(arena, io);
    const path = try std.fmt.allocPrint(arena, "/proc/{d}/stat", .{pid});
    const stat = try readProc(arena, io, path, 4096);
    const ticks = try startTicks(stat, pid);
    return std.fmt.allocPrint(arena, "linux:{s}:{d}:{d}", .{ scope.boot, scope.pid_namespace, ticks });
}

pub fn inScope(identity: []const u8, scope: Scope) bool {
    var parts = std.mem.splitScalar(u8, identity, ':');
    if (!std.mem.eql(u8, parts.next() orelse return false, "linux")) return false;
    if (!std.mem.eql(u8, parts.next() orelse return false, scope.boot)) return false;
    const namespace = std.fmt.parseUnsigned(u64, parts.next() orelse return false, 10) catch return false;
    _ = std.fmt.parseUnsigned(u64, parts.next() orelse return false, 10) catch return false;
    return namespace == scope.pid_namespace and parts.next() == null;
}

fn parseNamespace(link: []const u8) !u64 {
    if (!std.mem.startsWith(u8, link, "pid:[") or !std.mem.endsWith(u8, link, "]")) return error.InvalidPidNamespace;
    return std.fmt.parseUnsigned(u64, link[5 .. link.len - 1], 10) catch error.InvalidPidNamespace;
}

fn readProc(arena: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [256]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(limit));
}

fn validBootId(boot_id: []const u8) bool {
    if (boot_id.len != 36) return false;
    for (boot_id, 0..) |byte, i| {
        switch (i) {
            8, 13, 18, 23 => if (byte != '-') return false,
            else => if (!std.ascii.isHex(byte)) return false,
        }
    }
    return true;
}

fn startTicks(stat: []const u8, pid: std.posix.pid_t) !u64 {
    const start = std.mem.indexOfScalar(u8, stat, '(') orelse return error.InvalidProcessIdentity;
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.InvalidProcessIdentity;
    if (end <= start) return error.InvalidProcessIdentity;
    const leader = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, stat[0..start], " "), 10) catch return error.InvalidProcessIdentity;
    var fields = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    _ = fields.next() orelse return error.InvalidProcessIdentity;
    _ = fields.next() orelse return error.InvalidProcessIdentity;
    const group = std.fmt.parseInt(std.posix.pid_t, fields.next() orelse return error.InvalidProcessIdentity, 10) catch return error.InvalidProcessIdentity;
    if (leader != pid) return error.InvalidProcessIdentity;
    if (group != pid) return error.ProcessIsNotGroupLeader;
    for (6..22) |_| _ = fields.next() orelse return error.InvalidProcessIdentity;
    return std.fmt.parseInt(u64, fields.next() orelse return error.InvalidProcessIdentity, 10) catch error.InvalidProcessIdentity;
}

test "Linux process identity reads the boot and start identity of the exact group leader" {
    const testing = std.testing;
    const stat = "17 (fixture ) node) S 1 17 2 0 0 4194304 1 0 0 0 0 0 0 0 20 0 1 0 775501 4096";
    try testing.expectEqual(@as(u64, 775501), try startTicks(stat, 17));
    try testing.expectError(error.InvalidProcessIdentity, startTicks(stat, 18));
    try testing.expectError(error.ProcessIsNotGroupLeader, startTicks("17 (node) S 1 18 2", 17));
    try testing.expect(validBootId("24a87343-5885-4591-bbf3-33ce0f7aaf60"));
    try testing.expect(!validBootId("../escaped"));
    const boot = "24a87343-5885-4591-bbf3-33ce0f7aaf60";
    const scope: Scope = .{ .boot = boot, .pid_namespace = try parseNamespace("pid:[42]") };
    try testing.expect(inScope("linux:" ++ boot ++ ":42:1234", scope));
    try testing.expect(!inScope("linux:" ++ boot ++ ":12:1234", scope));
    try testing.expect(!inScope("linux:" ++ boot ++ ":1234", scope));
    try testing.expectError(error.InvalidPidNamespace, parseNamespace("mnt:[42]"));
    try testing.expect(pidViewMatches("Tgid:\t42\nNSpid:\t42\n", 42));
    try testing.expect(!pidViewMatches("NSpid:\t123\t42\n", 42));
}
