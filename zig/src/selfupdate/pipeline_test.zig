const std = @import("std");
const pipeline_mod = @import("pipeline.zig");
const Pipeline = pipeline_mod.Pipeline;
const App = @import("../app.zig").App;
const State = @import("../app.zig").State;
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const requests = @import("requests.zig");
const proc = @import("proc.zig");
const git_mod = @import("git.zig");
const testing = std.testing;
const io = testing.io;

const schema =
    "CREATE TABLE update_requests (id TEXT PRIMARY KEY, repo TEXT NOT NULL, branch TEXT NOT NULL, commit_sha TEXT NOT NULL, status TEXT NOT NULL, reason TEXT, flagged_paths TEXT NOT NULL DEFAULT '[]', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT NOT NULL DEFAULT '') STRICT;" ++
    "CREATE TABLE users (id TEXT PRIMARY KEY, instance_admin INTEGER); INSERT INTO users VALUES ('admin',1);" ++
    "CREATE TABLE sessions (id TEXT PRIMARY KEY,user_id TEXT,method TEXT,revoked_at INTEGER,expires_at INTEGER); INSERT INTO sessions VALUES ('session','admin','passkey',NULL,9223372036854775807);" ++
    "CREATE TABLE mobile_devices (session_id TEXT,user_id TEXT); CREATE TABLE marker (value TEXT); INSERT INTO marker VALUES ('live');";

pub const Fixture = struct {
    temporary: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    repo: []const u8,
    source_db: []const u8,
    base: []const u8,
    pin: []const u8,
    env: std.process.Environ.Map,
    db: sqlite.Db,
    app: App,

    pub fn init(path: []const u8) !Fixture {
        var temporary = testing.tmpDir(.{});
        errdefer temporary.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const root = try temporary.dir.realPathFileAlloc(io, ".", arena);
        const repo = try std.fs.path.join(arena, &.{ root, "repo" });
        for ([_][]const u8{ "repo/code", "repo/ui", "repo/zig", "tools", "versions", "scratch", "work" }) |directory| try temporary.dir.createDirPath(io, directory);
        for ([_][]const u8{ "code/keep", "ui/keep", "zig/keep" }) |file| try temporary.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ "repo", file }), .data = "tracked" });
        try temporary.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = "node_modules/\ndist/\n" });
        var env = std.process.Environ.Map.init(testing.allocator);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        var runner = proc.Runner.init(testing.allocator, io, &env);
        const git: git_mod.Git = .{ .runner = &runner, .allocator = arena };
        try command(&runner, arena, root, &.{ "/usr/bin/git", "init", "--quiet", "--initial-branch=main", repo });
        try commit(&runner, arena, repo);
        const base = try git.headSha(repo);
        const change = try std.fs.path.join(arena, &.{ "repo", path });
        if (std.fs.path.dirname(change)) |parent| try temporary.dir.createDirPath(io, parent);
        try temporary.dir.writeFile(io, .{ .sub_path = change, .data = "candidate" });
        try commit(&runner, arena, repo);
        const pin = try git.headSha(repo);
        const bun = try std.fmt.allocPrint(arena,
            \\#!/bin/sh
            \\set -eu
            \\printf 'bun:%s\n' "$*" >> '{s}/commands'
            \\if [ -f '{s}/fail-build' ]; then echo fixture-build-failure >&2; exit 23; fi
            \\if [ "$(basename "$PWD")" = code ]; then mkdir -p node_modules/package; printf adapter > node_modules/package/adapter; else mkdir -p dist; printf UI > dist/index.html; fi
            \\
        , .{ root, root });
        try executable(temporary.dir, "tools/bun", bun);
        const zig = try std.fmt.allocPrint(arena,
            \\#!/bin/sh
            \\set -eu
            \\printf 'zig:%s\n' "$*" >> '{s}/commands'
            \\previous=''
            \\prefix=''
            \\for arg in "$@"; do if [ "$previous" = --prefix ]; then prefix="$arg"; fi; previous="$arg"; done
            \\if [ -n "$prefix" ]; then mkdir -p "$prefix/bin"; for name in harness harness-hook harness-mcp-stdio; do cp '{s}/candidate' "$prefix/bin/$name"; done; fi
            \\
        , .{ root, root });
        try executable(temporary.dir, "tools/zig", zig);
        const candidate = try std.fmt.allocPrint(arena,
            \\#!/bin/sh
            \\set -eu
            \\if [ "$1" = version ]; then printf '%s\n' '{{"backend":"zig","version":"fixture","commit":"{s}","freshLinuxRuns":true}}'; exit; fi
            \\test "$1" = selfupdate-verify
            \\test "$2" = --home
            \\test "$3" = "$HOME"
            \\test "$PWD" = "$HOME"
            \\test -f "$HOME/harness.db"
            \\printf scratch > "$HOME/verified"
            \\
        , .{pin});
        try executable(temporary.dir, "candidate", candidate);
        const source_db = try std.fs.path.join(arena, &.{ root, "live.db" });
        const db = try sqlite.Db.open(testing.allocator, source_db);
        errdefer db.close();
        try db.exec(schema);
        _ = try requests.createRequest(db, arena, .{ .id = "update", .repo = repo, .branch = "main", .commitSha = pin, .createdBy = "admin", .now = 1 });
        return .{ .temporary = temporary, .arena_state = arena_state, .root = root, .repo = repo, .source_db = source_db, .base = base, .pin = pin, .env = env, .db = db, .app = App.init(testing.allocator, io) };
    }

    fn attach(db: sqlite.Db, state: *State) void {
        state.db = db.handle;
    }

    pub fn create(self: *Fixture, running: ?[]const u8) !*Pipeline {
        self.app.withLock(self.db, attach);
        const arena = self.arena_state.allocator();
        return Pipeline.create(testing.allocator, io, &self.app, &self.env, .{
            .actor = .{ .user_id = "admin", .session_id = "session", .method = "passkey" },
            .running_commit = running,
            .source_db = self.source_db,
            .worktree_path = try std.fs.path.join(arena, &.{ self.root, "work/tree" }),
            .version_directory = try std.fs.path.join(arena, &.{ self.root, "versions/candidate" }),
            .scratch_parent = try std.fs.path.join(arena, &.{ self.root, "scratch" }),
            .fresh_linux_runs = true,
            .bun = try std.fs.path.join(arena, &.{ self.root, "tools/bun" }),
            .zig = try std.fs.path.join(arena, &.{ self.root, "tools/zig" }),
        });
    }

    fn sql(self: *Fixture, statement: []const u8) !void {
        try codes.run(&self.app, statement, execute);
    }

    fn execute(db: sqlite.Db, statement: []const u8) !void {
        try codes.execute(db, statement, &.{});
    }

    fn row(self: *Fixture) !requests.Update {
        return (try codes.run(&self.app, self.arena_state.allocator(), read)).?;
    }

    fn read(db: sqlite.Db, arena: std.mem.Allocator) !?requests.Update {
        return requests.getRequest(db, arena, "update");
    }

    fn liveMarker(db: sqlite.Db, _: void) anyerror!bool {
        const marker = try db.prepare("SELECT value FROM marker");
        defer marker.finalize();
        if (!try marker.step()) return false;
        return std.mem.eql(u8, (try marker.text(0)).?, "live");
    }

    pub fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.db.close();
        self.env.deinit();
        self.arena_state.deinit();
        self.temporary.cleanup();
    }
};

fn command(runner: *proc.Runner, arena: std.mem.Allocator, cwd: []const u8, argv: []const []const u8) !void {
    const captured = try runner.run(arena, .{ .argv = argv, .cwd = cwd });
    try testing.expectEqual(@as(i32, 0), captured.code);
}

fn commit(runner: *proc.Runner, arena: std.mem.Allocator, repo: []const u8) !void {
    try command(runner, arena, repo, &.{ "/usr/bin/git", "add", "." });
    try command(runner, arena, repo, &.{ "/usr/bin/git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--quiet", "-m", "fixture" });
}

fn executable(directory: std.Io.Dir, path: []const u8, script: []const u8) !void {
    try directory.writeFile(io, .{ .sub_path = path, .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
}

fn dispose(pipeline: *Pipeline) !void {
    try pipeline.cleanup(.discard_bundle);
    try pipeline.destroy();
}

test "selfupdate pipeline: embedded mailbox outlives the joined serving runner" {
    const request_run = @import("request_run.zig");
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const prepared = try fixture.create(fixture.base);
    var disposed = false;
    defer if (!disposed) dispose(prepared) catch @panic("pipeline cleanup failed");
    try testing.expect(try prepared.prepare("update") == .prepared);
    const executable_path = try fixture.arena_state.allocator().dupe(u8, prepared.bundle.?.executable);
    var mailbox: request_run.Mailbox = .{};
    var runner = request_run.Runner.init(testing.allocator, io, &fixture.app, &fixture.env, .{ .home = fixture.root, .host = "127.0.0.1", .port = 4100, .origin = null, .trust_proxy = false }, "instance");
    runner.embedded_updates = &mailbox;
    runner.retained = prepared;
    var published: std.Io.Event = .unset;
    var joined: std.atomic.Value(bool) = .init(false);
    const Producer = struct {
        fn run(owner: *request_run.Runner, ready: *std.Io.Event, finished: *std.atomic.Value(bool)) void {
            defer finished.store(true, .release);
            owner.handoffPrepared() catch @panic("handoff failed");
            ready.set(io);
            io.sleep(.fromSeconds(30), .awake) catch |err| switch (err) {
                error.Canceled => return,
            };
            @panic("producer was not joined");
        }
    };
    try runner.jobs.concurrent(io, Producer.run, .{ &runner, &published, &joined });
    defer runner.jobs.cancel(io);
    try published.wait(io);
    try testing.expect(runner.retained == null);
    try testing.expect(mailbox.busy(io));
    try testing.expectError(error.UpdateInProgress, runner.queue(prepared.options.actor, "another", 4100));
    try runner.shutdown();
    try runner.deinit();
    try testing.expect(joined.load(.acquire));
    const claimed = mailbox.take(io) orelse return error.MissingPreparedOwner;
    try testing.expect(claimed == prepared);
    try testing.expect(mailbox.take(io) == null);
    try testing.expectError(error.CleanupRequired, mailbox.complete(io, claimed));
    try testing.expect(mailbox.busy(io));
    try testing.expectEqualStrings("verifying", (try fixture.row()).status);
    try claimed.validatePrepared();
    try claimed.beginSwap();
    try testing.expectEqualStrings("swapping", (try fixture.row()).status);
    try testing.expect(try codes.run(&fixture.app, {}, Fixture.liveMarker));
    try claimed.cleanup(.keep_bundle);
    try mailbox.complete(io, claimed);
    disposed = true;
    try testing.expect(!mailbox.busy(io));
    try testing.expect(mailbox.take(io) == null);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "work/tree", .{}));
    _ = try std.Io.Dir.cwd().statFile(io, executable_path, .{});
}

test "selfupdate pipeline: embedded mailbox rejects unprepared and stopped runner ownership" {
    const request_run = @import("request_run.zig");
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const owner = try fixture.create(fixture.base);
    var mailbox: request_run.Mailbox = .{};
    var runner = request_run.Runner.init(testing.allocator, io, &fixture.app, &fixture.env, .{ .home = fixture.root, .host = "127.0.0.1", .port = 4100, .origin = null, .trust_proxy = false }, "instance");
    runner.embedded_updates = &mailbox;
    runner.retained = owner;
    try testing.expectError(error.NotPrepared, runner.handoffPrepared());
    try testing.expect(runner.retained == owner);
    try testing.expect(!mailbox.busy(io));
    try runner.shutdown();
    try testing.expectError(error.Canceled, runner.handoffPrepared());
    try testing.expect(runner.retained == null);
    try runner.deinit();
}

test "selfupdate pipeline: unknown and guarded commits await approval before branch commands" {
    for ([_]bool{ true, false }) |unknown| {
        var fixture = try Fixture.init("zig/src/auth/guard.zig");
        defer fixture.deinit();
        const pipeline = try fixture.create(if (unknown) null else fixture.base);
        defer dispose(pipeline) catch @panic("pipeline cleanup failed");
        try testing.expect(try pipeline.prepare("update") == .awaiting_approval);
        const request = try fixture.row();
        try testing.expectEqualStrings("awaiting_approval", request.status);
        try testing.expectEqual(@as(usize, 1), request.flaggedPaths.len);
        try testing.expectEqualStrings(if (unknown) pipeline_mod.unknown_base else "zig/src/auth/guard.zig", request.flaggedPaths[0]);
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "commands", .{}));
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "work/tree", .{}));
        try testing.expect(pipeline.tree == null and pipeline.bundle == null);
    }
}

test "selfupdate pipeline: prepared bundle retains artifacts without changing live current or database" {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    var disposed = false;
    defer if (!disposed) dispose(pipeline) catch @panic("pipeline cleanup failed");
    const outcome = try pipeline.prepare("update");
    try testing.expect(outcome == .prepared);
    try testing.expectEqualStrings(fixture.pin, outcome.prepared.request.commitSha);
    try pipeline.validatePrepared();
    try testing.expectEqualStrings("verifying", (try fixture.row()).status);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "bin/current", .{}));
    try testing.expect(try codes.run(&fixture.app, {}, Fixture.liveMarker));
    const executable_path = try fixture.arena_state.allocator().dupe(u8, outcome.prepared.bundle.executable);
    try pipeline.cleanup(.keep_bundle);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "work/tree", .{}));
    _ = try std.Io.Dir.cwd().statFile(io, executable_path, .{});
    try pipeline.destroy();
    disposed = true;
    _ = try std.Io.Dir.cwd().statFile(io, executable_path, .{});
}

test "selfupdate pipeline: swap claim preserves final validation through the late snapshot" {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    defer dispose(pipeline) catch @panic("pipeline cleanup failed");
    try testing.expect(try pipeline.prepare("update") == .prepared);
    try pipeline.beginSwap();
    try testing.expectEqualStrings("swapping", (try fixture.row()).status);
    try pipeline.validatePrepared();
    try testing.expectError(error.SwapAlreadyStarted, pipeline.beginSwap());
    try fixture.sql("UPDATE update_requests SET commit_sha='bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' WHERE id='update'");
    try testing.expectError(error.RequestPinChanged, pipeline.validatePrepared());
}

test "selfupdate pipeline: final validation rejects stored pin approval state HEAD dirty and guard changes" {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    defer dispose(pipeline) catch @panic("pipeline cleanup failed");
    _ = try pipeline.prepare("update");
    try fixture.sql("UPDATE update_requests SET commit_sha = '0000000000000000000000000000000000000000'");
    try testing.expectError(error.RequestPinChanged, pipeline.validatePrepared());
    const reset_pin = try std.fmt.allocPrint(fixture.arena_state.allocator(), "UPDATE update_requests SET commit_sha = '{s}', decided_by = 'other', decided_at = 1", .{fixture.pin});
    try fixture.sql(reset_pin);
    try testing.expectError(error.ApprovalChanged, pipeline.validatePrepared());
    try fixture.sql("UPDATE update_requests SET decided_by = NULL, decided_at = NULL, status = 'denied'");
    try testing.expectError(error.RequestStateChanged, pipeline.validatePrepared());
    try fixture.sql("UPDATE update_requests SET status = 'verifying'");
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "work/tree/untracked", .data = "dirty" });
    try testing.expectError(error.DirtyWorktree, pipeline.validatePrepared());
    try fixture.temporary.dir.deleteFile(io, "work/tree/untracked");
    var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
    try command(&runner, fixture.arena_state.allocator(), pipeline.tree.?.path, &.{ "/usr/bin/git", "checkout", "--quiet", "--detach", fixture.base });
    try testing.expectError(error.WorktreeCommitChanged, pipeline.validatePrepared());
    try command(&runner, fixture.arena_state.allocator(), pipeline.tree.?.path, &.{ "/usr/bin/git", "checkout", "--quiet", "--detach", fixture.pin });
    pipeline.options.running_commit = null;
    try testing.expectError(error.GuardApprovalRequired, pipeline.validatePrepared());
    pipeline.options.running_commit = fixture.base;
    try fixture.sql("UPDATE sessions SET revoked_at = 1");
    try testing.expectError(error.Unauthorized, pipeline.validatePrepared());
}

test "selfupdate pipeline: approved unknown base prepares but moved approved branch never runs code" {
    for ([_]bool{ false, true }) |moved| {
        var fixture = try Fixture.init("zig/src/auth/guard.zig");
        defer fixture.deinit();
        const pipeline = try fixture.create(null);
        defer dispose(pipeline) catch @panic("pipeline cleanup failed");
        try fixture.sql("UPDATE update_requests SET decided_by = 'admin', decided_at = 1");
        if (moved) {
            var runner = proc.Runner.init(testing.allocator, io, &fixture.env);
            try command(&runner, fixture.arena_state.allocator(), fixture.repo, &.{ "/usr/bin/git", "update-ref", "refs/heads/main", fixture.base });
            try testing.expectError(error.BranchMoved, pipeline.prepare("update"));
            try testing.expectEqualStrings("failed", (try fixture.row()).status);
            try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "commands", .{}));
        } else {
            try testing.expect(try pipeline.prepare("update") == .prepared);
            try pipeline.validatePrepared();
        }
    }
}

test "selfupdate pipeline: build and cancellation failures persist reason and bounded diagnostics" {
    for ([_]bool{ false, true }) |canceled| {
        var fixture = try Fixture.init("ui/src/ordinary.tsx");
        defer fixture.deinit();
        const pipeline = try fixture.create(fixture.base);
        defer dispose(pipeline) catch @panic("pipeline cleanup failed");
        var abort: std.Io.Event = .unset;
        if (canceled) {
            abort.set(io);
            pipeline.git.abort = &abort;
            pipeline.builder.abort = &abort;
        } else try fixture.temporary.dir.writeFile(io, .{ .sub_path = "fail-build", .data = "fail" });
        if (canceled) try testing.expectError(error.Canceled, pipeline.prepare("update")) else try testing.expectError(error.BuildCommandFailed, pipeline.prepare("update"));
        const request = try fixture.row();
        try testing.expectEqualStrings("failed", request.status);
        try testing.expectEqualStrings(if (canceled) "Canceled" else "BuildCommandFailed", request.reason.?);
        if (!canceled) try testing.expect(std.mem.find(u8, request.log, "fixture-build-failure") != null);
    }
}

test "selfupdate pipeline: silent build failure records the step and exit code" {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    defer dispose(pipeline) catch @panic("pipeline cleanup failed");
    try executable(fixture.temporary.dir, "tools/zig", "#!/bin/sh\nif [ \"$1\" = build ]; then exit 23; fi\n");
    try testing.expectError(error.BuildCommandFailed, pipeline.prepare("update"));
    const request = try fixture.row();
    try testing.expectEqualStrings("BuildCommandFailed", request.reason.?);
    try testing.expect(std.mem.find(u8, request.log, "test native exited with code 23") != null);
}

test "selfupdate pipeline: cleanup failure retains worktree bundle and process owners for retry" {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    defer dispose(pipeline) catch @panic("pipeline cleanup failed");
    _ = try pipeline.prepare("update");
    pipeline.runner.pending = .{ .cause = error.FixturePending, .cleanup_error = error.FixtureCleanupFailure };
    try testing.expectError(error.CleanupUnconfirmed, pipeline.cleanup(.discard_bundle));
    try testing.expectError(error.CleanupRequired, pipeline.destroy());
    try testing.expect(pipeline.runner.pending != null);
    try testing.expect(!pipeline.cleaned);
    _ = try fixture.temporary.dir.statFile(io, "work/tree", .{});
    _ = try fixture.temporary.dir.statFile(io, "versions/candidate", .{});
    pipeline.runner.pending = null;
    pipeline.verifier.pending = .{ .cause = error.FixturePending, .cleanup_error = error.FixtureCleanupFailure };
    try testing.expectError(error.CleanupUnconfirmed, pipeline.cleanup(.discard_bundle));
    _ = try fixture.temporary.dir.statFile(io, "work/tree", .{});
    pipeline.verifier.pending = null;
}

test "selfupdate pipeline: worktree identity conflict preserves foreign tree and retained bundle" {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    defer dispose(pipeline) catch @panic("pipeline cleanup failed");
    _ = try pipeline.prepare("update");
    try fixture.temporary.dir.rename("work/tree", fixture.temporary.dir, "work/original", io);
    try fixture.temporary.dir.createDir(io, "work/tree", .default_dir);
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "work/tree/foreign", .data = "preserve" });
    try testing.expectError(error.WorktreeIdentityChanged, pipeline.cleanup(.discard_bundle));
    try testing.expect(!pipeline.cleaned);
    _ = try fixture.temporary.dir.statFile(io, "work/tree/foreign", .{});
    _ = try fixture.temporary.dir.statFile(io, "work/original", .{});
    _ = try fixture.temporary.dir.statFile(io, "versions/candidate/bin/harness", .{});
    try fixture.temporary.dir.deleteFile(io, "work/tree/foreign");
    try fixture.temporary.dir.deleteDir(io, "work/tree");
    try fixture.temporary.dir.rename("work/original", fixture.temporary.dir, "work/tree", io);
}

const CanceledJob = struct {
    fn run(pipeline: *Pipeline) void {
        _ = pipeline.prepare("update") catch return;
    }
};

test "selfupdate pipeline: task cancellation persists failure and cleans running branch process" {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    defer dispose(pipeline) catch @panic("pipeline cleanup failed");
    const script = try std.fmt.allocPrint(fixture.arena_state.allocator(), "#!/bin/sh\necho started > '{s}/started'\nsleep 30\n", .{fixture.root});
    try executable(fixture.temporary.dir, "tools/bun", script);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, CanceledJob.run, .{pipeline});
    var started = false;
    for (0..1000) |_| {
        const status = fixture.temporary.dir.statFile(io, "started", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(10), .awake);
                continue;
            },
            else => return err,
        };
        started = status.kind == .file;
        break;
    }
    try testing.expect(started);
    group.cancel(io);
    try testing.expect(pipeline.failure != null);
    try testing.expectEqualStrings("failed", (try fixture.row()).status);
    try testing.expect(pipeline.reporting_failure == null);
    try pipeline.cleanup(.discard_bundle);
    try testing.expect(!pipeline.runner.hasPending() and !pipeline.verifier.hasPending());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "work/tree", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "versions/candidate", .{}));
}

fn expectMalformedDiagnostic(split_character: bool) !void {
    var fixture = try Fixture.init("ui/src/ordinary.tsx");
    defer fixture.deinit();
    const pipeline = try fixture.create(fixture.base);
    defer dispose(pipeline) catch @panic("pipeline cleanup failed");
    const script = if (split_character)
        "#!/bin/sh\ni=0\nwhile [ \"$i\" -lt 4095 ]; do printf a >&2; i=$((i+1)); done\nprintf '\\342\\202\\254' >&2\nexit 23\n"
    else
        "#!/bin/sh\nprintf '\\377fixture-binary\\n' >&2\nexit 23\n";
    try executable(fixture.temporary.dir, "tools/bun", script);
    try testing.expectError(error.BuildCommandFailed, pipeline.prepare("update"));
    const request = try fixture.row();
    try testing.expectEqualStrings("failed", request.status);
    try testing.expectEqualStrings("BuildCommandFailed", request.reason.?);
    try testing.expect(pipeline.reporting_failure == null);
    try testing.expect(std.unicode.utf8ValidateSlice(request.log));
    if (split_character) {
        try testing.expectEqual(@as(usize, 4096), pipeline.builder.failure.stderr_len);
        try testing.expectEqual(@as(u8, 0xe2), pipeline.builder.failure.stderrText()[4095]);
        try testing.expect(std.mem.find(u8, request.log, "aaaa\\xe2") != null);
    } else {
        try testing.expectEqualSlices(u8, "\xfffixture-binary\n", pipeline.builder.failure.stderrText());
        try testing.expect(std.mem.find(u8, request.log, "\\xfffixture-binary") != null);
    }
}

test "selfupdate pipeline: binary stderr preserves failed status and visible diagnostics" {
    try expectMalformedDiagnostic(false);
}

test "selfupdate pipeline: split UTF-8 stderr preserves failed status and visible diagnostics" {
    try expectMalformedDiagnostic(true);
}

test "selfupdate pipeline: embedded swap atomically fences full frozen fields omitted by ordinary request comparison" {
    const control = @import("control_db.zig");
    const Frozen = struct {
        fn read(db: sqlite.Db, allocator: std.mem.Allocator) anyerror!@import("update_wire.zig").Pin {
            return control.readPin(db, allocator, "update");
        }
    };
    inline for (.{
        "UPDATE update_requests SET created_by='changed' WHERE id='update'",
        "UPDATE update_requests SET created_at=2 WHERE id='update'",
        "UPDATE update_requests SET flagged_paths='[  ]' WHERE id='update'",
        "UPDATE update_requests SET swapping_at=123 WHERE id='update'",
    }) |mutation| {
        var fixture = try Fixture.init("code/feature.ts");
        defer fixture.deinit();
        const owner = try fixture.create(fixture.base);
        defer dispose(owner) catch @panic("pipeline cleanup failed");
        try testing.expect(try owner.prepare("update") == .prepared);
        const pin = try codes.run(&fixture.app, fixture.arena_state.allocator(), Frozen.read);
        try fixture.sql(mutation);
        try testing.expectError(error.PinChanged, owner.beginEmbeddedSwap(pin));
        try testing.expect(!owner.swapping);
        try testing.expectEqualStrings("verifying", (try fixture.row()).status);
        try testing.expect(!fixture.db.inTransaction());
        _ = try fixture.temporary.dir.statFile(io, "versions/candidate/bin/harness", .{});
    }
}

test "selfupdate pipeline: ignored or rewritten embedded swapping cannot claim success or delete artifacts" {
    const control = @import("control_db.zig");
    const Frozen = struct {
        fn read(db: sqlite.Db, allocator: std.mem.Allocator) anyerror!@import("update_wire.zig").Pin {
            return control.readPin(db, allocator, "update");
        }
        const Check = struct { allocator: std.mem.Allocator, pin: @import("update_wire.zig").Pin };
        fn require(db: sqlite.Db, args: Check) anyerror!void {
            return control.requirePreparedPin(db, args.allocator, args.pin);
        }
    };
    inline for (.{
        "CREATE TRIGGER alter_swap BEFORE UPDATE ON update_requests WHEN NEW.status='swapping' BEGIN SELECT RAISE(IGNORE); END",
        "CREATE TRIGGER alter_swap AFTER UPDATE ON update_requests WHEN NEW.status='swapping' BEGIN UPDATE update_requests SET status='verifying' WHERE id=NEW.id; END",
        "CREATE TRIGGER alter_swap AFTER UPDATE ON update_requests WHEN NEW.status='swapping' BEGIN UPDATE update_requests SET created_by='changed' WHERE id=NEW.id; END",
        "CREATE TRIGGER alter_swap AFTER UPDATE ON update_requests WHEN NEW.status='swapping' BEGIN UPDATE update_requests SET swapping_at=999 WHERE id=NEW.id; END",
    }) |trigger| {
        var fixture = try Fixture.init("code/feature.ts");
        defer fixture.deinit();
        const owner = try fixture.create(fixture.base);
        defer dispose(owner) catch @panic("pipeline cleanup failed");
        try testing.expect(try owner.prepare("update") == .prepared);
        const pin = try codes.run(&fixture.app, fixture.arena_state.allocator(), Frozen.read);
        try fixture.sql(trigger);
        try testing.expectError(error.PinChanged, owner.beginEmbeddedSwap(pin));
        try testing.expect(!owner.swapping);
        try codes.run(&fixture.app, Frozen.Check{ .allocator = testing.allocator, .pin = pin }, Frozen.require);
        try testing.expect(!fixture.db.inTransaction());
        _ = try fixture.temporary.dir.statFile(io, "versions/candidate/bin/harness", .{});
    }
}

test "selfupdate pipeline: embedded swap returns the exact committed timestamp and preserves ordinary API" {
    const control = @import("control_db.zig");
    const Frozen = struct {
        fn read(db: sqlite.Db, allocator: std.mem.Allocator) anyerror!@import("update_wire.zig").Pin {
            return control.readPin(db, allocator, "update");
        }
        const Check = struct { allocator: std.mem.Allocator, pin: @import("update_wire.zig").Pin, timestamp: u64 };
        fn require(db: sqlite.Db, args: Check) anyerror!void {
            return control.requirePin(db, args.allocator, args.pin, "swapping", args.timestamp);
        }
    };
    var fixture = try Fixture.init("code/feature.ts");
    defer fixture.deinit();
    const owner = try fixture.create(fixture.base);
    defer dispose(owner) catch @panic("pipeline cleanup failed");
    try testing.expect(try owner.prepare("update") == .prepared);
    const pin = try codes.run(&fixture.app, fixture.arena_state.allocator(), Frozen.read);
    const timestamp = try owner.beginEmbeddedSwap(pin);
    try testing.expect(timestamp > 0);
    try testing.expect(owner.swapping);
    try codes.run(&fixture.app, Frozen.Check{ .allocator = testing.allocator, .pin = pin, .timestamp = timestamp }, Frozen.require);
    try testing.expectError(error.SwapAlreadyStarted, owner.beginEmbeddedSwap(pin));
    try testing.expectError(error.SwapAlreadyStarted, owner.beginSwap());
    try testing.expect(!fixture.db.inTransaction());
}
