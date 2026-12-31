const std = @import("std");
const builtin = @import("builtin");
const transfer = @import("home_transfer.zig");
const locks = @import("../db/lock.zig");
const control = @import("../selfupdate/control_startup.zig");
const testing = std.testing;
const epoch = "0123456789abcdef0123456789abcdef";
const Address = extern struct { len: u8, family: u8 = 1, path: [104]u8 = @splat(0) };
const PollFd = extern struct { fd: c_int, events: i16 = 1, revents: i16 = 0 };
extern "c" fn socket(c_int, c_int, c_int) c_int;
extern "c" fn bind(c_int, *const Address, u32) c_int;
extern "c" fn listen(c_int, c_int) c_int;
extern "c" fn accept(c_int, ?*anyopaque, ?*u32) c_int;
extern "c" fn close(c_int) c_int;
extern "c" fn fork() i32;
extern "c" fn pipe(*[2]c_int) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn poll([*]PollFd, u32, c_int) c_int;
extern "c" fn kill(i32, c_int) c_int;
extern "c" fn waitpid(i32, *c_int, c_int) i32;
extern "c" fn _exit(c_int) noreturn;

fn receive(fd: c_int) !u8 {
    var descriptor: PollFd = .{ .fd = fd };
    if (poll(@ptrCast(&descriptor), 1, 10000) != 1) return error.FixtureTimeout;
    var byte: [1]u8 = undefined;
    if (read(fd, &byte, 1) != 1) return error.FixtureClosed;
    return byte[0];
}

fn send(fd: c_int, byte: u8) !void {
    if (write(fd, &.{byte}, 1) != 1) return error.FixtureClosed;
}

fn recipient(home: std.Io.Dir, path: []const u8, start: c_int) !void {
    var source_bytes: [4]u8 = undefined;
    if (read(start, &source_bytes, 4) != 4) return error.FixtureClosed;
    const source_pid = std.mem.readInt(i32, &source_bytes, builtin.cpu.arch.endian());
    const io = std.Io.Threaded.global_single_threaded.io();
    var connection = try control.connect(io, testing.allocator, path, epoch, 2);
    defer connection.close();
    try send(connection.fd, 'R');
    try testing.expectEqual(@as(u8, 'E'), try receive(connection.fd));
    var early = try transfer.TestIssuer.init(&connection, home, source_pid, std.c.getpid(), .adoption);
    try testing.expectError(error.LockNotOwned, locks.adoptVerified(io, home, early.authorization()));
    try testing.expectError(error.AuthorizationConsumed, locks.adoptVerified(io, home, early.authorization()));
    try testing.expectError(error.ParticipantMismatch, transfer.TestIssuer.init(&connection, home, source_pid, std.c.getpid(), .publication));
    try send(connection.fd, 'N');
    try testing.expectEqual(@as(u8, 'A'), try receive(connection.fd));
    var held: locks.Held = .{};
    try testing.expectError(error.AlreadyLocked, locks.acquire(io, home, &held));
    try testing.expectEqual(@as(u64, @intCast(std.c.getpid())), held.pid);
    var issuer = try transfer.TestIssuer.init(&connection, home, source_pid, std.c.getpid(), .adoption);
    var owner = try locks.adoptVerified(io, home, issuer.authorization());
    defer owner.release();
    try owner.assertHeld();
    try testing.expectError(error.AuthorizationConsumed, locks.adoptVerified(io, home, issuer.authorization()));
    var retired_source = try transfer.TestIssuer.init(&connection, home, source_pid, std.c.getpid(), .adoption);
    try send(connection.fd, 'D');
    try testing.expectEqual(@as(u8, 'F'), try receive(connection.fd));
    try testing.expectError(error.ParticipantUnavailable, retired_source.authorization().consumeAdoption(home));
    try owner.assertHeld();
    owner.release();
    try send(connection.fd, 'X');
}

fn source(home: std.Io.Dir, other: std.Io.Dir, path: []const u8, recipient_pid: i32) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var connection = try control.connect(io, testing.allocator, path, epoch, 1);
    defer connection.close();
    try send(connection.fd, 'S');
    var held: locks.Held = .{};
    var owner = try locks.acquire(io, home, &held);
    defer owner.release();
    var issuer = try transfer.TestIssuer.init(&connection, home, std.c.getpid(), recipient_pid, .publication);
    try home.createDir(io, "publication-failure", .default_dir);
    const failure_home = try home.openDir(io, "publication-failure", .{});
    defer failure_home.close(io);
    var failed_owner = try locks.acquire(io, failure_home, &held);
    defer failed_owner.release();
    var failed_issuer = try transfer.TestIssuer.init(&connection, failure_home, std.c.getpid(), recipient_pid, .publication);
    var temporary_name: [80]u8 = undefined;
    const obstruction = try std.fmt.bufPrint(&temporary_name, "harness.lock.{d}.tmp", .{recipient_pid});
    try failure_home.createDir(io, obstruction, .default_dir);
    if (failed_owner.transferVerified(failed_issuer.authorization())) |_| return error.PublicationFailureExpected else |_| {}
    try testing.expect(failed_owner.released);
    try testing.expect(failed_issuer.backing.consumed.load(.acquire));
    failed_owner.release();
    try testing.expectError(error.AuthorizationConsumed, failed_issuer.authorization().consumePublication(failure_home));
    try testing.expectError(error.AlreadyLocked, locks.acquire(io, failure_home, &held));
    try testing.expectEqual(@as(u64, @intCast(std.c.getpid())), held.pid);
    const original = issuer.backing;
    try testing.expectError(error.HomeIdentityMismatch, issuer.authorization().consumePublication(other));
    issuer.backing.source.role = .candidate;
    try testing.expectError(error.ParticipantRoleMismatch, owner.transferVerified(issuer.authorization()));
    issuer.backing = original;
    connection.generation = 9;
    try testing.expectError(error.GenerationMismatch, owner.transferVerified(issuer.authorization()));
    connection.generation = 1;
    connection.epoch[0] = 'f';
    try testing.expectError(error.EpochMismatch, owner.transferVerified(issuer.authorization()));
    connection.epoch = epoch.*;
    issuer.backing.recipient.identity.born_seconds += 1;
    try testing.expectError(error.ParticipantMismatch, owner.transferVerified(issuer.authorization()));
    issuer.backing = original;
    issuer.backing.recipient.identity.audit[7] +%= 1;
    try testing.expectError(error.ParticipantMismatch, owner.transferVerified(issuer.authorization()));
    issuer.backing = original;
    issuer.backing.direction = .adoption;
    try testing.expectError(error.AuthorizationDirectionMismatch, owner.transferVerified(issuer.authorization()));
    issuer.backing = original;
    issuer.backing.transaction[0] = '2';
    try testing.expectError(error.TransactionMismatch, owner.transferVerified(issuer.authorization()));
    issuer.backing = original;
    issuer.registered.recipient.generation = 3;
    try testing.expectError(error.GenerationMismatch, owner.transferVerified(issuer.authorization()));
    issuer.registered.recipient.generation = 2;
    issuer.registered.active = false;
    try testing.expectError(error.InvalidTransferState, owner.transferVerified(issuer.authorization()));
    issuer.registered.active = true;
    try owner.assertHeld();
    try send(connection.fd, 'B');
    try testing.expectEqual(@as(u8, 'G'), try receive(connection.fd));
    try owner.transferVerified(issuer.authorization());
    try testing.expect(owner.released);
    owner.release();
    try testing.expectError(error.AuthorizationConsumed, issuer.authorization().consumePublication(home));
    try testing.expectError(error.AlreadyLocked, locks.acquire(io, home, &held));
    try testing.expectEqual(@as(u64, @intCast(recipient_pid)), held.pid);
    try send(connection.fd, 'P');
    try testing.expectEqual(@as(u8, 'U'), try receive(connection.fd));
    owner.release();
    try testing.expectError(error.LockReleased, owner.assertHeld());
    try testing.expectError(error.AlreadyLocked, locks.acquire(io, home, &held));
    try testing.expectEqual(@as(u64, @intCast(recipient_pid)), held.pid);
    var disconnect = try transfer.TestIssuer.init(&connection, home, std.c.getpid(), recipient_pid, .publication);
    try send(connection.fd, 'Q');
    _ = receive(connection.fd) catch {};
    if (disconnect.authorization().consumePublication(home)) |_| return error.DisconnectedGrantAccepted else |_| {}
    try testing.expect(!disconnect.backing.consumed.load(.acquire));
}

fn finishChild(outcome: anyerror!void) noreturn {
    outcome catch |err| {
        std.debug.print("home transfer fixture failed: {t}\n", .{err});
        _exit(1);
    };
    _exit(0);
}

fn reap(pid: i32) !void {
    var status: c_int = 0;
    if (waitpid(pid, &status, 0) != pid or status != 0) return error.FixtureChildFailed;
}

test "verified home transfer: live parent participants publication adoption and lost source ACK" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    var path_buffer: [100]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/tmp/harness-transfer-{d}.sock", .{std.c.getpid()});
    const listener = socket(1, 1, 0);
    if (listener < 0) return error.FixtureSocketFailed;
    defer _ = close(listener);
    var address: Address = .{ .len = @intCast(path.len + 3) };
    @memcpy(address.path[0..path.len], path);
    if (bind(listener, &address, address.len) != 0) return error.FixtureBindFailed;
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    if (listen(listener, 2) != 0) return error.FixtureListenFailed;
    var start: [2]c_int = undefined;
    if (pipe(&start) != 0) return error.FixturePipeFailed;
    defer _ = close(start[0]);
    defer _ = close(start[1]);
    const recipient_pid = fork();
    if (recipient_pid < 0) return error.FixtureForkFailed;
    if (recipient_pid == 0) finishChild(recipient(home.dir, path, start[0]));
    var recipient_reaped = false;
    defer if (!recipient_reaped) {
        _ = kill(recipient_pid, 9);
        reap(recipient_pid) catch {};
    };
    const source_pid = fork();
    if (source_pid < 0) return error.FixtureForkFailed;
    if (source_pid == 0) finishChild(source(home.dir, other.dir, path, recipient_pid));
    var source_reaped = false;
    defer if (!source_reaped) {
        _ = kill(source_pid, 9);
        reap(source_pid) catch {};
    };
    var source_bytes: [4]u8 = undefined;
    std.mem.writeInt(i32, &source_bytes, source_pid, builtin.cpu.arch.endian());
    if (write(start[1], &source_bytes, 4) != 4) return error.FixtureClosed;
    var source_fd: c_int = -1;
    var recipient_fd: c_int = -1;
    defer if (source_fd >= 0) {
        _ = close(source_fd);
    };
    defer if (recipient_fd >= 0) {
        _ = close(recipient_fd);
    };
    for (0..2) |_| {
        var descriptor: PollFd = .{ .fd = listener };
        if (poll(@ptrCast(&descriptor), 1, 10000) != 1) return error.FixtureTimeout;
        const accepted = accept(listener, null, null);
        if (accepted < 0) return error.FixtureAcceptFailed;
        switch (try receive(accepted)) {
            'S' => source_fd = accepted,
            'R' => recipient_fd = accepted,
            else => {
                _ = close(accepted);
                return error.FixtureRoleMismatch;
            },
        }
    }
    try testing.expect(source_fd >= 0 and recipient_fd >= 0);
    try testing.expectEqual(@as(u8, 'B'), try receive(source_fd));
    try send(recipient_fd, 'E');
    try testing.expectEqual(@as(u8, 'N'), try receive(recipient_fd));
    try send(source_fd, 'G');
    try testing.expectEqual(@as(u8, 'P'), try receive(source_fd));
    try send(recipient_fd, 'A');
    try testing.expectEqual(@as(u8, 'D'), try receive(recipient_fd));
    try send(source_fd, 'U');
    try testing.expectEqual(@as(u8, 'Q'), try receive(source_fd));
    _ = close(source_fd);
    source_fd = -1;
    try reap(source_pid);
    source_reaped = true;
    try send(recipient_fd, 'F');
    try testing.expectEqual(@as(u8, 'X'), try receive(recipient_fd));
    try reap(recipient_pid);
    recipient_reaped = true;
    var held: locks.Held = .{};
    var owner = try locks.acquire(io, home.dir, &held);
    owner.release();
}
