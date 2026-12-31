const std = @import("std");
const worker = @import("smtp_worker.zig");

const testing = std.testing;

test "smtp owner: framed stdin and response are bounded and joined" {
    var owner = worker.Owner.init(testing.allocator, testing.io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const reply = try worker.Test.execute(&owner, arena.allocator(), "{}", &.{ "/bin/sh", "-c", "dd bs=1 count=4 >/dev/null 2>/dev/null; printf '{\"ok\":false,\"reason\":\"SMTP authentication failed (535)\"}'" }, 1000);
    try testing.expect(!reply.ok);
    try testing.expectEqualStrings("SMTP authentication failed (535)", reply.reason.?);
    try owner.shutdownChecked();
    try testing.expectError(error.SmtpAdmissionClosed, worker.Test.execute(&owner, arena.allocator(), "{}", &.{"/usr/bin/true"}, 1000));
}

test "smtp owner: blocked stdin and descendant output obey deadline" {
    var owner = worker.Owner.init(testing.allocator, testing.io);
    const payload = try testing.allocator.alloc(u8, 16 * 1024);
    defer testing.allocator.free(payload);
    @memset(payload, 'x');
    const started = std.Io.Clock.Timestamp.now(testing.io, .awake);
    try testing.expectError(error.SmtpTimeout, worker.Test.execute(&owner, testing.allocator, payload, &.{ "/bin/sh", "-c", "sleep 30 & wait" }, 50));
    const elapsed = started.durationTo(.now(testing.io, .awake)).raw.nanoseconds;
    try testing.expect(elapsed < 5 * std.time.ns_per_s);
    try owner.shutdownChecked();
}

test "smtp owner: timeout reaps leader and descendant group" {
    var owner = worker.Owner.init(testing.allocator, testing.io);
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try fixture.dir.realPath(testing.io, &directory);
    const script = try std.fmt.allocPrint(testing.allocator, "echo $$ > '{s}/leader'; sleep 30 & echo $! > '{s}/descendant'; wait", .{ directory[0..length], directory[0..length] });
    defer testing.allocator.free(script);
    try testing.expectError(error.SmtpTimeout, worker.Test.execute(&owner, testing.allocator, "{}", &.{ "/bin/sh", "-c", script }, 150));
    for ([_][]const u8{ "leader", "descendant" }) |name| {
        const bytes = try fixture.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(32));
        defer testing.allocator.free(bytes);
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, bytes, "\n"), 10);
        for (0..200) |_| {
            std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
                error.ProcessNotFound => break,
                else => return err,
            };
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
    }
    try owner.shutdownChecked();
}

test "smtp owner: response overflow and nonzero worker leave no pending owner" {
    var owner = worker.Owner.init(testing.allocator, testing.io);
    const overflow = worker.Test.execute(&owner, testing.allocator, "{}", &.{ "/bin/sh", "-c", "dd bs=1 count=4 >/dev/null 2>/dev/null; head -c 1025 /dev/zero" }, 1000);
    try testing.expectError(error.StdoutTooLong, overflow);
    try testing.expectError(error.SmtpWorkerFailed, worker.Test.execute(&owner, testing.allocator, "{}", &.{ "/bin/sh", "-c", "dd bs=1 count=4 >/dev/null 2>/dev/null; exit 7" }, 1000));
    try owner.shutdownChecked();
}

const Pending = struct {
    owner: *worker.Owner,
    payload: []const u8,
    failure: ?anyerror = null,
    started: std.Io.Event = .unset,

    fn run(self: *Pending) std.Io.Cancelable!void {
        self.started.set(testing.io);
        _ = worker.Test.execute(self.owner, testing.allocator, self.payload, &.{ "/bin/sh", "-c", "sleep 30 & wait" }, 10_000) catch |err| {
            self.failure = err;
            return;
        };
    }
};

test "smtp owner: scope cancellation joins writer before request release" {
    var owner = worker.Owner.init(testing.allocator, testing.io);
    const payload = try testing.allocator.alloc(u8, 16 * 1024);
    defer testing.allocator.free(payload);
    @memset(payload, 'x');
    var pending: Pending = .{ .owner = &owner, .payload = payload };
    var consumers: std.Io.Group = .init;
    defer consumers.cancel(testing.io);
    try consumers.concurrent(testing.io, Pending.run, .{&pending});
    try pending.started.wait(testing.io);
    try testing.io.sleep(.fromMilliseconds(30), .awake);
    consumers.cancel(testing.io);
    try testing.expectEqual(error.Canceled, pending.failure.?);
    try owner.shutdownChecked();
}

test "smtp owner: admission close aborts active send and requires consumer join" {
    var owner = worker.Owner.init(testing.allocator, testing.io);
    var pending: Pending = .{ .owner = &owner, .payload = "{}" };
    var consumers: std.Io.Group = .init;
    defer consumers.cancel(testing.io);
    try consumers.concurrent(testing.io, Pending.run, .{&pending});
    try pending.started.wait(testing.io);
    try testing.io.sleep(.fromMilliseconds(30), .awake);
    owner.closeAdmission();
    try consumers.await(testing.io);
    try testing.expectEqual(error.Canceled, pending.failure.?);
    try owner.shutdownChecked();
}

test "smtp owner: cleanup uncertainty remains latched without retry" {
    var owner = worker.Owner.init(testing.allocator, testing.io);
    try worker.Test.retain(&owner, .{ .cause = error.Timeout, .cleanup_error = error.GroupStateFailed, .leader_pid = 123 });
    defer worker.Test.releaseFixture(&owner);
    try testing.expectError(error.CleanupUnconfirmed, owner.shutdownChecked());
    try testing.expectError(error.CleanupUnconfirmed, owner.shutdownChecked());
    try testing.expectError(error.SmtpAdmissionClosed, worker.Test.execute(&owner, testing.allocator, "{}", &.{"/usr/bin/true"}, 1000));
}
