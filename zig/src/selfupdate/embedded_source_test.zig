const std = @import("std");
const source = @import("embedded_source.zig");
const boot = @import("../http/boot.zig");
const lock = @import("../db/lock.zig");
const transport_module = @import("update_transport.zig");
const request_run = @import("request_run.zig");
const testing = std.testing;
const io = testing.io;
const epoch = "0123456789abcdef0123456789abcdef";
const commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

fn unobserved(mode: transport_module.Mode) !transport_module.Transport {
    return .{
        .connection = .{ .io = io, .gpa = testing.allocator, .fd = -1, .parent = 1, .identity = undefined, .epoch = epoch.*, .generation = 1, .state = .closed },
        .mode = mode,
        .session = try transport_module.wire.Session.init(epoch, 1, if (mode == .coordinator) .coordinator else .previous),
    };
}

const Fixture = struct {
    temporary: testing.TmpDir,
    path: [:0]u8,
    home: *boot.Home,

    fn init() !Fixture {
        var temporary = testing.tmpDir(.{});
        errdefer temporary.cleanup();
        const path = try temporary.dir.realPathFileAlloc(io, ".", testing.allocator);
        errdefer testing.allocator.free(path);
        var held: lock.Held = .{};
        const home = try boot.Home.open(testing.allocator, io, path, &held);
        return .{ .temporary = temporary, .path = path, .home = home };
    }

    fn deinit(self: *Fixture) void {
        self.home.close();
        testing.allocator.free(self.path);
        self.temporary.cleanup();
    }
};

test "embedded source: constructor freezes local strings and idle tick preserves actual exclusion" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var transport = try unobserved(.initial_previous);
    defer transport.deinit();
    var mailbox: request_run.Mailbox = .{};
    var version = "fixture".*;
    var compiled_commit = commit.*;
    const handler = try source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, fixture.path, &version, &compiled_commit, 8080);
    defer handler.destroy() catch unreachable;
    version[0] = 'X';
    compiled_commit[0] = 'b';
    try testing.expectEqualStrings("fixture", handler.version);
    try testing.expectEqualStrings(commit, handler.commit);
    try testing.expectEqual(source.Action.none, try handler.tick());
    try testing.expect(!mailbox.busy(io));
    try testing.expectEqual(@as(usize, 0), transport.outgoing.queued_bytes);
    try fixture.home.home_lock.assertHeld();
    var held: lock.Held = .{};
    try testing.expectError(error.AlreadyLocked, lock.acquire(io, fixture.home.dir, &held));
}

test "embedded source: constructor rejects wrong role port canonical path and physical home" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var transport = try unobserved(.coordinator);
    defer transport.deinit();
    var mailbox: request_run.Mailbox = .{};
    try testing.expectError(error.InvalidRole, source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, fixture.path, "fixture", commit, 8080));
    transport.mode = .initial_previous;
    transport.session.role = .previous;
    try testing.expectError(error.InvalidPort, source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, fixture.path, "fixture", commit, 0));
    try testing.expectError(error.InvalidPath, source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, "relative", "fixture", commit, 8080));
    const ambiguous = try std.fmt.allocPrint(testing.allocator, "{s}/.", .{fixture.path});
    defer testing.allocator.free(ambiguous);
    try testing.expectError(error.NoncanonicalHome, source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, ambiguous, "fixture", commit, 8080));
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    const other_path = try other.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(other_path);
    try testing.expectError(error.HomeIdentityMismatch, source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, other_path, "fixture", commit, 8080));
    try fixture.home.home_lock.assertHeld();
}

test "embedded source: serialized cancellation response cannot release home or claim authority" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var transport = try unobserved(.initial_previous);
    defer transport.deinit();
    var mailbox: request_run.Mailbox = .{};
    const handler = try source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, fixture.path, "fixture", commit, 8080);
    defer handler.destroy() catch unreachable;
    const response: transport_module.wire.Envelope = .{ .op = .CANCEL_ACK, .epoch = epoch, .tx = "", .generation = 1, .seq = 4, .body = .{ .CANCEL_ACK = .{} } };
    try testing.expectError(error.Closed, handler.received(response));
    try testing.expect(transport.failed);
    try testing.expect(!transport.binding_claimed);
    try testing.expect(handler.controller == null);
    try testing.expect(handler.owner == null);
    try testing.expect(!mailbox.busy(io));
    try fixture.home.home_lock.assertHeld();
}

test "embedded source: quiesced refuses early closed-home ownership without consuming exclusion" {
    var fixture = try Fixture.init();
    var consumed = false;
    defer {
        if (!consumed) fixture.home.close();
        testing.allocator.free(fixture.path);
        fixture.temporary.cleanup();
    }
    var transport = try unobserved(.initial_previous);
    defer transport.deinit();
    var mailbox: request_run.Mailbox = .{};
    const handler = try source.Handler.create(testing.allocator, io, fixture.home, &transport, &mailbox, fixture.path, "fixture", commit, 8080);
    defer handler.destroy() catch unreachable;
    var closed = try fixture.home.closeDatabaseRetainingLock();
    consumed = true;
    defer closed.close();
    const request: transport_module.wire.Envelope = .{ .op = .QUIESCE, .epoch = epoch, .tx = "abcdef0123456789abcdef0123456789", .generation = 1, .seq = 1, .body = .{ .QUIESCE = .{} } };
    try testing.expectError(error.InvalidState, handler.quiesced(&closed, request));
    try testing.expect(closed.resources != null);
    try testing.expect(handler.closed == null);
    try (try closed.homeLock()).assertHeld();
}

test "embedded source: complete production controller and pipeline paths compile" {
    testing.refAllDecls(source);
    testing.refAllDecls(source.Handler);
}
