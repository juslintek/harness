const std = @import("std");
const runner = @import("request_run.zig");
const testing = std.testing;

test "selfupdate runner: acknowledgement binds exact request nonce and actual helper pid" {
    try testing.expect(runner.acknowledgementMatches("ready:request:42:nonce", "request", "nonce", 42));
    try testing.expect(!runner.acknowledgementMatches("ready:request:43:nonce", "request", "nonce", 42));
    try testing.expect(!runner.acknowledgementMatches("ready:other:42:nonce", "request", "nonce", 42));
    try testing.expect(!runner.acknowledgementMatches("ready:request:42:foreign", "request", "nonce", 42));
    try testing.expect(!runner.acknowledgementMatches("ready:request:42:nonce\nextra", "request", "nonce", 42));
}

test "selfupdate runner: embedded and managed launches fail closed" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var configuration: @import("../config.zig").Config = .{ .home = "/fixture", .host = "127.0.0.1", .port = 4100, .origin = null, .trust_proxy = false };
    try runner.requireStandalone(configuration, &env);
    configuration.embedded_parent_pid = 42;
    try testing.expectError(error.UnsupportedLaunchMode, runner.requireStandalone(configuration, &env));
    configuration.embedded_parent_pid = null;
    for ([_][]const u8{ "HARNESS_EMBEDDED_PARENT_PID", "INVOCATION_ID", "NOTIFY_SOCKET", "LAUNCH_JOBKEY_LABEL" }) |name| {
        try env.put(name, "fixture");
        try testing.expectError(error.UnsupportedLaunchMode, runner.requireStandalone(configuration, &env));
        _ = env.swapRemove(name);
    }
}

test "selfupdate runner: HTTP handlers and queue compile with owned execution" {
    const handlers = [_]@import("../http/routes.zig").HandlerFn{ runner.create, runner.approve };
    for (handlers) |handler| try testing.expect(@intFromPtr(handler) != 0);
}

test "selfupdate runner: retained previous bundle requires all helpers and assets" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const bin = try std.fs.path.join(arena, &.{ root, "bin" });
    const executable = try std.fs.path.join(arena, &.{ bin, "version", "bin", "harness" });
    try testing.expectError(error.UnsupportedInstallation, runner.stablePrevious(arena, testing.io, bin, "/foreign/harness"));
    try temporary.dir.createDirPath(testing.io, "bin/version/bin");
    try temporary.dir.writeFile(testing.io, .{ .sub_path = "bin/version/bin/harness", .data = "fixture" });
    try testing.expectError(error.UnsupportedInstallation, runner.stablePrevious(arena, testing.io, bin, executable));
    for ([_][]const u8{ "bin/version/bin/harness-hook", "bin/version/bin/harness-mcp-stdio" }) |name| try temporary.dir.writeFile(testing.io, .{ .sub_path = name, .data = "fixture" });
    try temporary.dir.createDirPath(testing.io, "bin/version/ui");
    try temporary.dir.createDirPath(testing.io, "bin/version/adapters");
    try runner.stablePrevious(arena, testing.io, bin, executable);
}

fn fixtureEnv() !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(testing.allocator);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

test "selfupdate runner: real harmless helper ack binds spawned pid and is reaped" {
    var env = try fixtureEnv();
    defer env.deinit();
    const child = try @import("../runtimes/process.zig").Process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "printf 'ready:request:%s:nonce\\n' \"$$\"; exec >/dev/null 2>/dev/null; exec sleep 30" }, .cwd = "/", .env = &env });
    defer child.destroy();
    defer _ = child.terminate(100) catch unreachable;
    try runner.waitAcknowledgement(child, "request", "nonce", 2000);
    try child.finishHandoff(2000);
    try testing.expect(child.child.stdout == null);
    try testing.expect(child.child.stderr == null);
    try testing.expect(@import("../runtimes/process.zig").pidExists(child.pgid));
}

test "selfupdate runner: bounded missing or forged acknowledgement never transfers ownership" {
    var env = try fixtureEnv();
    defer env.deinit();
    for ([_]struct { script: []const u8, failure: anyerror }{
        .{ .script = "exec sleep 30", .failure = error.AcknowledgementTimeout },
        .{ .script = "printf 'ready:request:1:nonce\\n'; exec sleep 30", .failure = error.InvalidAcknowledgement },
        .{ .script = "exit 0", .failure = error.HelperExited },
    }) |fixture| {
        const child = try @import("../runtimes/process.zig").Process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", fixture.script }, .cwd = "/", .env = &env });
        defer child.destroy();
        defer _ = child.terminate(100) catch unreachable;
        try testing.expectError(fixture.failure, runner.waitAcknowledgement(child, "request", "nonce", 50));
    }
}

test "selfupdate runner: strict helper arguments preserve commit and typed live settings" {
    var storage = std.heap.ArenaAllocator.init(testing.allocator);
    defer storage.deinit();
    const options: @import("swap.zig").Options = .{
        .home = "/home/fixture",
        .current = "/home/fixture/bin/current",
        .previous = "/home/fixture/bin/old/bin/harness",
        .candidate = "/home/fixture/bin/new/bin/harness",
        .snapshot = "/home/fixture/snapshots/request.db",
        .request = "request",
        .commit = "0123456789012345678901234567890123456789",
        .old_pid = 42,
        .port = 4100,
        .host = "127.0.0.1",
        .origin = "https://example.test",
        .trust_proxy = true,
        .fresh_linux_run = "{}",
        .version = "1.0.0",
        .previous_version = "0.9.9",
        .instance_id = "00000000-0000-0000-0000-000000000001",
        .nonce = "nonce",
    };
    const argv = try runner.helperArgs(storage.allocator(), options);
    try testing.expectEqualStrings(options.candidate, argv[0]);
    try testing.expectEqualStrings("swap", argv[1]);
    const parsed = try @import("swap.zig").parseArgs(argv[2..]);
    try testing.expectEqualStrings(options.commit, parsed.commit);
    try testing.expectEqualStrings("0.9.9", parsed.previous_version);
    try testing.expectEqualStrings(options.origin.?, parsed.origin.?);
    try testing.expectEqualStrings(options.fresh_linux_run.?, parsed.fresh_linux_run.?);
    try testing.expect(parsed.trust_proxy);
    try testing.expectEqual(options.port, parsed.port);
}

test "selfupdate runner: shutdown retains failed cleanup owner and retries safely" {
    var env = try fixtureEnv();
    defer env.deinit();
    var app: @import("../app.zig").App = undefined;
    var owner = runner.Runner.init(testing.allocator, testing.io, &app, &env, .{ .home = "/fixture", .host = "127.0.0.1", .port = 4100, .origin = null, .trust_proxy = false }, "instance");
    const child = try @import("../runtimes/process.zig").Process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exec sleep 30" }, .cwd = "/", .env = &env, .inject_terminate_failures = 1 });
    owner.helper = child;
    try testing.expectError(error.CleanupUnconfirmed, owner.shutdown());
    try testing.expect(owner.helper == child);
    try testing.expectError(error.CleanupRequired, owner.deinit());
    try owner.shutdown();
    try testing.expect(owner.helper == null);
    try owner.shutdown();
    try owner.deinit();
}

test "selfupdate runner: cancellation stops acknowledgement wait and permits confirmed reap" {
    var env = try fixtureEnv();
    defer env.deinit();
    const child = try @import("../runtimes/process.zig").Process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exec sleep 30" }, .cwd = "/", .env = &env });
    defer child.destroy();
    defer _ = child.terminate(100) catch unreachable;
    var started: std.Io.Event = .unset;
    var canceled: std.atomic.Value(bool) = .init(false);
    var tasks: std.Io.Group = .init;
    const Waiter = struct {
        fn wait(process: *@import("../runtimes/process.zig").Process, ready: *std.Io.Event, observed: *std.atomic.Value(bool)) void {
            ready.set(process.io);
            runner.waitAcknowledgement(process, "request", "nonce", 30_000) catch |err| {
                observed.store(err == error.Canceled, .release);
            };
        }
    };
    try tasks.concurrent(testing.io, Waiter.wait, .{ child, &started, &canceled });
    try started.wait(testing.io);
    tasks.cancel(testing.io);
    try testing.expect(canceled.load(.acquire));
}

test "selfupdate runner: failed handoff reaps helper before restoring current and preserves live marker" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try temporary.dir.writeFile(testing.io, .{ .sub_path = "old", .data = "previous" });
    try temporary.dir.writeFile(testing.io, .{ .sub_path = "candidate", .data = "candidate" });
    try temporary.dir.writeFile(testing.io, .{ .sub_path = "live-marker", .data = "after snapshot" });
    var env = try fixtureEnv();
    defer env.deinit();
    var app: @import("../app.zig").App = undefined;
    var owner = runner.Runner.init(testing.allocator, testing.io, &app, &env, .{ .home = root, .host = "127.0.0.1", .port = 4100, .origin = null, .trust_proxy = false }, "instance");
    owner.restoration = .{
        .current = try std.fs.path.join(testing.allocator, &.{ root, "current" }),
        .previous = try std.fs.path.join(testing.allocator, &.{ root, "old" }),
        .candidate = try std.fs.path.join(testing.allocator, &.{ root, "candidate" }),
        .parent_identity = try @import("owned_directory.zig").directoryIdentity(testing.io, root),
    };
    try temporary.dir.symLink(testing.io, owner.restoration.?.candidate, "current", .{});
    owner.helper = try @import("../runtimes/process.zig").Process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exec sleep 30" }, .cwd = "/", .env = &env, .inject_terminate_failures = 1 });
    try testing.expectError(error.CleanupUnconfirmed, owner.shutdown());
    try testing.expect(owner.restoration != null);
    const unchanged = try temporary.dir.realPathFileAlloc(testing.io, "current", testing.allocator);
    defer testing.allocator.free(unchanged);
    try testing.expectEqualStrings(owner.restoration.?.candidate, unchanged);
    try owner.shutdown();
    try testing.expect(owner.restoration == null);
    const restored = try temporary.dir.realPathFileAlloc(testing.io, "current", testing.allocator);
    defer testing.allocator.free(restored);
    const expected = try std.fs.path.join(testing.allocator, &.{ root, "old" });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, restored);
    const marker = try temporary.dir.readFileAlloc(testing.io, "live-marker", testing.allocator, .limited(100));
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings("after snapshot", marker);
    try owner.deinit();
}

test "selfupdate runner: resolver infrastructure errors stay operational and branch errors preserve wire meanings" {
    try testing.expectEqual(error.UnknownBranch, runner.resolutionError(error.GitCommandFailed, false));
    try testing.expectEqual(error.BranchMoved, runner.resolutionError(error.GitCommandFailed, true));
    for ([_]anyerror{ error.FileNotFound, error.AccessDenied, error.Timeout, error.InvalidCommit, error.CleanupUnconfirmed, error.Canceled, error.OutOfMemory }) |failure| {
        try testing.expectEqual(failure, runner.resolutionError(failure, false));
        try testing.expectEqual(failure, runner.resolutionError(failure, true));
    }
}

test "selfupdate runner: invalid repository and reference inputs preserve create and approval errors" {
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const absent = try std.fs.path.join(testing.allocator, &.{ root, "absent" });
    defer testing.allocator.free(absent);
    try temporary.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "fixture" });
    const file = try std.fs.path.join(testing.allocator, &.{ root, "file" });
    defer testing.allocator.free(file);
    const nul_repo = try std.mem.concat(testing.allocator, u8, &.{ root, "\x00" });
    defer testing.allocator.free(nul_repo);
    for ([_]bool{ false, true }) |approval| {
        const expected = if (approval) error.BranchMoved else error.UnknownBranch;
        try runner.validateResolutionInput(testing.io, root, "reviewed", approval);
        for ([_][]const u8{ absent, file, nul_repo }) |repo| {
            try testing.expectError(expected, runner.validateResolutionInput(testing.io, repo, "reviewed", approval));
        }
        try testing.expectError(expected, runner.validateResolutionInput(testing.io, root, "reviewed\x00", approval));
    }
}
