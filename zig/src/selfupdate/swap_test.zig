const std = @import("std");
const swap = @import("swap.zig");
const sqlite = @import("../db/sqlite.zig");
const snapshot = @import("snapshot.zig");
const home_lock = @import("../db/lock.zig");
const control_db = @import("control_db.zig");
const update_wire = @import("update_wire.zig");
const testing = std.testing;

fn options() swap.Options {
    return .{ .home = "/trusted/home", .current = "/trusted/home/bin/current", .previous = "/trusted/home/bin/old/harness", .candidate = "/trusted/home/bin/new/harness", .snapshot = "/trusted/home/snapshots/update.db", .request = "update", .commit = "0123456789012345678901234567890123456789", .old_pid = 2147483647, .port = 4100, .version = "0.1.0", .instance_id = "0190a0b0-0000-7000-8000-000000000000", .nonce = "fixture-nonce" };
}

test "selfupdate swap: unqualified activation cannot bypass the write-safe handoff gate" {
    try testing.expectError(error.WriteSafeHandoffRequired, swap.requireWriteSafeHandoff());
}

test "selfupdate swap: strict options refuse unsupported ownership before mutation" {
    var opts = options();
    try swap.validateOptions(opts);
    opts.mode = .embedded;
    try testing.expectError(error.UnsupportedLaunchMode, swap.validateOptions(opts));
    opts.mode = .managed;
    try testing.expectError(error.UnsupportedLaunchMode, swap.validateOptions(opts));
    opts.mode = .standalone;
    opts.snapshot = "/trusted/home/snapshots/../harness.db";
    try testing.expectError(error.InvalidPath, swap.validateOptions(opts));
    opts = options();
    opts.current = "/outside/current";
    try testing.expectError(error.UntrustedPath, swap.validateOptions(opts));
    opts = options();
    opts.old_pid = 0;
    try testing.expectError(error.InvalidSwapOptions, swap.validateOptions(opts));
}

test "selfupdate swap: parser rejects duplicates unknown flags and unsafe typed values" {
    try testing.expectError(error.UnknownArgument, swap.parseArgs(&.{ "--unknown", "x" }));
    try testing.expectError(error.DuplicateArgument, swap.parseArgs(&.{ "--home", "/trusted/home", "--home", "/other" }));
    try testing.expectError(error.InvalidArguments, swap.parseArgs(&.{"--home"}));
    try testing.expectError(error.InvalidArguments, swap.parseArgs(&.{ "--home", "--port" }));
    try testing.expectError(error.MissingArgument, swap.parseArgs(&.{}));
}

test "selfupdate swap: restart environment preserves typed settings and rejects embedded monitor" {
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin:/bin");
    try parent.put("HARNESS_TEST", "1");
    try parent.put("PROVIDER_API_KEY", "secret");
    var opts = options();
    opts.host = "0.0.0.0";
    opts.trust_proxy = true;
    opts.origin = "https://example.test";
    opts.fresh_linux_run = "{\"enabled\":true}";
    var env = try swap.environment(testing.allocator, &parent, opts);
    defer env.deinit();
    try testing.expectEqualStrings("0.0.0.0", env.get("HARNESS_HOST").?);
    try testing.expectEqualStrings("4100", env.get("HARNESS_PORT").?);
    try testing.expectEqualStrings("true", env.get("HARNESS_TRUST_PROXY").?);
    try testing.expectEqualStrings(opts.fresh_linux_run.?, env.get("HARNESS_FRESH_LINUX_RUN").?);
    try testing.expect(env.get("HARNESS_TEST") == null);
    try testing.expect(env.get("PROVIDER_API_KEY") == null);
    try parent.put("HARNESS_EMBEDDED_PARENT_PID", "123");
    try testing.expectError(error.UnsupportedLaunchMode, swap.environment(testing.allocator, &parent, opts));
}

const Fixture = struct {
    temporary: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    opts: swap.Options,

    fn init() !Fixture {
        var temporary = testing.tmpDir(.{});
        errdefer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const gpa = arena.allocator();
        const root = try temporary.dir.realPathFileAlloc(testing.io, ".", gpa);
        try temporary.dir.createDirPath(testing.io, "snapshots");
        try temporary.dir.createDirPath(testing.io, "bin/old");
        try temporary.dir.createDirPath(testing.io, "bin/new");
        var opts = options();
        opts.home = root;
        opts.current = try std.fs.path.join(gpa, &.{ root, "bin/current" });
        opts.previous = try std.fs.path.join(gpa, &.{ root, "bin/old/harness" });
        opts.candidate = try std.fs.path.join(gpa, &.{ root, "bin/new/harness" });
        opts.snapshot = try std.fs.path.join(gpa, &.{ root, "snapshots/update.db" });
        try temporary.dir.writeFile(testing.io, .{ .sub_path = "bin/old/harness", .data = "previous", .flags = .{ .permissions = .fromMode(0o700) } });
        try temporary.dir.writeFile(testing.io, .{ .sub_path = "bin/new/harness", .data = "candidate", .flags = .{ .permissions = .fromMode(0o700) } });
        const live = try std.fs.path.join(gpa, &.{ root, "harness.db" });
        const db = try sqlite.Db.open(gpa, live);
        defer db.close();
        try db.exec("CREATE TABLE fixture(value TEXT); INSERT INTO fixture VALUES('snapshot'); CREATE TABLE update_requests(id TEXT,status TEXT,reason TEXT,swapping_at INTEGER,commit_sha TEXT); INSERT INTO update_requests VALUES('update','swapping',NULL,0,'0123456789012345678901234567890123456789')");
        try snapshot.copy(gpa, testing.io, live, opts.snapshot);
        try db.exec("INSERT INTO fixture VALUES('post-snapshot-marker')");
        return .{ .temporary = temporary, .arena = arena, .opts = opts };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.temporary.cleanup();
    }

    fn rows(self: *Fixture) !i64 {
        const live = try std.fs.path.join(self.arena.allocator(), &.{ self.opts.home, "harness.db" });
        const db = try sqlite.Db.openReadOnly(self.arena.allocator(), live);
        defer db.close();
        const query = try db.prepare("SELECT count(*) FROM fixture");
        defer query.finalize();
        try testing.expect(try query.step());
        return query.int(0);
    }
};

test "selfupdate swap: staged restore holds home ownership and restores consistent snapshot" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try swap.restore(testing.allocator, testing.io, fixture.opts);
    try testing.expectEqual(@as(i64, 1), try fixture.rows());
    try expectIntegrity(&fixture);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "harness.lock", .{}));
}

test "selfupdate swap: caller-held restore retains continuous caller ownership" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var already: home_lock.Held = .{};
    var lock = try home_lock.acquire(testing.io, fixture.temporary.dir, &already);
    defer lock.release();
    fixture.opts.mode = .embedded;
    try testing.expectError(error.UnsupportedLaunchMode, swap.restore(testing.allocator, testing.io, fixture.opts));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try swap.restoreWithHeld(testing.allocator, testing.io, fixture.opts, &lock);
    try testing.expectEqual(@as(i64, 1), try fixture.rows());
    try expectIntegrity(&fixture);
    try testing.expect(!lock.released);
    try lock.assertHeld();
    try testing.expectError(error.AlreadyLocked, home_lock.acquire(testing.io, fixture.temporary.dir, &already));
}

test "selfupdate swap: held restore refuses another home and released ownership" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var other = try Fixture.init();
    defer other.deinit();
    var already: home_lock.Held = .{};
    var lock = try home_lock.acquire(testing.io, fixture.temporary.dir, &already);
    defer lock.release();
    try testing.expectError(error.HomeIdentityMismatch, swap.restoreWithHeld(testing.allocator, testing.io, other.opts, &lock));
    try testing.expectEqual(@as(i64, 2), try other.rows());
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try lock.assertHeld();
    lock.release();
    try testing.expectError(error.LockReleased, swap.restoreWithHeld(testing.allocator, testing.io, fixture.opts, &lock));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
}

test "selfupdate swap: live and unreadable ownership preserve post snapshot marker" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var pid: [32]u8 = undefined;
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "harness.lock", .data = try std.fmt.bufPrint(&pid, "{d}\n", .{std.c.getpid()}) });
    try testing.expectError(error.AlreadyLocked, swap.restore(testing.allocator, testing.io, fixture.opts));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try fixture.temporary.dir.deleteFile(testing.io, "harness.lock");
    try fixture.temporary.dir.symLink(testing.io, "harness.db", "harness.lock", .{});
    try testing.expectError(error.NotRegularFile, swap.restore(testing.allocator, testing.io, fixture.opts));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
}

test "selfupdate swap: atomic current replacement preserves retained previous binary" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "bin/old/harness", .data = "previous", .flags = .{ .permissions = .fromMode(0o700) } });
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "bin/new/harness", .data = "candidate", .flags = .{ .permissions = .fromMode(0o700) } });
    try swap.flipCurrent(testing.allocator, testing.io, fixture.opts.current, fixture.opts.previous);
    try swap.flipCurrent(testing.allocator, testing.io, fixture.opts.current, fixture.opts.candidate);
    var contents: [32]u8 = undefined;
    try testing.expectEqualStrings("candidate", try fixture.temporary.dir.readFile(testing.io, "bin/current", &contents));
    try testing.expectEqualStrings("previous", try fixture.temporary.dir.readFile(testing.io, "bin/old/harness", &contents));
}

fn installServer(fixture: *Fixture, name: []const u8, healthy: bool) !void {
    const script = try std.fmt.allocPrint(fixture.arena.allocator(),
        \\#!/usr/bin/env bun
        \\import assert from 'node:assert/strict';
        \\import {{ writeFileSync, unlinkSync }} from 'node:fs';
        \\import {{ join }} from 'node:path';
        \\assert.deepEqual(process.argv.slice(2), ['serve']);
        \\assert(!('PROVIDER_API_KEY' in process.env) && !('HARNESS_TEST' in process.env));
        \\const lock = join(process.env.HARNESS_HOME, 'harness.lock');
        \\writeFileSync(lock, String(process.pid) + '\n');
        \\const server = Bun.serve({{
        \\  hostname: '127.0.0.1', port: Number(process.env.HARNESS_PORT),
        \\  fetch() {{ return Response.json({{ ok: true, instanceId: '0190a0b0-0000-7000-8000-000000000000', version: '{s}' }}); }}
        \\}});
        \\setTimeout(() => {{ server.stop(true); unlinkSync(lock); process.exit(0); }}, {s});
        \\
    , .{ if (healthy) "0.1.0" else "wrong-version", if (healthy) "700" else "10000" });
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = name, .data = script, .flags = .{ .permissions = .fromMode(0o700) } });
}

fn freePort() !u16 {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{ .reuse_address = true });
    defer listener.deinit(testing.io);
    return listener.socket.address.getPort();
}

fn status(fixture: *Fixture) ![]u8 {
    const path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.opts.home, "harness.db" });
    const db = try sqlite.Db.openReadOnly(testing.allocator, path);
    defer db.close();
    const query = try db.prepare("SELECT status FROM update_requests WHERE id='update'");
    defer query.finalize();
    try testing.expect(try query.step());
    return (try query.textAlloc(testing.allocator, 0)).?;
}

test "selfupdate swap: real harmless candidate serves exact health then supervisor reaps and removes marker" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try installServer(&fixture, "bin/new/harness", true);
    try installServer(&fixture, "bin/old/harness", true);
    fixture.opts.port = try freePort();
    fixture.opts.health_ms = 3000;
    try swap.flipCurrent(testing.allocator, testing.io, fixture.opts.current, fixture.opts.candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", testing.environ.getPosix("PATH") orelse "/usr/bin:/bin");
    var helper = swap.Helper.init(testing.allocator, testing.io, &parent);
    defer helper.cleanup() catch unreachable;
    try testing.expectEqual(swap.Outcome.done, try helper.execute(fixture.opts, false));
    try testing.expect(helper.active == null);
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    const final = try status(&fixture);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings("done", final);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "snapshots/update-swap.pid", .{}));
}

test "selfupdate swap: wrong candidate version is stopped before guarded rollback restarts previous" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try installServer(&fixture, "bin/new/harness", false);
    try installServer(&fixture, "bin/old/harness", true);
    fixture.opts.port = try freePort();
    fixture.opts.health_ms = 3000;
    try swap.flipCurrent(testing.allocator, testing.io, fixture.opts.current, fixture.opts.candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", testing.environ.getPosix("PATH") orelse "/usr/bin:/bin");
    var helper = swap.Helper.init(testing.allocator, testing.io, &parent);
    defer helper.cleanup() catch unreachable;
    try testing.expectEqual(swap.Outcome.rolled_back, try helper.execute(fixture.opts, false));
    try testing.expect(helper.active == null);
    try testing.expectEqual(@as(i64, 1), try fixture.rows());
    const final = try status(&fixture);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings("rolled_back", final);
    const current = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, fixture.opts.current, testing.allocator);
    defer testing.allocator.free(current);
    try testing.expectEqualStrings(fixture.opts.previous, current);
}

test "selfupdate swap: failed cleanup retains process ownership and never permits restore" {
    const process = @import("../runtimes/process.zig");
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    var helper = swap.Helper.init(testing.allocator, testing.io, &parent);
    defer helper.cleanup() catch unreachable;
    helper.active = try process.Process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30" }, .cwd = fixture.opts.home, .env = &parent, .inject_terminate_failures = 1 });
    const owned = helper.active;
    try testing.expectError(error.CleanupUnconfirmed, helper.cleanup());
    try testing.expectEqual(owned, helper.active);
    try testing.expectError(error.CleanupUnconfirmed, helper.execute(fixture.opts, false));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try helper.cleanup();
    try testing.expect(helper.active == null);
}

test "selfupdate swap: matching health from a child without home ownership cannot trigger done or restore" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try installServer(&fixture, "bin/new/harness", true);
    try installServer(&fixture, "bin/old/harness", true);
    const script = try fixture.temporary.dir.readFileAlloc(testing.io, "bin/new/harness", fixture.arena.allocator(), .limited(16384));
    const foreign_pid = try std.mem.replaceOwned(u8, fixture.arena.allocator(), script, "String(process.pid)", "'1'");
    const foreign_lock = try std.mem.replaceOwned(u8, fixture.arena.allocator(), foreign_pid, ", 700);", ", 10000);");
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "bin/new/harness", .data = foreign_lock, .flags = .{ .permissions = .fromMode(0o700) } });
    fixture.opts.port = try freePort();
    fixture.opts.health_ms = 3000;
    try swap.flipCurrent(testing.allocator, testing.io, fixture.opts.current, fixture.opts.candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", testing.environ.getPosix("PATH") orelse "/usr/bin:/bin");
    var helper = swap.Helper.init(testing.allocator, testing.io, &parent);
    defer helper.cleanup() catch unreachable;
    try testing.expectError(error.AlreadyLocked, helper.execute(fixture.opts, false));
    try testing.expect(helper.active == null);
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
}

test "selfupdate swap: old process timeout leaves database and current candidate untouched" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.opts.old_pid = std.c.getpid();
    fixture.opts.old_exit_ms = 20;
    try swap.flipCurrent(testing.allocator, testing.io, fixture.opts.current, fixture.opts.candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    var helper = swap.Helper.init(testing.allocator, testing.io, &parent);
    try testing.expectError(error.OldProcessStillRunning, helper.execute(fixture.opts, false));
    try testing.expect(helper.active == null);
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "snapshots/update-swap.pid", .{}));
}

test "selfupdate swap: changed terminal state or pin prohibits restoring post snapshot writes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.opts.home, "harness.db" });
    const db = try sqlite.Db.openExisting(testing.allocator, path);
    defer db.close();
    try db.exec("UPDATE update_requests SET status='done'");
    try testing.expectError(error.SwapStateChanged, swap.restore(testing.allocator, testing.io, fixture.opts));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try db.exec("UPDATE update_requests SET status='swapping', commit_sha='changed-pin'");
    try testing.expectError(error.SwapStateChanged, swap.restore(testing.allocator, testing.io, fixture.opts));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
}

fn expectIntegrity(fixture: *Fixture) !void {
    const path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.opts.home, "harness.db" });
    const db = try sqlite.Db.openReadOnly(testing.allocator, path);
    defer db.close();
    const query = try db.prepare("PRAGMA integrity_check");
    defer query.finalize();
    try testing.expect(try query.step());
    try testing.expectEqualStrings("ok", (try query.text(0)).?);
}

test "selfupdate swap: busy transactional restore preserves committed WAL marker and database integrity" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.opts.home, "harness.db" });
    const live = try sqlite.Db.openExisting(testing.allocator, path);
    defer live.close();
    try live.exec("PRAGMA wal_autocheckpoint=0");
    const before_main = try fixture.temporary.dir.readFileAlloc(testing.io, "harness.db", fixture.arena.allocator(), .limited(1024 * 1024));
    try live.exec("INSERT INTO fixture VALUES('committed-wal-marker')");
    const wal_main = try fixture.temporary.dir.readFileAlloc(testing.io, "harness.db", fixture.arena.allocator(), .limited(1024 * 1024));
    try testing.expectEqualSlices(u8, before_main, wal_main);
    try testing.expectEqual(@as(i64, 3), try fixture.rows());
    const before_wal = try fixture.temporary.dir.readFileAlloc(testing.io, "harness.db-wal", fixture.arena.allocator(), .limited(1024 * 1024));
    try testing.expect(before_wal.len > 0);
    try live.begin();
    try testing.expectError(error.Busy, swap.restore(testing.allocator, testing.io, fixture.opts));
    const after_wal = try fixture.temporary.dir.readFileAlloc(testing.io, "harness.db-wal", fixture.arena.allocator(), .limited(1024 * 1024));
    try testing.expectEqualSlices(u8, before_wal, after_wal);
    try testing.expectEqual(@as(i64, 3), try fixture.rows());
    try live.rollback();
    try testing.expectEqual(@as(i64, 3), try fixture.rows());
    try expectIntegrity(&fixture);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "harness.lock", .{}));
}

test "selfupdate swap: CLI retained cleanup completes after leader reaped and group disappearance proved" {
    const process = @import("../runtimes/process.zig");
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    var helper = swap.Helper.init(testing.allocator, testing.io, &parent);
    defer helper.cleanup() catch unreachable;
    helper.active = try process.Process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exit 7" }, .cwd = "/", .env = &parent });
    const child = helper.active.?;
    try child.stdout_done.wait(testing.io);
    child.inject_group_confirmation_failure = true;
    try testing.expectError(error.CleanupUnconfirmed, helper.cleanup());
    try testing.expectEqual(child, helper.active.?);
    try testing.expect(child.child.id == null);
    try testing.expect(child.leader_term != null);
    const pgid = child.pgid;
    try helper.waitForCleanup();
    try testing.expect(helper.active == null);
    try testing.expect(!process.groupExists(pgid));
}

fn pinnedFixture() !Fixture {
    var fixture = try Fixture.init();
    errdefer fixture.deinit();
    const arena = fixture.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ fixture.opts.home, "harness.db" });
    const db = try sqlite.Db.openExisting(testing.allocator, path);
    defer db.close();
    try db.exec("DROP TABLE update_requests; CREATE TABLE update_requests (id TEXT PRIMARY KEY, repo TEXT NOT NULL, branch TEXT NOT NULL, commit_sha TEXT NOT NULL, status TEXT NOT NULL, reason TEXT, flagged_paths TEXT NOT NULL DEFAULT '[]', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT NOT NULL DEFAULT '') STRICT; INSERT INTO update_requests VALUES('update','/repo','main','0123456789012345678901234567890123456789','swapping',NULL,'[ \"é\" ]','admin',100,'admin',200,300,'log'); DELETE FROM fixture WHERE value != 'snapshot'");
    try fixture.temporary.dir.deleteFile(testing.io, "snapshots/update.db");
    try snapshot.copy(testing.allocator, testing.io, path, fixture.opts.snapshot);
    try db.exec("INSERT INTO fixture VALUES('candidate-migration-marker')");
    fixture.opts.mode = .embedded;
    return fixture;
}

fn fixturePin(fixture: *Fixture) !update_wire.Pin {
    const arena = fixture.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ fixture.opts.home, "harness.db" });
    const db = try sqlite.Db.openReadOnly(testing.allocator, path);
    defer db.close();
    return control_db.readPin(db, arena, "update");
}

test "selfupdate swap: pinned held restore checks full live ABI and retains exclusion" {
    var fixture = try pinnedFixture();
    defer fixture.deinit();
    const pin = try fixturePin(&fixture);
    var already: home_lock.Held = .{};
    var lock = try home_lock.acquire(testing.io, fixture.temporary.dir, &already);
    defer lock.release();
    try swap.restorePinnedWithHeld(testing.allocator, testing.io, fixture.opts, &lock, pin, 300);
    try testing.expectEqual(@as(i64, 1), try fixture.rows());
    try lock.assertHeld();
    try testing.expectError(error.AlreadyLocked, home_lock.acquire(testing.io, fixture.temporary.dir, &already));
    const path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.opts.home, "harness.db" });
    const db = try sqlite.Db.openReadOnly(testing.allocator, path);
    defer db.close();
    try control_db.requirePin(db, testing.allocator, pin, "swapping", 300);
    try expectIntegrity(&fixture);
}

test "selfupdate swap: valid snapshot cannot authorize changed missing or retimed live pin" {
    inline for (.{
        "UPDATE update_requests SET repo = '/changed'",
        "UPDATE update_requests SET branch = 'changed'",
        "UPDATE update_requests SET created_by = 'changed'",
        "UPDATE update_requests SET flagged_paths = '[\"é\"]'",
        "UPDATE update_requests SET decided_at = 201",
        "UPDATE update_requests SET swapping_at = 301",
        "DELETE FROM update_requests",
    }) |mutation| {
        var fixture = try pinnedFixture();
        defer fixture.deinit();
        const pin = try fixturePin(&fixture);
        const path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.opts.home, "harness.db" });
        {
            const db = try sqlite.Db.openExisting(testing.allocator, path);
            defer db.close();
            try db.exec(mutation);
        }
        var already: home_lock.Held = .{};
        var lock = try home_lock.acquire(testing.io, fixture.temporary.dir, &already);
        defer lock.release();
        try testing.expectError(error.PinChanged, swap.restorePinnedWithHeld(testing.allocator, testing.io, fixture.opts, &lock, pin, 300));
        try testing.expectEqual(@as(i64, 2), try fixture.rows());
        try lock.assertHeld();
    }
}

test "selfupdate swap: changed snapshot pin or live ABI refuses replacement" {
    inline for (.{ true, false }) |change_snapshot| {
        var fixture = try pinnedFixture();
        defer fixture.deinit();
        const pin = try fixturePin(&fixture);
        const live = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.opts.home, "harness.db" });
        {
            const db = try sqlite.Db.openExisting(testing.allocator, if (change_snapshot) fixture.opts.snapshot else live);
            defer db.close();
            if (change_snapshot) {
                try db.exec("UPDATE update_requests SET decided_by = 'different'");
            } else {
                try db.exec("CREATE TRIGGER incompatible AFTER UPDATE ON update_requests BEGIN UPDATE update_requests SET log = 'changed'; END");
            }
        }
        var already: home_lock.Held = .{};
        var lock = try home_lock.acquire(testing.io, fixture.temporary.dir, &already);
        defer lock.release();
        if (change_snapshot) {
            try testing.expectError(error.PinChanged, swap.restorePinnedWithHeld(testing.allocator, testing.io, fixture.opts, &lock, pin, 300));
        } else {
            try testing.expectError(error.ControlRowsChanged, swap.restorePinnedWithHeld(testing.allocator, testing.io, fixture.opts, &lock, pin, 300));
        }
        try testing.expectEqual(@as(i64, 2), try fixture.rows());
        try lock.assertHeld();
    }
}

test "selfupdate swap: pinned held restore refuses another home released lock or contradictory options" {
    var fixture = try pinnedFixture();
    defer fixture.deinit();
    const pin = try fixturePin(&fixture);
    var other = try pinnedFixture();
    defer other.deinit();
    var already: home_lock.Held = .{};
    var lock = try home_lock.acquire(testing.io, fixture.temporary.dir, &already);
    defer lock.release();
    try testing.expectError(error.HomeIdentityMismatch, swap.restorePinnedWithHeld(testing.allocator, testing.io, other.opts, &lock, pin, 300));
    var conflicting = fixture.opts;
    conflicting.commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try testing.expectError(error.PinChanged, swap.restorePinnedWithHeld(testing.allocator, testing.io, conflicting, &lock, pin, 300));
    lock.release();
    try testing.expectError(error.LockReleased, swap.restorePinnedWithHeld(testing.allocator, testing.io, fixture.opts, &lock, pin, 300));
    try testing.expectEqual(@as(i64, 2), try fixture.rows());
    try testing.expectEqual(@as(i64, 2), try other.rows());
}
