const std = @import("std");
const snapshot = @import("snapshot.zig");
const sqlite = @import("../db/sqlite.zig");
const directory_owner = @import("owned_directory.zig");
const testing = std.testing;

const Fixture = struct {
    temporary: testing.TmpDir,
    root: [:0]u8,
    source: []u8,
    db: sqlite.Db,

    fn init() !Fixture {
        var temporary = testing.tmpDir(.{});
        errdefer temporary.cleanup();
        const root = try temporary.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(root);
        const source = try std.fs.path.join(testing.allocator, &.{ root, "live.db" });
        errdefer testing.allocator.free(source);
        const db = try sqlite.Db.open(testing.allocator, source);
        errdefer db.close();
        try db.exec("CREATE TABLE fixture (value TEXT); INSERT INTO fixture VALUES ('committed'); CREATE TABLE notifications (command TEXT); INSERT INTO notifications VALUES ('must not run'); CREATE TABLE processes (pid INTEGER); INSERT INTO processes VALUES (999999)");
        return .{ .temporary = temporary, .root = root, .source = source, .db = db };
    }

    fn deinit(self: *Fixture) void {
        self.db.close();
        testing.allocator.free(self.source);
        testing.allocator.free(self.root);
        self.temporary.cleanup();
    }

    fn executable(self: *Fixture, script: []const u8) ![]u8 {
        try self.temporary.dir.writeFile(testing.io, .{ .sub_path = "candidate", .data = script, .flags = .{ .permissions = .fromMode(0o700) } });
        return std.fs.path.join(testing.allocator, &.{ self.root, "candidate" });
    }
};

test "selfupdate snapshot: separate connection includes committed WAL and excludes uncommitted changes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const destination = try std.fs.path.join(testing.allocator, &.{ fixture.root, "snapshot's.db" });
    defer testing.allocator.free(destination);
    try fixture.db.begin();
    try fixture.db.exec("INSERT INTO fixture VALUES ('uncommitted')");
    try snapshot.copy(testing.allocator, testing.io, fixture.source, destination);
    try fixture.db.rollback();
    try fixture.db.exec("INSERT INTO fixture VALUES ('post-snapshot')");
    const copied = try sqlite.Db.openReadOnly(testing.allocator, destination);
    defer copied.close();
    const count = try copied.prepare("SELECT count(*) FROM fixture");
    defer count.finalize();
    try testing.expect(try count.step());
    try testing.expectEqual(@as(i64, 1), count.int(0));
    const integrity = try copied.prepare("PRAGMA integrity_check");
    defer integrity.finalize();
    try testing.expect(try integrity.step());
    try testing.expectEqualStrings("ok", (try integrity.text(0)).?);
    const stat = try std.Io.Dir.cwd().statFile(testing.io, destination, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    try testing.expectError(error.PathAlreadyExists, snapshot.copy(testing.allocator, testing.io, fixture.source, destination));
    try testing.expectError(error.Open, snapshot.copy(testing.allocator, testing.io, "/missing-harness-source.db", destination));
}

test "selfupdate snapshot: scratch child receives isolated home and scrubbed environment" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const candidate = try fixture.executable("#!/bin/sh\nset -eu\ntest \"$1\" = selfupdate-verify\ntest \"$2\" = --home\ntest \"$3\" = \"$HOME\"\ntest \"$PWD\" = \"$HOME\"\ntest \"$HARNESS_HOME\" = \"$HOME\"\ntest \"$TMPDIR\" = \"$HOME\"\ntest -f \"$HOME/harness.db\"\ntest -z \"${PROVIDER_API_KEY-}${HARNESS_EMBEDDED_PARENT_PID-}${GIT_DIR-}\"\ntest ! -e \"$HOME/processes\"\n");
    defer testing.allocator.free(candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin:/bin");
    try parent.put("HOME", "/live-home");
    try parent.put("PROVIDER_API_KEY", "secret");
    try parent.put("HARNESS_EMBEDDED_PARENT_PID", "123");
    try parent.put("GIT_DIR", "/foreign");
    var verifier = snapshot.Verifier.init(testing.allocator, testing.io, &parent);
    try verifier.verify(.{ .candidate = candidate, .source_db = fixture.source, .scratch_parent = fixture.root });
    try testing.expect(!verifier.hasPending());
}

test "selfupdate snapshot: timeout and failed health reap candidate before scratch removal" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin:/bin");
    var verifier = snapshot.Verifier.init(testing.allocator, testing.io, &parent);
    const sleeping = try fixture.executable("#!/bin/sh\nsleep 30 &\nwait\n");
    defer testing.allocator.free(sleeping);
    try testing.expectError(error.Timeout, verifier.verify(.{ .candidate = sleeping, .source_db = fixture.source, .scratch_parent = fixture.root, .timeout_ms = 25 }));
    try testing.expect(!verifier.hasPending());
    try testing.expectEqual(error.Timeout, verifier.failure.cause.?);
    try testing.expect(verifier.failure.code == null);
    const failing = try fixture.executable("#!/bin/sh\nprintf 'checking copied schema\\n'\nprintf 'migration 058 failed: missing fixture table\\n' >&2\nexit 9\n");
    defer testing.allocator.free(failing);
    try testing.expectError(error.CandidateVerificationFailed, verifier.verify(.{ .candidate = failing, .source_db = fixture.source, .scratch_parent = fixture.root }));
    try testing.expect(!verifier.hasPending());
    try testing.expectEqual(@as(?i32, 9), verifier.failure.code);
    try testing.expectEqual(error.CandidateVerificationFailed, verifier.failure.cause.?);
    try testing.expectEqualStrings("checking copied schema\n", verifier.failure.stdoutText());
    try testing.expectEqualStrings("migration 058 failed: missing fixture table\n", verifier.failure.stderrText());
    const retained = try std.fs.path.join(testing.allocator, &.{ fixture.root, "retained-scratch" });
    try std.Io.Dir.cwd().createDir(testing.io, retained, .fromMode(0o700));
    verifier.scratch_home = retained;
    verifier.owner = try directory_owner.openOwned(testing.allocator, testing.io, retained);
    verifier.pending = .{ .cause = error.Timeout, .cleanup_error = error.GroupStateFailed };
    try testing.expectError(error.CleanupUnconfirmed, verifier.cleanup());
    try testing.expect(verifier.hasPending());
    try std.Io.Dir.cwd().access(testing.io, retained, .{});
    try testing.expectError(error.CleanupUnconfirmed, verifier.verify(.{ .candidate = failing, .source_db = fixture.source, .scratch_parent = fixture.root }));
    try testing.expectEqual(@as(?i32, 9), verifier.failure.code);
    try testing.expectEqual(error.CandidateVerificationFailed, verifier.failure.cause.?);
    try testing.expectEqualStrings("migration 058 failed: missing fixture table\n", verifier.failure.stderrText());
    verifier.pending = null;
    try verifier.cleanup();
    try testing.expect(!verifier.hasPending());
}

test "selfupdate snapshot: cancellation cleans owned scratch" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const candidate = try fixture.executable("#!/bin/sh\nsleep 30\n");
    defer testing.allocator.free(candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin:/bin");
    var verifier = snapshot.Verifier.init(testing.allocator, testing.io, &parent);
    var abort: std.Io.Event = .unset;
    abort.set(testing.io);
    try testing.expectError(error.Canceled, verifier.verify(.{ .candidate = candidate, .source_db = fixture.source, .scratch_parent = fixture.root, .abort = &abort }));
    try testing.expectEqual(error.Canceled, verifier.failure.cause.?);
    try testing.expect(verifier.failure.code == null);
    try testing.expect(!verifier.hasPending());
}

test "selfupdate snapshot: replaced scratch path preserves foreign content and retained owner" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    var verifier = snapshot.Verifier.init(testing.allocator, testing.io, &parent);
    const home = try std.fs.path.join(testing.allocator, &.{ fixture.root, "owned" });
    try fixture.temporary.dir.createDir(testing.io, "owned", .fromMode(0o700));
    verifier.scratch_home = home;
    verifier.owner = try directory_owner.openOwned(testing.allocator, testing.io, home);
    try fixture.temporary.dir.rename("owned", fixture.temporary.dir, "relocated", testing.io);
    try fixture.temporary.dir.createDir(testing.io, "owned", .fromMode(0o700));
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "owned/foreign", .data = "preserve" });
    try testing.expectError(error.WorktreeIdentityChanged, verifier.cleanup());
    try testing.expect(verifier.hasPending());
    const marker = try fixture.temporary.dir.readFileAlloc(testing.io, "owned/foreign", testing.allocator, .limited(100));
    defer testing.allocator.free(marker);
    try testing.expectEqualStrings("preserve", marker);
    try fixture.temporary.dir.rename("owned", fixture.temporary.dir, "foreign", testing.io);
    try fixture.temporary.dir.rename("relocated", fixture.temporary.dir, "owned", testing.io);
    try verifier.cleanup();
    try testing.expect(!verifier.hasPending());
    try fixture.temporary.dir.access(testing.io, "foreign/foreign", .{});
}

test "selfupdate snapshot: child diagnostics retain bounded output without allocations" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const candidate = try fixture.executable("#!/bin/sh\ni=0\nwhile test $i -lt 5000; do printf x; printf y >&2; i=$((i + 1)); done\nexit 23\n");
    defer testing.allocator.free(candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    var verifier = snapshot.Verifier.init(testing.allocator, testing.io, &parent);
    try testing.expectError(error.CandidateVerificationFailed, verifier.verify(.{ .candidate = candidate, .source_db = fixture.source, .scratch_parent = fixture.root }));
    try testing.expectEqual(@as(?i32, 23), verifier.failure.code);
    try testing.expect(verifier.failure.stdout_truncated);
    try testing.expect(verifier.failure.stderr_truncated);
    try testing.expectEqual(@as(usize, 2048), verifier.failure.stdoutText().len);
    try testing.expectEqual(@as(usize, 4096), verifier.failure.stderrText().len);
    for (verifier.failure.stdoutText()) |byte| try testing.expectEqual(@as(u8, 'x'), byte);
    for (verifier.failure.stderrText()) |byte| try testing.expectEqual(@as(u8, 'y'), byte);
}

test "selfupdate snapshot: cleanup failure preserves primary child diagnostics" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const candidate = try fixture.executable("#!/bin/sh\nset -eu\n/bin/mv \"$HOME\" \"$HOME-relocated\"\n/bin/mkdir \"$HOME\"\nprintf 'preserve' > \"$HOME/foreign\"\nprintf 'copied schema is invalid\\n' >&2\nexit 31\n");
    defer testing.allocator.free(candidate);
    var parent = std.process.Environ.Map.init(testing.allocator);
    defer parent.deinit();
    var verifier = snapshot.Verifier.init(testing.allocator, testing.io, &parent);
    try testing.expectError(error.CleanupUnconfirmed, verifier.verify(.{ .candidate = candidate, .source_db = fixture.source, .scratch_parent = fixture.root }));
    try testing.expectEqual(@as(?i32, 31), verifier.failure.code);
    try testing.expectEqual(error.CandidateVerificationFailed, verifier.failure.cause.?);
    try testing.expectEqualStrings("copied schema is invalid\n", verifier.failure.stderrText());
    try testing.expect(verifier.hasPending());
    const home = verifier.scratch_home.?;
    const relocated = try std.fmt.allocPrint(testing.allocator, "{s}-relocated", .{home});
    defer testing.allocator.free(relocated);
    const foreign = try std.fmt.allocPrint(testing.allocator, "{s}-foreign", .{home});
    defer testing.allocator.free(foreign);
    try std.Io.Dir.cwd().rename(home, .cwd(), foreign, testing.io);
    try std.Io.Dir.cwd().rename(relocated, .cwd(), home, testing.io);
    try verifier.cleanup();
    try testing.expect(!verifier.hasPending());
    try testing.expectEqual(@as(?i32, 31), verifier.failure.code);
    try testing.expectEqualStrings("copied schema is invalid\n", verifier.failure.stderrText());
}
