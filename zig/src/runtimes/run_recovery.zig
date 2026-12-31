const std = @import("std");
const builtin = @import("builtin");
const codes = @import("../auth/codes.zig");
const wakes = @import("../heartbeat/repo.zig");
const score = @import("../hiring/score.zig");
const ids = @import("../ids.zig");
const tokens = @import("../mcp/tokens.zig");
const sqlite = @import("../db/sqlite.zig");
const manager = @import("manager.zig");
const process = @import("process.zig");
const process_identity = @import("process_identity.zig");
const reviewers = @import("reviewer_admission.zig");
const policy_wakes = @import("policy_wake_admission.zig");
const artifacts = @import("launch_artifacts.zig");
const private_checkout = @import("private_checkout.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const artifact_parents = std.enums.values(artifacts.Kind);
const Candidate = struct {
    id: []const u8,
    agent: []const u8,
    repo: []const u8,
    member: ?[]const u8,
    state: manager.RunState,
    created_at: i64,
    batch: ?[]const u8,
    wake_started_at: ?i64,
    ended_at: ?i64,
    pid: ?i64,
    identity: ?[]const u8,
    owner_state: []const u8,
    scoped_wake: bool,
    check_wake_deadline: bool,
    cleanup_after: ?i64 = null,
};

pub const Stats = struct { reconciled: usize = 0, deferred: usize = 0 };

pub const Startup = struct {
    stats: Stats = .{},
    pending: std.ArrayList(Candidate) = .empty,
};

const ownership =
    \\FROM runs r
    \\JOIN private_git_attempts a ON a.run_id = r.id AND a.owner_id = r.id
    \\JOIN private_git_owners o ON o.owner_id = a.owner_id AND o.storage_mode = 'linux-srt-v1'
    \\                        AND o.canonical_source_repo = r.repo
    \\LEFT JOIN wakeups w ON w.id = r.batch_id AND w.run_id = r.id AND w.member_id = r.member_id
    \\                   AND w.status = 'started' AND (w.reason IN ('assignment', 'hire_review', 'hire_decision', 'policy_review')
    \\                        OR (w.reason = 'approval_resolved' AND CASE WHEN json_valid(w.detail) THEN json_extract(w.detail, '$.kind') END = 'policy'))
    \\
;

const candidate_select =
    \\SELECT r.id, r.agent_id, r.state, r.batch_id, w.started_at, r.ended_at, r.pid, r.pid_identity, o.state,
    \\       r.repo, r.member_id, r.created_at, (
++ reviewers.runAttribution ++
    \\       ), EXISTS (SELECT 1 FROM hire_interview_rounds WHERE run_id = r.id)
    \\
++ ownership;

fn readCandidate(stmt: sqlite.Stmt, arena: Allocator) !Candidate {
    const state = try stmt.text(2) orelse return error.InvalidRecoveryRun;
    const scoped_wake = stmt.int(12) != 0;
    return .{
        .id = try stmt.textAlloc(arena, 0) orelse return error.InvalidRecoveryRun,
        .agent = try stmt.textAlloc(arena, 1) orelse return error.InvalidRecoveryRun,
        .state = std.meta.stringToEnum(manager.RunState, state) orelse return error.InvalidRecoveryRun,
        .batch = try stmt.textAlloc(arena, 3),
        .wake_started_at = if (stmt.isNull(4)) null else stmt.int(4),
        .ended_at = if (stmt.isNull(5)) null else stmt.int(5),
        .pid = if (stmt.isNull(6)) null else stmt.int(6),
        .identity = try stmt.textAlloc(arena, 7),
        .owner_state = try stmt.textAlloc(arena, 8) orelse return error.InvalidRecoveryRun,
        .repo = try stmt.textAlloc(arena, 9) orelse return error.InvalidRecoveryRun,
        .member = try stmt.textAlloc(arena, 10),
        .created_at = stmt.int(11),
        .scoped_wake = scoped_wake,
        .check_wake_deadline = scoped_wake or stmt.int(13) != 0,
    };
}

fn candidates(db: sqlite.Db, arena: Allocator) anyerror![]Candidate {
    const stmt = try db.prepare(candidate_select ++
        \\WHERE w.id IS NOT NULL OR (r.ended_at IS NULL AND (r.batch_id IS NULL OR (
    ++ reviewers.runAttribution ++
        \\  )))
        \\ORDER BY r.created_at, r.id
    );
    defer stmt.finalize();
    var rows: std.ArrayList(Candidate) = .empty;
    while (try stmt.step()) try rows.append(arena, try readCandidate(stmt, arena));
    return rows.items;
}

const RetiredLookup = struct { arena: Allocator, id: []const u8 };

fn retiredCandidate(db: sqlite.Db, lookup: RetiredLookup) anyerror!?Candidate {
    const stmt = try codes.prepared(db, candidate_select ++ "WHERE r.id = ? AND r.ended_at IS NOT NULL", &.{.{ .text = lookup.id }});
    defer stmt.finalize();
    return if (try stmt.step()) try readCandidate(stmt, lookup.arena) else null;
}

fn matchesRetiredRun(db: sqlite.Db, row: *const Candidate) !bool {
    return codes.exists(db, "SELECT 1 " ++ ownership ++
        \\WHERE r.id = ? AND r.ended_at IS NOT NULL AND r.state NOT IN ('queued', 'starting', 'running')
        \\  AND r.agent_id = ? AND r.repo = ? AND r.created_at = ? AND r.pid IS ? AND r.pid_identity IS ?
    , &.{
        .{ .text = row.id },
        .{ .text = row.agent },
        .{ .text = row.repo },
        .{ .int = row.created_at },
        if (row.pid) |pid| .{ .int = pid } else .none,
        .opt(row.identity),
    });
}

fn openArtifactParent(home: Dir, io: std.Io, name: []const u8, iterate: bool) !?Dir {
    const parent = home.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.UntrustedArtifactDirectory,
        else => return err,
    };
    errdefer parent.close(io);
    if ((try parent.stat(io)).permissions.toMode() & 0o022 != 0) return error.UntrustedArtifactDirectory;
    return parent;
}

const ArtifactLookup = struct { arena: Allocator, id: []const u8, kind: artifacts.Kind };

fn artifactIdentity(db: sqlite.Db, args: ArtifactLookup) anyerror!?[]const u8 {
    return artifacts.expected(db, args.arena, args.id, args.kind);
}

fn removeArtifacts(runs: *manager.Manager, path: []const u8, kind: artifacts.Kind, run_id: []const u8) !void {
    try private_checkout.validateRunId(run_id);
    var scratch: std.heap.ArenaAllocator = .init(runs.gpa);
    defer scratch.deinit();
    const lookup: ArtifactLookup = .{ .arena = scratch.allocator(), .id = run_id, .kind = kind };
    const stored = try codes.run(runs.app, lookup, artifactIdentity);
    const home = try Dir.openDirAbsolute(runs.io, path, .{ .follow_symlinks = false });
    defer home.close(runs.io);
    const parent = (try openArtifactParent(home, runs.io, @tagName(kind), false)) orelse return;
    defer parent.close(runs.io);
    if (stored) |identity| return artifacts.remove(runs.io, home, parent, run_id, identity);
    _ = parent.statFile(runs.io, run_id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.UnrecordedArtifact;
}

fn retryArtifactCleanup(runs: *manager.Manager, row: *Candidate) !bool {
    const home = (runs.fresh_linux orelse return false).home;
    const owned = codes.run(runs.app, @as(*const Candidate, row), matchesRetiredRun) catch |err| {
        std.log.warn("sandbox run {s}: could not recheck artifact ownership: {t}", .{ row.id, err });
        row.cleanup_after = ids.nowMs(runs.io) + 5000;
        return true;
    };
    if (!owned) return false;
    var retry = false;
    for (artifact_parents) |kind| removeArtifacts(runs, home, kind, row.id) catch |err| switch (err) {
        error.Canceled => return err,
        else => {
            std.log.warn("sandbox run {s}: {s} cleanup deferred: {t}", .{ row.id, @tagName(kind), err });
            switch (err) {
                error.UntrustedArtifactDirectory,
                error.UntrustedArtifactMount,
                error.ArtifactIdentityMismatch,
                error.UnrecordedArtifact,
                error.ArtifactTreeTooDeep,
                error.InvalidRunId,
                => {},
                else => retry = true,
            }
        },
    };
    row.cleanup_after = if (retry) ids.nowMs(runs.io) + 5000 else null;
    return retry;
}

fn processAbsent(pid: std.posix.pid_t) bool {
    const probe: std.posix.SIG = @fromBackingInt(@intCast(0));
    if (std.posix.kill(-pid, probe)) |_| {
        return false;
    } else |err| if (err != error.ProcessNotFound) return false;
    if (std.posix.kill(pid, probe)) |_| {
        return false;
    } else |err| return err == error.ProcessNotFound;
}

fn validState(run: Candidate) bool {
    if (run.state.isLive() != (run.ended_at == null)) return false;
    if (run.batch != null) {
        const wake_started_at = run.wake_started_at orelse return run.scoped_wake and run.ended_at == null;
        if (run.ended_at) |ended_at| if (ended_at < wake_started_at) return false;
    }
    return true;
}

fn scopedPid(run: Candidate, scope: process_identity.Scope) ?std.posix.pid_t {
    const pid = std.math.cast(std.posix.pid_t, run.pid orelse return null) orelse return null;
    if (pid <= 1 or !process_identity.inScope(run.identity orelse return null, scope)) return null;
    return pid;
}

fn unstarted(run: Candidate) bool {
    if (run.state == .queued) {
        return run.pid == null and run.identity == null and
            (std.mem.eql(u8, run.owner_state, "preparing") or std.mem.eql(u8, run.owner_state, "ready"));
    }
    if (run.state == .starting and run.pid == null and std.mem.eql(u8, run.owner_state, "ready")) {
        return std.mem.eql(u8, run.identity orelse return false, process_identity.awaiting_start_gate);
    }
    return false;
}

const Completed = struct { id: []const u8, ended_at: i64 };

fn repairCompleted(db: sqlite.Db, candidate: Completed) anyerror!void {
    const stmt = try db.prepare("SELECT state, reason FROM runs WHERE id = ? AND ended_at = ?");
    defer stmt.finalize();
    try stmt.bindText(1, candidate.id);
    try stmt.bindInt(2, candidate.ended_at);
    if (!try stmt.step()) return error.RecoveryRunChanged;
    const state = try stmt.text(0) orelse return error.InvalidRecoveryRun;
    const reason = try stmt.text(1);
    try tokens.revokeIn(db, candidate.id);
    try wakes.settleRunWakes(db, candidate.id, state, reason, candidate.ended_at);
}

const ProcessProbe = struct {
    gone: *const fn (std.posix.pid_t) bool,
    matches: *const fn (Allocator, std.Io, std.posix.pid_t, []const u8) anyerror!bool,
    terminate: *const fn (Allocator, std.Io, std.posix.pid_t, []const u8) anyerror!bool,
};

fn processMatches(gpa: Allocator, io: std.Io, pid: std.posix.pid_t, expected: []const u8) !bool {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const identity = process_identity.captureLinux(scratch.allocator(), io, pid) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return false,
    };
    return std.mem.eql(u8, identity, expected);
}

fn terminateGroup(gpa: Allocator, io: std.Io, pid: std.posix.pid_t, expected: []const u8) !bool {
    if (builtin.os.tag != .linux) return error.PidfdGroupSignalUnavailable;
    const linux = std.os.linux;
    const raw_fd = linux.pidfd_open(pid, 0);
    switch (linux.errno(raw_fd)) {
        .SUCCESS => {},
        .SRCH => return false,
        .NOSYS, .INVAL => return error.PidfdGroupSignalUnavailable,
        else => return error.PidfdOpenFailed,
    }
    const pidfd: linux.fd_t = @intCast(raw_fd);
    defer _ = linux.close(pidfd);
    if (!try processMatches(gpa, io, pid, expected)) return false;
    return switch (process.pidfdGroupSignal(pidfd, .KILL)) {
        .alive => true,
        .gone => false,
        .unsupported => error.PidfdGroupSignalUnavailable,
        .failed => error.PidfdGroupSignalFailed,
    };
}

const process_probe: ProcessProbe = .{ .gone = processAbsent, .matches = processMatches, .terminate = terminateGroup };

const Disposition = enum { reconcile, monitor, defer_unverified };

fn classify(runs: *manager.Manager, row: Candidate, scope: process_identity.Scope, probe: ProcessProbe) !Disposition {
    if (!validState(row)) return .defer_unverified;
    if (unstarted(row)) return .reconcile;
    if (row.state == .queued) return .defer_unverified;
    const pid = scopedPid(row, scope) orelse return .defer_unverified;
    if (probe.gone(pid)) return .reconcile;
    if (row.ended_at == null and try probe.matches(runs.gpa, runs.io, pid, row.identity.?)) return .monitor;
    return if (probe.gone(pid)) .reconcile else .defer_unverified;
}

fn artifactRunRetired(row: Candidate, scope: process_identity.Scope, probe: ProcessProbe) bool {
    if (row.ended_at == null or row.state.isLive()) return false;
    if (row.pid == null) {
        return row.identity == null or std.mem.eql(u8, row.identity.?, process_identity.awaiting_start_gate);
    }
    return probe.gone(scopedPid(row, scope) orelse return false);
}

fn sweepRetiredArtifacts(runs: *manager.Manager, arena: Allocator, scope: process_identity.Scope, probe: ProcessProbe, startup: *Startup) !void {
    const config = runs.fresh_linux orelse return;
    const home = try Dir.openDirAbsolute(runs.io, config.home, .{ .follow_symlinks = false });
    defer home.close(runs.io);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);
    var residual: std.ArrayList([]const u8) = .empty;
    for (startup.pending.items) |row| try seen.put(arena, row.id, {});
    for (artifact_parents) |kind| {
        const name = @tagName(kind);
        const parent = (openArtifactParent(home, runs.io, name, true) catch |err| switch (err) {
            error.Canceled => return err,
            else => {
                std.log.warn("sandbox {s}: could not inspect residual artifacts: {t}", .{ name, err });
                continue;
            },
        }) orelse continue;
        defer parent.close(runs.io);
        var iter = parent.iterate();
        while (try iter.next(runs.io)) |entry| {
            private_checkout.validateRunId(entry.name) catch continue;
            if (seen.contains(entry.name)) continue;
            const id = try arena.dupe(u8, entry.name);
            try seen.put(arena, id, {});
            try residual.append(arena, id);
        }
    }
    for (residual.items) |id| {
        var row = (try codes.run(runs.app, RetiredLookup{ .arena = arena, .id = id }, retiredCandidate)) orelse continue;
        if (!artifactRunRetired(row, scope, probe)) continue;
        if (try retryArtifactCleanup(runs, &row)) try startup.pending.append(arena, row);
    }
}

fn recover(runs: *manager.Manager, arena: Allocator, scope: process_identity.Scope, probe: ProcessProbe) !Startup {
    if (runs.liveCount() != 0) return error.RecoveryRequiresStoppedManager;
    const rows = try codes.run(runs.app, arena, candidates);
    var startup: Startup = .{};
    for (rows) |*row| {
        switch (try classify(runs, row.*, scope, probe)) {
            .monitor => try startup.pending.append(arena, row.*),
            .defer_unverified => startup.stats.deferred += 1,
            .reconcile => {
                if (row.ended_at) |ended_at| {
                    try codes.runTx(runs.app, Completed{ .id = row.id, .ended_at = ended_at }, repairCompleted);
                } else {
                    try runs.finalize(row.id, row.agent, .failed, "harness_restart");
                }
                if (try retryArtifactCleanup(runs, row)) try startup.pending.append(arena, row.*);
                startup.stats.reconciled += 1;
            },
        }
    }
    try sweepRetiredArtifacts(runs, arena, scope, probe, &startup);
    return startup;
}

pub fn atStartup(runs: *manager.Manager, arena: Allocator) !Startup {
    var scratch: std.heap.ArenaAllocator = .init(runs.gpa);
    defer scratch.deinit();
    const scope = try process_identity.linuxScope(scratch.allocator(), runs.io);
    return recover(runs, arena, scope, process_probe);
}

fn matchingInterruptedRun(ctx: *const anyopaque, db: sqlite.Db) !bool {
    const row: *const Candidate = @ptrCast(@alignCast(ctx));
    return codes.exists(db, "SELECT 1 " ++ ownership ++
        \\WHERE r.id = ? AND r.ended_at IS NULL AND r.state = ? AND r.created_at = ?
        \\  AND r.agent_id = ? AND r.repo = ? AND r.member_id IS ? AND r.batch_id IS ?
        \\  AND r.pid = ? AND r.pid_identity = ? AND o.state = ?
        \\  AND (r.batch_id IS NULL OR (w.id IS NOT NULL AND w.started_at = ?) OR (? AND w.id IS NULL AND (
    ++ reviewers.runAttribution ++ ")))", &.{
        .{ .text = row.id },
        .{ .text = @tagName(row.state) },
        .{ .int = row.created_at },
        .{ .text = row.agent },
        .{ .text = row.repo },
        .opt(row.member),
        .opt(row.batch),
        .{ .int = row.pid.? },
        .{ .text = row.identity.? },
        .{ .text = row.owner_state },
        if (row.wake_started_at) |started_at| .{ .int = started_at } else .none,
        .{ .int = @intFromBool(row.scoped_wake) },
    });
}

const DeadlineCheck = struct {
    runs: *manager.Manager,
    row: *const Candidate,
    probe: ProcessProbe,
    now: i64,
};

fn terminateExpired(db: sqlite.Db, check: DeadlineCheck) !bool {
    const row = check.row;
    const expired = try codes.exists(db,
        \\SELECT 1 FROM hire_interview_rounds r
        \\JOIN hire_candidates c ON c.id = r.candidate_id
        \\JOIN hire_requests h ON h.id = c.request_id
        \\JOIN runs active ON active.id = r.run_id AND active.org_id = h.org_id
        \\WHERE active.id = ? AND h.phase_started_at < ? AND r.settled_at IS NULL
        \\  AND h.status = CASE r.kind WHEN 'base' THEN 'interviewing' ELSE 'answering' END
    , &.{ .{ .text = row.id }, .{ .int = check.now - score.phase_ms } });
    const policy = try codes.exists(db,
        \\SELECT 1 FROM runs r JOIN wakeups w ON w.id = r.batch_id AND w.run_id = r.id AND w.member_id = r.member_id
        \\WHERE r.id = ? AND (w.reason = 'policy_review' OR (w.reason = 'approval_resolved'
        \\  AND CASE WHEN json_valid(w.detail) THEN json_extract(w.detail, '$.kind') END = 'policy'))
    , &.{.{ .text = row.id }});
    const wake_expired = if (policy) expired_policy: {
        var scratch: std.heap.ArenaAllocator = .init(check.runs.gpa);
        defer scratch.deinit();
        break :expired_policy try policy_wakes.overdue(db, scratch.allocator(), row.id, check.now);
    } else try reviewers.overdue(db, row.id, check.now);
    if ((!expired and !wake_expired) or !try matchingInterruptedRun(row, db)) return false;
    return check.probe.terminate(check.runs.gpa, check.runs.io, @intCast(row.pid.?), row.identity.?);
}

pub fn monitor(runs: *manager.Manager, startup: Startup) void {
    monitorWithProbe(runs, startup.pending, process_probe, 500);
}

fn monitorWithProbe(
    runs: *manager.Manager,
    pending: std.ArrayList(Candidate),
    probe: ProcessProbe,
    interval_ms: i64,
) void {
    var rows = pending;
    while (rows.items.len != 0) {
        runs.io.sleep(.fromMilliseconds(interval_ms), .awake) catch return;
        var index: usize = 0;
        while (index < rows.items.len) {
            runs.io.checkCancel() catch return;
            const row = &rows.items[index];
            if (row.cleanup_after) |when| {
                if (ids.nowMs(runs.io) < when or (retryArtifactCleanup(runs, row) catch return)) {
                    index += 1;
                } else {
                    _ = rows.swapRemove(index);
                }
                continue;
            }
            if (!probe.gone(@intCast(row.pid.?))) {
                if (row.check_wake_deadline) {
                    const check: DeadlineCheck = .{ .runs = runs, .row = row, .probe = probe, .now = ids.nowMs(runs.io) };
                    const requested = codes.run(runs.app, check, terminateExpired) catch |err| switch (err) {
                        error.Canceled => return,
                        else => retry: {
                            std.log.warn("could not terminate expired sandbox wake {s}: {t}", .{ row.id, err });
                            break :retry err == error.PidfdGroupSignalUnavailable;
                        },
                    };
                    if (requested) row.check_wake_deadline = false;
                }
                index += 1;
                continue;
            }
            const finalized = runs.finalizeInterrupted(row.id, row.agent, .{ .ctx = row, .matches = matchingInterruptedRun }) catch |err| switch (err) {
                error.Canceled => return,
                else => {
                    std.log.warn("sandbox run {s} recovery will retry: {t}", .{ row.id, err });
                    index += 1;
                    continue;
                },
            };
            if (finalized and (retryArtifactCleanup(runs, row) catch return)) {
                index += 1;
            } else {
                _ = rows.swapRemove(index);
            }
        }
    }
}

test "sandbox recovery Linux pidfd terminates only the matching process group" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "/bin/sleep", "5" }, .pgid = 0 });
    defer child.kill(testing.io);
    const pid = child.id.?;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const expected = try process_identity.captureLinux(scratch.allocator(), testing.io, pid);
    const stale = try std.fmt.allocPrint(scratch.allocator(), "{s}0", .{expected});
    const wrong_identity = terminateGroup(testing.allocator, testing.io, pid, stale) catch |err| switch (err) {
        error.PidfdGroupSignalUnavailable => return error.SkipZigTest,
        else => return err,
    };
    try testing.expect(!wrong_identity);
    try testing.expect(!processAbsent(pid));
    const terminated = terminateGroup(testing.allocator, testing.io, pid, expected) catch |err| switch (err) {
        error.PidfdGroupSignalUnavailable => return error.SkipZigTest,
        else => return err,
    };
    try testing.expect(terminated);
    try testing.expectEqual(std.posix.SIG.KILL, (try child.wait(testing.io)).signal);
    try testing.expect(processAbsent(pid));
}

test "sandbox recovery reclaims only retired run artifacts with an exact owner" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const retired = "018e1234-5678-7abc-8def-0123456789ab";
    const ambiguous = "018e1234-5678-7abc-8def-0123456789ac";
    const unowned = "018e1234-5678-7abc-8def-0123456789ad";
    const boot_id = "24a87343-5885-4591-bbf3-33ce0f7aaf60";
    try fixture.run(
        \\INSERT INTO runs (id,agent_id,repo,prompt,state,created_at,ended_at,pid,pid_identity) VALUES
    ++ "('" ++ retired ++ "','codex','/repo','','completed',1,2,500,'linux:" ++ boot_id ++ ":42:200')," ++
        "('" ++ ambiguous ++ "','codex','/repo','','completed',1,2,500,'linux:" ++ boot_id ++ ":43:200')," ++
        "('" ++ unowned ++ "','codex','/repo','','completed',1,2,500,'linux:" ++ boot_id ++ ":42:200');" ++
        \\INSERT INTO private_git_owners
        \\ (owner_id,canonical_source_repo,source_git_dir,checkout_path,private_git_dir,object_format,base_oid,published_oid,state,created_at,updated_at,storage_mode)
        \\SELECT id,'/repo','/repo/.git','/work/' || id,'/git/' || id,'sha1',printf('%040d',1),printf('%040d',1),'ready',1,1,'linux-srt-v1'
        \\FROM runs WHERE id <>
    ++ " '" ++ unowned ++ "';" ++
        \\INSERT INTO private_git_attempts (run_id,owner_id,created_at) SELECT owner_id,owner_id,1 FROM private_git_owners;
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside", .data = "keep" });
    for (artifact_parents) |kind| {
        const parent = @tagName(kind);
        for ([_][]const u8{ retired, ambiguous, unowned }) |id| {
            const dir = try std.fs.path.join(arena, &.{ parent, id });
            try tmp.dir.createDirPath(testing.io, dir);
            try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ dir, "fixture" }), .data = "retired content" });
        }
        const parent_dir = try tmp.dir.openDir(testing.io, parent, .{});
        defer parent_dir.close(testing.io);
        const retired_identity = try artifacts.capture(testing.io, parent_dir, retired);
        const ambiguous_identity = try artifacts.capture(testing.io, parent_dir, ambiguous);
        try artifacts.remember(&fixture.app, retired, kind, &retired_identity);
        try artifacts.remember(&fixture.app, ambiguous, kind, &ambiguous_identity);
    }
    try tmp.dir.symLink(testing.io, "../../outside", "run-scratch/" ++ retired ++ "/outside-link", .{});
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var runs = manager.Manager.init(&fixture.app, .{}, &env);
    defer runs.deinit();
    runs.fresh_linux = .{
        .home = home,
        .source = "",
        .user_home = "",
        .agent_id = "",
        .agent_executable = "",
        .srt = "",
        .git = .{ .executable = "", .upload_pack = "", .exec_path = "", .home = "", .xdg_config_home = "", .temp_dir = "", .template_dir = "" },
        .mcp_stdio = "",
    };
    const Probe = struct {
        fn gone(pid: std.posix.pid_t) bool {
            return pid == 500;
        }
        fn matches(_: Allocator, _: std.Io, _: std.posix.pid_t, _: []const u8) !bool {
            return false;
        }
    };
    const probe: ProcessProbe = .{ .gone = Probe.gone, .matches = Probe.matches, .terminate = Probe.matches };
    const scope: process_identity.Scope = .{ .boot = boot_id, .pid_namespace = 42 };
    const recovered = try recover(&runs, arena, scope, probe);
    try testing.expectEqual(@as(usize, 0), recovered.pending.items.len);
    for (artifact_parents) |kind| {
        const parent = @tagName(kind);
        const cleaned = try std.fs.path.join(arena, &.{ parent, retired });
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, cleaned, .{}));
        for ([_][]const u8{ ambiguous, unowned }) |id| {
            const preserved = try std.fs.path.join(arena, &.{ parent, id, "fixture" });
            try tmp.dir.access(testing.io, preserved, .{});
        }
        try tmp.dir.createDirPath(testing.io, cleaned);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ cleaned, "replacement" }), .data = "keep" });
    }
    const outside = try tmp.dir.readFileAlloc(testing.io, "outside", arena, .limited(32));
    try testing.expectEqualStrings("keep", outside);
    try testing.expectEqual(@as(usize, 0), (try recover(&runs, arena, scope, probe)).pending.items.len);
    for (artifact_parents) |kind| {
        const replacement = try std.fs.path.join(arena, &.{ @tagName(kind), retired, "replacement" });
        try tmp.dir.access(testing.io, replacement, .{});
    }
}

test "sandbox recovery keeps reviewer ownership after the wake is removed" {
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    try fixture.run(
        \\INSERT INTO orgs (id,slug,name,created_at) VALUES ('org','org','Org',1);
        \\INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at)
        \\VALUES ('a','org','agent','codex','a','A','member',1);
        \\INSERT INTO runs (id,member_id,charged_to,org_id,account_id,agent_id,repo,prompt,state,created_at,batch_id,pid,pid_identity)
        \\VALUES ('review','a','a','org','default:codex','codex','/review','','running',1,'w',42,'identity');
        \\INSERT INTO wakeups (id,member_id,reason,status,run_id,created_at,started_at)
        \\VALUES ('w','a','hire_review','started','review',1,1);
        \\INSERT INTO private_git_owners
        \\ (owner_id,canonical_source_repo,source_git_dir,checkout_path,private_git_dir,object_format,base_oid,published_oid,state,created_at,updated_at,storage_mode)
        \\VALUES ('review','/review','/review/.git','/work/review','/git/review','sha1',printf('%040d',1),printf('%040d',1),'ready',1,1,'linux-srt-v1');
        \\INSERT INTO private_git_attempts (run_id,owner_id,created_at) VALUES ('review','review',1);
    );
    const before = try candidates(fixture.db, scratch.allocator());
    try testing.expectEqual(@as(usize, 1), before.len);
    try testing.expectEqual(@as(?i64, 1), before[0].wake_started_at);
    try fixture.run("DELETE FROM members WHERE id = 'a'");
    const after = try candidates(fixture.db, scratch.allocator());
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expect(after[0].scoped_wake and after[0].wake_started_at == null and validState(after[0]));
    try testing.expect(try matchingInterruptedRun(&before[0], fixture.db));
    try testing.expect(try reviewers.overdue(fixture.db, "review", 2));
    try fixture.run("UPDATE runs SET pid_identity = 'different'");
    try testing.expect(!try matchingInterruptedRun(&before[0], fixture.db));
}

test "sandbox recovery reconciles only owned groups at startup and after retirement" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    const boot_id = "24a87343-5885-4591-bbf3-33ce0f7aaf60";
    const identity = "linux:" ++ boot_id ++ ":42:200";
    try fixture.run(
        \\INSERT INTO orgs (id,slug,name,created_at) VALUES ('org','org','Org',1);
        \\INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at)
        \\VALUES ('a','org','agent','codex','a','A','member',1);
        \\INSERT INTO runs (id,member_id,agent_id,repo,prompt,state,created_at,ended_at,batch_id,pid,pid_identity) VALUES
        \\ ('queued','a','codex','/repo','','queued',1,NULL,'w1',NULL,NULL),
        \\ ('gone','a','codex','/repo','','running',1,NULL,'w2',500,
    ++ "'" ++ identity ++ "')," ++
        \\ ('live','a','codex','/repo','','running',1,NULL,'w3',501,
    ++ "'" ++ identity ++ "')," ++
        \\ ('unknown','a','codex','/repo','','starting',1,NULL,'w4',NULL,NULL),
        \\ ('ended','a','codex','/repo','','completed',1,2,'w5',502,
    ++ "'" ++ identity ++ "')," ++
        \\ ('invalid','a','codex','/repo','','running',1,2,'w6',500,
    ++ "'" ++ identity ++ "')," ++
        \\ ('legacy','a','codex','/repo','','running',1,NULL,'w7',500,
    ++ "'linux:" ++ boot_id ++ ":200')," ++
        \\ ('manual-queued',NULL,'codex','/repo','','queued',1,NULL,NULL,NULL,NULL),
        \\ ('manual-unreleased',NULL,'codex','/repo','','starting',1,NULL,NULL,NULL,
    ++ "'" ++ process_identity.awaiting_start_gate ++ "')," ++
        \\ ('manual-gone',NULL,'codex','/repo','','running',1,NULL,NULL,503,
    ++ "'" ++ identity ++ "')," ++
        \\ ('manual-unknown',NULL,'codex','/repo','','running',1,NULL,NULL,504,NULL),
        \\ ('changed',NULL,'codex','/repo','','running',1,NULL,NULL,505,
    ++ "'" ++ identity ++ "')," ++
        \\ ('interview',NULL,'codex','/repo','','running',1,NULL,NULL,506,
    ++ "'" ++ identity ++ "')," ++
        \\ ('unowned',NULL,'codex','/repo','','queued',1,NULL,NULL,NULL,NULL);
        \\UPDATE runs SET org_id = 'org' WHERE id IN ('interview', 'changed', 'manual-unknown');
        \\INSERT INTO teams (id,org_id,name,created_at) VALUES ('team','org','Team',1);
        \\INSERT INTO profiles (id,org_id,runtime,created_at,updated_at) VALUES ('p','org','codex',1,1);
        \\INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at)
        \\VALUES ('hire','org','team','a','{"title":"Dev","specialty":"backend","summary":"Fix API","mustHave":[],"taskTypes":["bugfix"]}','interviewing',1,1,1);
        \\INSERT INTO hire_candidates (id,request_id,profile_id,status)
        \\SELECT id,'hire','p','interviewing' FROM runs WHERE id IN ('interview', 'changed', 'manual-unknown');
        \\INSERT INTO hire_interview_rounds (candidate_id,kind,run_id,created_at)
        \\SELECT id,'base',id,1 FROM hire_candidates;
        \\INSERT INTO wakeups (id,member_id,reason,status,run_id,created_at,started_at)
        \\SELECT batch_id,'a','assignment','started',id,1,1 FROM runs WHERE batch_id IS NOT NULL;
        \\INSERT INTO private_git_owners
        \\ (owner_id,canonical_source_repo,source_git_dir,checkout_path,private_git_dir,object_format,base_oid,published_oid,state,created_at,updated_at,storage_mode)
        \\SELECT id,'/repo','/repo/.git','/work/' || id,'/git/' || id,'sha1',printf('%040d',1),printf('%040d',1),
        \\  CASE WHEN id = 'queued' THEN 'preparing' ELSE 'ready' END,1,1,'linux-srt-v1'
        \\FROM runs WHERE id <> 'unowned';
        \\INSERT INTO private_git_attempts (run_id,owner_id,created_at) SELECT id,id,1 FROM runs WHERE id <> 'unowned';
    );
    for ([_][]const u8{ "queued", "gone", "live", "unknown", "ended", "invalid", "legacy", "manual-queued", "manual-unreleased", "manual-gone", "manual-unknown", "changed", "interview", "unowned" }) |id| {
        _ = try tokens.mint(&fixture.app, id, &.{.report}, .none, 3);
    }
    const Probe = struct {
        var retired: std.atomic.Value(bool) = .init(false);
        var terminated: std.atomic.Value(bool) = .init(false);

        fn gone(pid: std.posix.pid_t) bool {
            return pid == 500 or pid == 502 or pid == 503 or retired.load(.acquire);
        }

        fn matches(_: Allocator, _: std.Io, pid: std.posix.pid_t, observed: []const u8) !bool {
            return (pid == 501 or pid == 505 or pid == 506) and std.mem.eql(u8, observed, identity);
        }

        fn terminate(_: Allocator, _: std.Io, pid: std.posix.pid_t, observed: []const u8) !bool {
            try testing.expectEqual(@as(std.posix.pid_t, 506), pid);
            try testing.expectEqualStrings(identity, observed);
            try testing.expect(!terminated.swap(true, .acq_rel));
            return true;
        }
    };
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var runs = manager.Manager.init(&fixture.app, .{}, &env);
    defer runs.deinit();
    const scope: process_identity.Scope = .{ .boot = boot_id, .pid_namespace = 42 };
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const probe: ProcessProbe = .{ .gone = Probe.gone, .matches = Probe.matches, .terminate = Probe.terminate };
    const startup = try recover(&runs, scratch.allocator(), scope, probe);
    try testing.expectEqual(Stats{ .reconciled = 6, .deferred = 4 }, startup.stats);
    try testing.expectEqual(@as(usize, 3), startup.pending.items.len);
    for (startup.pending.items) |*row| {
        const check: DeadlineCheck = .{ .runs = &runs, .row = row, .probe = probe, .now = score.phase_ms + 1 };
        try testing.expect(!try codes.run(runs.app, check, terminateExpired));
    }
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM runs WHERE id = 'gone' AND state = 'failed' AND reason = 'harness_restart'", &.{}));
    try testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM runs WHERE id IN ('manual-queued','manual-unreleased','manual-gone') AND (state <> 'failed' OR ended_at IS NULL)", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM wakeups WHERE id = 'w5' AND status = 'done' AND ended_at = 2 AND json_extract(detail,'$.state') = 'completed'", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM wakeups WHERE id = 'w6' AND status = 'started'", &.{}));
    try testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM run_tokens WHERE run_id IN ('queued','gone','ended','manual-queued','manual-unreleased','manual-gone')", &.{}));
    for ([_][]const u8{ "manual-unknown", "unowned" }) |id| {
        try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM runs WHERE id = ? AND ended_at IS NULL", &.{.{ .text = id }}));
        try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM run_tokens WHERE run_id = ?", &.{.{ .text = id }}));
    }
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM run_tokens WHERE run_id = 'live'", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM private_git_owners WHERE owner_id = 'queued' AND state = 'preparing'", &.{}));
    try testing.expectEqual(Stats{ .deferred = 4 }, (try recover(&runs, scratch.allocator(), scope, probe)).stats);
    try fixture.run(
        \\UPDATE runs SET pid_identity = pid_identity || '1' WHERE id = 'changed';
        \\INSERT INTO runs (id,agent_id,repo,prompt,state,created_at,pid,pid_identity)
        \\SELECT 'new','codex','/repo','','running',2,501,pid_identity FROM runs WHERE id = 'live';
        \\INSERT INTO private_git_owners
        \\ (owner_id,canonical_source_repo,source_git_dir,checkout_path,private_git_dir,object_format,base_oid,published_oid,state,created_at,updated_at,storage_mode)
        \\SELECT 'new',canonical_source_repo,source_git_dir,'/work/new','/git/new',object_format,base_oid,published_oid,state,2,2,storage_mode
        \\FROM private_git_owners WHERE owner_id = 'live';
        \\INSERT INTO private_git_attempts (run_id,owner_id,created_at) VALUES ('new','new',2);
    );
    const Check = struct {
        fn settled(db: sqlite.Db, _: void) !bool {
            return codes.exists(db, "SELECT COUNT(*) FROM runs WHERE id IN ('live','interview') AND state = 'failed' AND reason = 'harness_restart' HAVING COUNT(*) = 2", &.{});
        }

        fn interviewStillRunning(db: sqlite.Db, _: void) !bool {
            return codes.exists(db, "SELECT 1 FROM runs r JOIN hire_interview_rounds i ON i.run_id = r.id WHERE r.id = 'interview' AND r.ended_at IS NULL AND i.settled_at IS NULL", &.{});
        }
    };
    var task = try runs.io.concurrent(monitorWithProbe, .{ &runs, startup.pending, probe, 5 });
    defer task.cancel(runs.io);
    var waited: usize = 0;
    while (waited < 200 and !Probe.terminated.load(.acquire)) : (waited += 1)
        try runs.io.sleep(.fromMilliseconds(5), .awake);
    try testing.expect(Probe.terminated.load(.acquire));
    try testing.expect(try codes.run(runs.app, {}, Check.interviewStillRunning));
    Probe.retired.store(true, .release);
    waited = 0;
    while (waited < 200 and !try codes.run(runs.app, {}, Check.settled)) : (waited += 1)
        try runs.io.sleep(.fromMilliseconds(5), .awake);
    task.cancel(runs.io);
    try testing.expect(try Check.settled(fixture.db, {}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM hire_interview_rounds i JOIN hire_candidates c ON c.id = i.candidate_id WHERE i.run_id = 'interview' AND i.settled_at IS NOT NULL AND c.status = 'failed'", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM wakeups WHERE id = 'w3' AND status = 'failed'", &.{}));
    try testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM run_tokens WHERE run_id = 'live'", &.{}));
    for ([_][]const u8{ "changed", "legacy", "manual-unknown", "new" }) |id| {
        try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM runs WHERE id = ? AND ended_at IS NULL", &.{.{ .text = id }}));
    }
}
