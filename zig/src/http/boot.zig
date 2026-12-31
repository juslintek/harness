//! Boot of `harness serve`, in the order of main.ts: create the home, take the home lock, open the
//! database, run the migrations, make sure the instance row exists, and only then listen. Teardown
//! is the reverse: the listener stops first, then the database goes away, then the lock is released.
const desktop_requests = @import("../auth/desktop_requests.zig");
const std = @import("std");
const builtin = @import("builtin");
const App = @import("../app.zig").App;
const State = @import("../app.zig").State;
const c = @import("../db/c.zig");
const config_mod = @import("../config.zig");
const health = @import("../health.zig");
const control_startup = @import("../selfupdate/control_startup.zig");
const build_options = @import("build_options");
const ids = @import("../ids.zig");
const lock = @import("../db/lock.zig");
const migrate = @import("../db/migrate.zig");
const sqlite = @import("../db/sqlite.zig");
const routes = @import("routes.zig");
const server = @import("server.zig");
const auth = @import("../auth/middleware.zig");
const enroll = @import("../auth/enroll.zig");
const auth_routes = @import("../auth/routes.zig");
const agents = @import("../agents/routes.zig");
const agent_specs = @import("../agents/specs.zig");
const codes = @import("../auth/codes.zig");
const orgs_repo = @import("../orgs/repo.zig");
const hub_mod = @import("../realtime/hub.zig");
const runtime_manager = @import("../runtimes/manager.zig");
const checkout_owners = @import("../runtimes/checkout_owners.zig");
const private_checkout = @import("../runtimes/private_checkout.zig");
const raw_process = @import("../runtimes/raw_process.zig");
const runtime_routes = @import("../runtimes/routes.zig");
const runtime_types = @import("../runtimes/types.zig");
const task_triage = @import("../router/service.zig");
const logs_api = @import("../logs/api.zig");
const tokens = @import("../mcp/tokens.zig");
const usage_summary = @import("../usage/summary.zig");
const usage_quota = @import("../usage/quota.zig");
const ws = @import("ws.zig");
const usage_boot = @import("../usage/boot.zig");
const approvals = @import("../guard/approvals.zig");
const approval_events = @import("../guard/approval_events.zig");
const chat_email_mod = @import("../notify/chat_email.zig");
const sandbox = @import("../guard/sandbox.zig");
const chat_channels = @import("../chat/channels.zig");
const wake_dispatch = @import("../heartbeat/dispatch.zig");
const lesson_wakes = @import("../memory/lesson_wakes.zig");
const legacy_lesson_recovery = @import("../memory/lesson_legacy_recovery.zig");
const memory_create = @import("../memory/create_store.zig");
const memory_update = @import("../memory/update_intent.zig");
const interview_dispatch = @import("../runtimes/interview_dispatch.zig");
const policy_dispatch = @import("../runtimes/policy_dispatch.zig");
const interviews = @import("../runtimes/interview_admission.zig");
const run_recovery = @import("../runtimes/run_recovery.zig");
const guard_check = @import("../guard/check.zig");
const laya = @import("../laya/client.zig");

const RuntimeLinks = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    app: *App,
    hub: *hub_mod.Hub,
    guard_client: ?*laya.Client = null,
    approval_stream: bool = false,
    mail: ?*RuntimeMail = null,
    event_mutex: std.Io.Mutex = .init,

    fn callbacks(links: *RuntimeLinks) runtime_manager.Links {
        return .{
            .ctx = links,
            .append_event = logs_api.appendLinked,
            .on_event = publishRunEvent,
            .decide = if (links.guard_client == null) null else decideRunPermission,
            .record_usage = recordRunUsage,
            .record_quota = recordRunQuota,
            .expire_approvals = approvals.expireForRun,
            .release_run = releaseRun,
        };
    }
};

fn decideRunPermission(ctx: ?*anyopaque, decision: runtime_manager.Decision, ask: runtime_types.Ask) anyerror!runtime_types.Verdict {
    const links: *RuntimeLinks = @ptrCast(@alignCast(ctx orelse return error.MissingRuntimeLinks));
    const run = decision.run orelse return .deny;
    const client = links.guard_client orelse return .deny;
    var scratch: std.heap.ArenaAllocator = .init(links.gpa);
    defer scratch.deinit();
    return (try guard_check.checkAction(scratch.allocator(), links.app, client, run, ask, decision.options)).verdict;
}

fn configuredApprovalTimeout(env: ?*const std.process.Environ.Map) ?i64 {
    const raw = (env orelse return null).get("HARNESS_APPROVAL_TIMEOUT_MS") orelse return null;
    const value = std.fmt.parseInt(i64, raw, 10) catch return null;
    return if (value > 0 and value <= 9_007_199_254_740_991) value else null;
}

fn releaseRun(ctx: ?*anyopaque, db: sqlite.Db, run_id: []const u8) void {
    const links: *RuntimeLinks = @ptrCast(@alignCast(ctx orelse {
        std.log.err("run {s}: sealing log segments failed: MissingRuntimeLinks", .{run_id});
        return;
    }));
    _ = logs_api.sealSegments(links.gpa, links.io, db, run_id, 0) catch |err| {
        std.log.err("run {s}: sealing log segments failed: {t}", .{ run_id, err });
    };
}

fn publishRunEvent(ctx: ?*anyopaque, event: runtime_types.NewEvent) void {
    const links: *RuntimeLinks = @ptrCast(@alignCast(ctx orelse return));
    const id = event.run_id orelse return;
    var arena: std.heap.ArenaAllocator = .init(links.gpa);
    defer arena.deinit();
    if (links.mail) |mail| mail.sendRun(arena.allocator(), event);
    links.event_mutex.lockUncancelable(links.io);
    defer links.event_mutex.unlock(links.io);
    if (event.kind != .approval or !links.approval_stream) {
        const topic = std.fmt.allocPrint(arena.allocator(), "run:{s}", .{id}) catch |err| {
            std.log.warn("run {s}: realtime topic allocation failed: {t}", .{ id, err });
            return;
        };
        _ = links.hub.registry.publish(topic, .{ .event = .{ .run_id = id, .kind = @tagName(event.kind), .ts = event.ts } }) catch |err| {
            std.log.warn("run {s}: realtime event publish failed: {t}", .{ id, err });
        };
    }
    if (runtime_routes.viewJson(arena.allocator(), links.app, id)) |json| {
        if (json) |view_json| _ = links.hub.registry.publish("runs", .{ .run = .{ .view_json = view_json } }) catch |err| {
            std.log.warn("run {s}: realtime view publish failed: {t}", .{ id, err });
        };
    } else |err| {
        std.log.warn("run {s}: realtime view query failed: {t}", .{ id, err });
    }
}

fn recordRunQuota(ctx: ?*anyopaque, db: sqlite.Db, agent: []const u8, quota: runtime_types.Quota) anyerror!void {
    const links: *RuntimeLinks = @ptrCast(@alignCast(ctx orelse return error.MissingRuntimeLinks));
    try usage_quota.insertSnapshot(db, links.io, .{
        .provider = agent,
        .window = @tagName(quota.window),
        .used_percent = quota.used_percent,
        .resets_at = quota.resets_at,
        .source = "acp",
    }, ids.nowMs(links.io));
}

fn recordRunUsage(ctx: ?*anyopaque, db: sqlite.Db, run_id: []const u8, agent: []const u8, conversation_id: ?[]const u8, usage: []const runtime_types.UsageRecord) anyerror!void {
    const links: *RuntimeLinks = @ptrCast(@alignCast(ctx orelse return error.MissingRuntimeLinks));
    try usage_summary.recordUsage(links.io, db, run_id, agent, conversation_id, "acp", usage, ids.nowMs(links.io));
}

/// What a running server owns on disk. On the heap because `app` holds a mutex that must not move.
pub const Home = struct {
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    home_lock: lock.HomeLock,
    db: sqlite.Db,
    app: App,
    health: routes.Health,
    /// `PRAGMA user_version` after the migrations ran.
    schema_version: i64,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, held: *lock.Held) !*Home {
        try std.Io.Dir.cwd().createDirPath(io, path);
        var prepared = try PreparedHome.openOrdinary(gpa, io, path, held);
        defer prepared.close();
        return prepared.activate();
    }

    pub fn closeDatabaseRetainingLock(self: *Home) !ClosedHome {
        const gpa = self.gpa;
        const io = self.app.io;
        try self.home_lock.assertDirectory(self.dir);
        const canonical_path = try self.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(canonical_path);
        const canonical_dir = try std.Io.Dir.openDirAbsolute(io, canonical_path, .{});
        defer canonical_dir.close(io);
        try self.home_lock.assertDirectory(canonical_dir);
        try self.app.withLock(self.db, closeInstalledDatabase);
        self.app.deinit();
        const closed: ClosedHome = .{ .gpa = gpa, .io = io, .resources = .{
            .dir = self.dir,
            .home_lock = self.home_lock,
            .canonical_path = canonical_path,
        } };
        gpa.destroy(self);
        return closed;
    }

    fn closeInstalledDatabase(db: sqlite.Db, state: *State) !void {
        if (state.db != db.handle) return error.DatabaseUnavailable;
        try db.closeChecked();
        state.db = null;
    }

    pub fn close(self: *Home) void {
        const io = self.app.io;
        self.app.withLock({}, uninstall);
        self.app.deinit();
        self.db.close();
        self.home_lock.release();
        self.dir.close(io);
        self.gpa.destroy(self);
    }

    fn install(handle: *c.Db, state: *State) void {
        state.db = handle;
    }

    fn uninstall(_: void, state: *State) void {
        state.db = null;
    }
};

pub const PreparedHome = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    resources: ?Resources,

    const Resources = struct {
        dir: std.Io.Dir,
        home_lock: lock.HomeLock,
        db: sqlite.Db,
        canonical_path: [:0]u8,
        schema_version: i64,
    };

    pub fn openWithHeld(gpa: std.mem.Allocator, io: std.Io, path: []const u8, owner: *lock.HomeLock) !PreparedHome {
        return prepare(gpa, io, path, owner, true);
    }

    fn openOrdinary(gpa: std.mem.Allocator, io: std.Io, path: []const u8, held: *lock.Held) !PreparedHome {
        const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
        defer dir.close(io);
        var owner = try lock.acquire(io, dir, held);
        defer owner.release();
        return prepare(gpa, io, path, &owner, false);
    }

    fn prepare(gpa: std.mem.Allocator, io: std.Io, path: []const u8, owner: *lock.HomeLock, existing: bool) !PreparedHome {
        try owner.assertHeld();
        const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
        errdefer dir.close(io);
        try owner.assertDirectory(dir);
        const canonical_path = try dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(canonical_path);
        const canonical_dir = try std.Io.Dir.openDirAbsolute(io, canonical_path, .{});
        defer canonical_dir.close(io);
        try owner.assertDirectory(canonical_dir);
        const db_path = try std.fs.path.join(gpa, &.{ canonical_path, "harness.db" });
        defer gpa.free(db_path);
        const db = if (existing) try sqlite.Db.openExisting(gpa, db_path) else try sqlite.Db.open(gpa, db_path);
        errdefer if (existing) {
            db.closeChecked() catch {
                std.log.err("prepared database close could not be confirmed", .{});
                std.process.exit(1);
            };
        } else db.close();
        const schema_version = try migrate.run(db, &migrate.embedded);
        if (existing) {
            const instance = try db.prepare("SELECT id FROM instance LIMIT 1");
            defer instance.finalize();
            if (!try instance.step()) return error.MissingInstance;
            const instance_id = try instance.textAlloc(gpa, 0) orelse return error.BadInstanceId;
            defer gpa.free(instance_id);
            if (instance_id.len != ids.uuid_len) return error.BadInstanceId;
        }
        const home_lock = try owner.moveToDirectory(dir);
        return .{ .gpa = gpa, .io = io, .resources = .{
            .dir = dir,
            .home_lock = home_lock,
            .db = db,
            .canonical_path = canonical_path,
            .schema_version = schema_version,
        } };
    }

    pub fn activate(self: *PreparedHome) !*Home {
        const resources = if (self.resources) |*owned| owned else return error.PreparedHomeConsumed;
        try resources.home_lock.assertHeld();
        const home = try self.gpa.create(Home);
        errdefer self.gpa.destroy(home);
        try chat_channels.backfill(resources.db, self.io, self.gpa);
        const instance_id = try health.ensureInstance(self.gpa, self.io, resources.db);
        defer self.gpa.free(instance_id);
        if (instance_id.len != ids.uuid_len) return error.BadInstanceId;
        home.* = .{
            .gpa = self.gpa,
            .dir = resources.dir,
            .home_lock = resources.home_lock,
            .db = resources.db,
            .app = App.init(self.gpa, self.io),
            .health = undefined,
            .schema_version = resources.schema_version,
        };
        @memcpy(&home.health.instance_id, instance_id);
        home.app.withLock(home.db.handle, Home.install);
        self.gpa.free(resources.canonical_path);
        self.resources = null;
        return home;
    }

    pub fn closeDatabaseRetainingLock(self: *PreparedHome) !ClosedHome {
        const resources = if (self.resources) |*owned| owned else return error.PreparedHomeConsumed;
        try resources.home_lock.assertHeld();
        try resources.db.closeChecked();
        const closed: ClosedHome = .{ .gpa = self.gpa, .io = self.io, .resources = .{
            .dir = resources.dir,
            .home_lock = resources.home_lock,
            .canonical_path = resources.canonical_path,
        } };
        self.resources = null;
        return closed;
    }

    pub fn validateEmbedded(self: *PreparedHome, pin: @import("../selfupdate/update_wire.zig").Pin, swapping_at: u64, instance_id: []const u8) !u64 {
        const resources = if (self.resources) |*owned| owned else return error.PreparedHomeConsumed;
        try resources.home_lock.assertDirectory(resources.dir);
        const control_db = @import("../selfupdate/control_db.zig");
        try control_db.requirePin(resources.db, self.gpa, pin, "swapping", swapping_at);
        try control_db.probeABI(resources.db, self.gpa, pin, swapping_at);
        const query = try resources.db.prepare("SELECT id FROM instance");
        defer query.finalize();
        if (!try query.step() or !std.mem.eql(u8, (try query.text(0)) orelse return error.BadInstanceId, instance_id)) return error.BadInstanceId;
        if (try query.step()) return error.BadInstanceId;
        if (resources.schema_version < 0) return error.InvalidSchemaVersion;
        return @intCast(resources.schema_version);
    }

    pub fn close(self: *PreparedHome) void {
        if (self.resources) |*resources| {
            resources.db.close();
            resources.home_lock.release();
            resources.dir.close(self.io);
            self.gpa.free(resources.canonical_path);
            self.resources = null;
        }
    }
};

pub const ClosedHome = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    resources: ?Resources,

    const Resources = struct {
        dir: std.Io.Dir,
        home_lock: lock.HomeLock,
        canonical_path: [:0]u8,
    };

    pub fn homeLock(self: *ClosedHome) !*lock.HomeLock {
        const resources = if (self.resources) |*owned| owned else return error.ClosedHomeConsumed;
        try resources.home_lock.assertDirectory(resources.dir);
        return &resources.home_lock;
    }

    pub fn close(self: *ClosedHome) void {
        if (self.resources) |*resources| {
            resources.home_lock.release();
            resources.dir.close(self.io);
            self.gpa.free(resources.canonical_path);
            self.resources = null;
        }
    }
};

const PublishingOwners = struct { arena: std.mem.Allocator, owners: ?[]checkout_owners.Owner = null };
fn publishingOwners(ctx: *PublishingOwners, state: *State) !void {
    const handle = state.db orelse return error.DatabaseUnavailable;
    ctx.owners = try checkout_owners.listPublishing(.{ .handle = handle }, ctx.arena);
}
const FinishOwner = struct { arena: std.mem.Allocator, observed: checkout_owners.Owner, generation: ?i64, now: i64 };
fn finishOwner(ctx: FinishOwner, state: *State) !void {
    const handle = state.db orelse return error.DatabaseUnavailable;
    _ = try checkout_owners.finishPublication(.{ .handle = handle }, ctx.arena, ctx.observed, ctx.generation, ctx.now);
}
const ConflictOwner = struct { arena: std.mem.Allocator, observed: checkout_owners.Owner, reason: []const u8, now: i64 };
fn markOwnerConflict(ctx: ConflictOwner, state: *State) !void {
    const handle = state.db orelse return error.DatabaseUnavailable;
    _ = try checkout_owners.markConflict(.{ .handle = handle }, ctx.arena, ctx.observed, ctx.reason, ctx.now);
}

fn ensureRecoveryDir(io: std.Io, path: []const u8) !void {
    std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .directory or stat.permissions.toMode() & 0o077 != 0) return error.UnsafeGitToolingDirectory;
}

const RecoveryGit = struct {
    arena: std.heap.ArenaAllocator,
    git: private_checkout.TrustedGit,
    fn deinit(self: *RecoveryGit) void {
        self.arena.deinit();
    }
};

fn cleanupGitFailure(failure: raw_process.Failure) !void {
    var pending = failure;
    if (pending.survivor != null) {
        _ = pending.retryCleanup();
        if (pending.survivor != null) return error.GitRecoveryChildSurvived;
    }
    if (pending.cleanup_error != null) return error.GitRecoveryCleanupUnconfirmed;
}

fn fixtureGit(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, home: []const u8, args: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "/usr/bin/git");
    try argv.appendSlice(arena, args);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", home);
    try env.put("TMPDIR", home);
    try env.put("LANG", "C");
    try env.put("LC_ALL", "C");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_COUNT", "0");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_PAGER", "cat");
    const outcome = raw_process.run(gpa, io, .{ .argv = argv.items, .cwd = home, .env = &env, .stdout_limit = 4096, .stderr_limit = 4096, .timeout = .{ .raw = .fromMilliseconds(5000), .clock = .awake } });
    const run = switch (outcome) {
        .completed => |result| result,
        .failed => |failure| {
            try cleanupGitFailure(failure);
            return error.FixtureGitFailed;
        },
    };
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    if (run.term != .exited or run.term.exited != 0) return error.FixtureGitFailed;
    return try arena.dupe(u8, std.mem.trimEnd(u8, run.stdout, "\r\n"));
}

fn recoveryGit(gpa: std.mem.Allocator, io: std.Io, home_path: []const u8) !RecoveryGit {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try std.fs.path.join(arena, &.{ home_path, ".git-tooling" });
    try ensureRecoveryDir(io, root);
    const git_home = try std.fs.path.join(arena, &.{ root, "home" });
    const xdg = try std.fs.path.join(arena, &.{ root, "xdg" });
    const temp = try std.fs.path.join(arena, &.{ root, "tmp" });
    const template = try std.fs.path.join(arena, &.{ root, "empty-template" });
    try ensureRecoveryDir(io, git_home);
    try ensureRecoveryDir(io, xdg);
    try ensureRecoveryDir(io, temp);
    try ensureRecoveryDir(io, template);
    const executable = "/usr/bin/git";
    const upload_candidates = [_][]const u8{ "/usr/bin/git-upload-pack", "/usr/libexec/git-core/git-upload-pack" };
    var upload: ?[]const u8 = null;
    for (upload_candidates) |candidate| {
        std.Io.Dir.cwd().access(io, candidate, .{}) catch continue;
        upload = candidate;
        break;
    }
    const upload_pack = upload orelse return error.TrustedGitUnavailable;
    var probe_env = std.process.Environ.Map.init(gpa);
    defer probe_env.deinit();
    try probe_env.put("PATH", "/usr/bin:/bin");
    try probe_env.put("HOME", git_home);
    try probe_env.put("XDG_CONFIG_HOME", xdg);
    try probe_env.put("TMPDIR", temp);
    try probe_env.put("LANG", "C");
    try probe_env.put("LC_ALL", "C");
    try probe_env.put("GIT_CONFIG_NOSYSTEM", "1");
    try probe_env.put("GIT_CONFIG_SYSTEM", "/dev/null");
    try probe_env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try probe_env.put("GIT_CONFIG_COUNT", "0");
    try probe_env.put("GIT_TERMINAL_PROMPT", "0");
    try probe_env.put("GIT_PAGER", "cat");
    try probe_env.put("GIT_ALLOW_PROTOCOL", "file");
    const argv = [_][]const u8{ executable, "--exec-path" };
    const probe = raw_process.run(gpa, io, .{ .argv = &argv, .cwd = git_home, .env = &probe_env, .stdout_limit = 4096, .stderr_limit = 4096, .timeout = .{ .raw = .fromMilliseconds(5000), .clock = .awake } });
    const run = switch (probe) {
        .completed => |result| result,
        .failed => |failure| {
            try cleanupGitFailure(failure);
            return error.TrustedGitUnavailable;
        },
    };
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    if (run.term != .exited or run.term.exited != 0) return error.TrustedGitUnavailable;
    const probed_exec_path = std.mem.trim(u8, run.stdout, "\r\n");
    if (probed_exec_path.len == 0 or probed_exec_path[0] != '/') return error.TrustedGitUnavailable;
    const exec_path = try arena.dupe(u8, probed_exec_path);
    return .{ .arena = arena_state, .git = .{ .executable = executable, .upload_pack = upload_pack, .exec_path = exec_path, .home = git_home, .xdg_config_home = xdg, .temp_dir = temp, .template_dir = template } };
}

fn conflictReason(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.SourceReferenceConflict => "source-reference-conflict",
        error.InvalidCheckoutOwner => "invalid-checkout-owner",
        error.UnsupportedSourceRepository => "unsupported-source-repository",
        else => null,
    };
}

fn recoverPrivateGit(app: *App, gpa: std.mem.Allocator, io: std.Io, home_path: []const u8, git_override: ?private_checkout.TrustedGit) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: PublishingOwners = .{ .arena = arena };
    try app.withLock(&ctx, publishingOwners);
    const owners = ctx.owners orelse return;
    if (owners.len == 0) return;
    const canonical_home = std.Io.Dir.cwd().realPathFileAlloc(io, home_path, arena) catch |err| {
        std.log.warn("private Git publication recovery deferred: Harness home could not be canonicalized ({t})", .{err});
        return;
    };
    var recovery_git = if (git_override == null) recoveryGit(gpa, io, canonical_home) catch |err| {
        if (err == error.GitRecoveryChildSurvived or err == error.GitRecoveryCleanupUnconfirmed) return err;
        std.log.warn("private Git publication recovery deferred: trusted Git context unavailable ({t})", .{err});
        return;
    } else null;
    defer if (recovery_git) |*owned| owned.deinit();
    const git = git_override orelse recovery_git.?.git;
    for (owners) |owner| {
        const input: private_checkout.FilesystemContextInput = .{ .canonical_home = canonical_home, .source_worktree = owner.canonicalSourceRepo, .source_git_dir = owner.sourceGitDir, .protected_roots = &.{}, .owner_id = owner.ownerId, .trusted_git = git };
        const imported = private_checkout.importPendingOwned(gpa, io, input, owner) catch |err| {
            if (conflictReason(err)) |reason| {
                const conflict: ConflictOwner = .{ .arena = arena, .observed = owner, .reason = reason, .now = ids.nowMs(io) };
                app.withLock(conflict, markOwnerConflict) catch |db_err| std.log.warn("private Git conflict record deferred for owner {s}: {t}", .{ owner.ownerId, db_err });
            } else std.log.warn("private Git recovery deferred for owner {s}: {t}", .{ owner.ownerId, err });
            continue;
        };
        if (imported == .failed) {
            try cleanupGitFailure(imported.failed);
            std.log.warn("private Git recovery deferred for owner {s}: Git import failed", .{owner.ownerId});
            continue;
        }
        const published = private_checkout.publishPinnedOwned(gpa, io, input, owner) catch |err| {
            if (conflictReason(err)) |reason| {
                const conflict: ConflictOwner = .{ .arena = arena, .observed = owner, .reason = reason, .now = ids.nowMs(io) };
                app.withLock(conflict, markOwnerConflict) catch |db_err| std.log.warn("private Git conflict record deferred for owner {s}: {t}", .{ owner.ownerId, db_err });
            } else std.log.warn("private Git recovery deferred for owner {s}: {t}", .{ owner.ownerId, err });
            continue;
        };
        if (published == .failed) {
            try cleanupGitFailure(published.failed);
            std.log.warn("private Git recovery deferred for owner {s}: Git publication failed", .{owner.ownerId});
            continue;
        }
        const finished: FinishOwner = .{ .arena = arena, .observed = owner, .generation = owner.publicationGeneration, .now = ids.nowMs(io) };
        app.withLock(finished, finishOwner) catch |err| std.log.warn("private Git publication finalize deferred for owner {s}: {t}", .{ owner.ownerId, err });
    }
}

fn pruneDesktopRequests(app: *App) void {
    while (true) {
        app.io.sleep(.fromMilliseconds(60_000), .awake) catch return;
        _ = desktop_requests.pruneExpired(app, null) catch |err| std.log.warn("desktop authorization expiry sweep failed: {t}", .{err});
    }
}

/// Everything `harness serve` does after the configuration is read. Returns after the listener
/// has stopped and the lock is released.
const FreshLinuxConfig = struct {
    source: []const u8,
    agent_home: []const u8,
    codex_adapter: []const u8,
    mcp_stdio: []const u8,
    srt: []const u8,
    git: private_checkout.TrustedGit,
    assignment: ?runtime_manager.WakeAssignment = null,
    interview: ?runtime_manager.InterviewScope = null,
    policy: ?runtime_manager.InterviewScope = null,
};

fn trustedFreshPath(arena: std.mem.Allocator, io: std.Io, path: []const u8, directory: bool) !void {
    try private_checkout.validateAbsolutePath(path);
    if (path.len == 1) return error.InvalidFreshLinuxPath;
    const canonical = try std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena);
    if (!std.mem.eql(u8, path, canonical)) return error.InvalidFreshLinuxPath;
    const info = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (info.kind != (if (directory) std.Io.File.Kind.directory else .file) or
        info.permissions.toMode() & 0o022 != 0) return error.InvalidFreshLinuxPath;
    if (!directory) try std.Io.Dir.accessAbsolute(io, path, .{ .execute = true, .follow_symlinks = false });
}

fn loadFreshLinux(arena: std.mem.Allocator, io: std.Io, home_path: []const u8, options: server.Options) !?runtime_manager.FreshLinux {
    if (!@import("build_options").fresh_linux_runs) return null;
    const env = options.env orelse return null;
    const configured = env.get("HARNESS_FRESH_LINUX_RUN") orelse return null;
    if (builtin.os.tag != .linux or std.c.geteuid() == 0 or options.port == 0 or options.trust_proxy or
        !std.mem.eql(u8, options.host, "127.0.0.1") or
        std.mem.eql(u8, env.get("HARNESS_TEST") orelse "", "1")) return error.InvalidFreshLinuxService;
    const config = try std.json.parseFromSliceLeaky(FreshLinuxConfig, arena, configured, .{});
    if (config.assignment) |scope| {
        if (scope.member_id.len == 0 or scope.project_id.len == 0) return error.InvalidWakeAssignment;
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(io, home_path, arena);
    try trustedFreshPath(arena, io, home, true);
    const isolated = [_]?runtime_manager.InterviewScope{ config.interview, config.policy };
    const invalid_scope = [_]anyerror{ error.InvalidFreshLinuxInterview, error.InvalidFreshLinuxPolicy };
    for (isolated, invalid_scope) |configured_scope, invalid| if (configured_scope) |scope| {
        if (scope.org_id.len == 0 or (scope.revision.len != 40 and scope.revision.len != 64)) return invalid;
        for (scope.revision) |ch| {
            if (!std.ascii.isDigit(ch) and (ch < 'a' or ch > 'f')) return invalid;
        }
        try trustedFreshPath(arena, io, scope.source, true);
        for ([_][]const u8{ home, config.source, config.agent_home, scope.source }) |path| {
            if (sandbox.overlapsCandidateSystemPaths(path)) return invalid;
        }
        for ([_][]const u8{ home, config.source, config.agent_home, config.git.exec_path, config.git.home, config.git.xdg_config_home, config.git.temp_dir, config.git.template_dir }) |path| {
            if (private_checkout.overlaps(path, scope.source)) return invalid;
        }
    };
    if (config.interview) |interview| if (config.policy) |policy| {
        if (private_checkout.overlaps(interview.source, policy.source)) return error.InvalidFreshLinuxPolicy;
    };
    for ([_][]const u8{ config.source, config.agent_home, config.git.exec_path, config.git.home, config.git.xdg_config_home, config.git.temp_dir, config.git.template_dir }) |path| {
        try trustedFreshPath(arena, io, path, true);
    }
    for ([_][]const u8{ config.codex_adapter, config.mcp_stdio, config.srt, config.git.executable }) |path| {
        try trustedFreshPath(arena, io, path, false);
        if (private_checkout.overlaps(path, home) or private_checkout.overlaps(path, config.source) or
            private_checkout.overlaps(path, config.agent_home)) return error.InvalidFreshLinuxPath;
        for (isolated, invalid_scope) |configured_scope, invalid| if (configured_scope) |scope| {
            if (private_checkout.overlaps(path, scope.source)) return invalid;
        };
    }
    try config.git.validate();
    if (private_checkout.overlaps(config.agent_home, home) or private_checkout.overlaps(config.agent_home, config.source) or
        private_checkout.overlaps(config.source, home)) return error.InvalidFreshLinuxPath;
    var path_parts = std.mem.splitScalar(u8, env.get("PATH") orelse return error.InvalidFreshLinuxPath, ':');
    while (path_parts.next()) |path| {
        try trustedFreshPath(arena, io, path, true);
        if (private_checkout.overlaps(path, config.source) or private_checkout.overlaps(path, home) or
            private_checkout.overlaps(path, config.agent_home)) return error.InvalidFreshLinuxPath;
        for (isolated, invalid_scope) |configured_scope, invalid| if (configured_scope) |scope| {
            if (private_checkout.overlaps(path, scope.source)) return invalid;
        };
    }
    return .{
        .home = home,
        .source = config.source,
        .user_home = config.agent_home,
        .agent_id = "codex",
        .agent_executable = config.codex_adapter,
        .srt = config.srt,
        .git = config.git,
        .mcp_stdio = config.mcp_stdio,
        .assignment = config.assignment,
        .interview = config.interview,
        .policy = config.policy,
    };
}

const InterviewPaths = struct { arena: std.mem.Allocator, io: std.Io, scope: runtime_manager.InterviewScope };
fn interviewProjectPaths(db: sqlite.Db, args: InterviewPaths) !void {
    if (!try codes.exists(db, "SELECT 1 FROM orgs WHERE id = ?", &.{.{ .text = args.scope.org_id }})) return error.InvalidFreshLinuxInterview;
    for (try interviews.projectPaths(db, args.arena)) |path| {
        try private_checkout.validateAbsolutePath(path);
        if (private_checkout.overlaps(path, args.scope.source) or sandbox.overlapsCandidateSystemPaths(path))
            return error.InvalidFreshLinuxInterview;
        const canonical = std.Io.Dir.realPathFileAbsoluteAlloc(args.io, path, args.arena) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.BadPathName => continue,
            else => return err,
        };
        if (private_checkout.overlaps(canonical, args.scope.source) or sandbox.overlapsCandidateSystemPaths(canonical))
            return error.InvalidFreshLinuxInterview;
    }
}

fn inspectInterviewSource(app: *App, arena: std.mem.Allocator, config: runtime_manager.FreshLinux, scope: runtime_manager.InterviewScope) !void {
    try codes.run(app, InterviewPaths{ .arena = arena, .io = app.io, .scope = scope }, interviewProjectPaths);
    const unused_owner = ids.uuidV7(app.io);
    switch (try private_checkout.inspectInterviewSource(arena, app.gpa, app.io, .{
        .canonical_home = config.home,
        .source_worktree = scope.source,
        .source_git_dir = try std.fs.path.join(arena, &.{ scope.source, ".git" }),
        .protected_roots = &.{ config.user_home, config.source },
        .owner_id = &unused_owner,
        .trusted_git = config.git,
        .interview_revision = scope.revision,
    })) {
        .proposed => {},
        .failed => |failure| {
            try cleanupGitFailure(failure);
            return error.InvalidFreshLinuxInterview;
        },
    }
}

const WakeListener = struct {
    previous: server.OnListening,
    pool: *std.Io.Group,
    runs: *runtime_manager.Manager,
    assignment: ?wake_dispatch.Config,
    interview: ?interview_dispatch.Config,
    policy: ?policy_dispatch.Config,

    fn ready(ctx: *anyopaque, port: u16, out: *std.Io.Writer) anyerror!void {
        const listener: *WakeListener = @ptrCast(@alignCast(ctx));
        try listener.previous.call(listener.previous.ctx, port, out);
        if (listener.assignment) |assignment|
            try listener.pool.concurrent(listener.runs.io, wake_dispatch.run, .{ listener.runs, assignment });
        if (listener.interview) |interview|
            try listener.pool.concurrent(listener.runs.io, interview_dispatch.run, .{ listener.runs, interview });
        if (listener.policy) |policy|
            try listener.pool.concurrent(listener.runs.io, policy_dispatch.run, .{ listener.runs, policy });
    }

    fn stop(ctx: *anyopaque) void {
        const listener: *WakeListener = @ptrCast(@alignCast(ctx));
        listener.pool.cancel(listener.runs.io);
        if (listener.previous.before_stop) |previous_stop| previous_stop(listener.previous.ctx);
    }
};

const tunnel_service = @import("../tunnel/service.zig");
const RuntimeMail = struct {
    dispatcher: *chat_email_mod.Dispatcher,
    origin: ?[]const u8,
    tunnel: *tunnel_service.Service,
    previous: server.OnListening,
    bound: std.Io.Event = .unset,
    port: u16 = 0,

    fn ready(ctx: *anyopaque, port: u16, out: *std.Io.Writer) anyerror!void {
        const self: *RuntimeMail = @ptrCast(@alignCast(ctx));
        self.port = port;
        self.bound.set(self.dispatcher.app.io);
        try self.previous.call(self.previous.ctx, port, out);
    }

    fn stop(ctx: *anyopaque) void {
        const self: *RuntimeMail = @ptrCast(@alignCast(ctx));
        if (self.previous.before_stop) |before_stop| before_stop(self.previous.ctx);
    }

    fn originFor(self: *RuntimeMail, arena: std.mem.Allocator) ![]const u8 {
        if (self.origin) |configured| return configured;
        var buf: [@import("../tunnel/config.zig").origin_capacity]u8 = undefined;
        if (self.tunnel.originInto(&buf)) |origin| return arena.dupe(u8, origin);
        return enroll.originOf(arena, null, self.port);
    }

    fn sendApproval(ctx: *anyopaque, arena: std.mem.Allocator, view: approvals.View) void {
        const self: *RuntimeMail = @ptrCast(@alignCast(ctx));
        self.bound.wait(self.dispatcher.app.io) catch return;
        const origin = self.originFor(arena) catch |err| {
            std.log.warn("approval email origin: {t}", .{err});
            return;
        };
        self.dispatcher.approval(arena, origin, view);
    }

    fn sendRun(self: *RuntimeMail, arena: std.mem.Allocator, event: runtime_types.NewEvent) void {
        if (event.kind != .run or !std.mem.startsWith(u8, event.body orelse "", "blocked") or !self.bound.isSet()) return;
        const origin = self.originFor(arena) catch |err| {
            std.log.warn("blocked run email origin: {t}", .{err});
            return;
        };
        self.dispatcher.runEvent(arena, origin, event);
    }
};

const StartupControlConfig = struct {
    socket: []const u8,
    epoch: []const u8,
    generation: u64,
};

fn startupControlConfig(env: ?*const std.process.Environ.Map, parent: ?std.posix.pid_t) !?StartupControlConfig {
    if (builtin.os.tag != .macos) return null;
    const environment = env orelse return null;
    const socket_path = environment.get("HARNESS_EMBEDDED_CONTROL_SOCKET");
    const epoch = environment.get("HARNESS_EMBEDDED_CONTROL_EPOCH");
    const generation_text = environment.get("HARNESS_EMBEDDED_CONTROL_GENERATION");
    if (socket_path == null and epoch == null and generation_text == null) return null;
    const configured_parent = parent orelse return error.InvalidEmbeddedControlParent;
    if (configured_parent <= 1 or configured_parent != std.posix.getppid()) return error.InvalidEmbeddedControlParent;
    const path = socket_path orelse return error.IncompleteEmbeddedControl;
    const epoch_value = epoch orelse return error.IncompleteEmbeddedControl;
    const raw_generation = generation_text orelse return error.IncompleteEmbeddedControl;
    if (path.len == 0 or path.len >= 104 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return error.InvalidPath;
    try control_startup.validateEpoch(epoch_value);
    if (raw_generation.len == 0) return error.InvalidGeneration;
    for (raw_generation) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidGeneration;
    const generation = std.fmt.parseInt(u64, raw_generation, 10) catch return error.InvalidGeneration;
    if (generation == 0 or generation > control_startup.max_integer) return error.InvalidGeneration;
    return .{ .socket = path, .epoch = epoch_value, .generation = generation };
}

fn connectStartupControl(gpa: std.mem.Allocator, io: std.Io, env: ?*const std.process.Environ.Map, parent: ?std.posix.pid_t) !?control_startup.Connection {
    const configured = try startupControlConfig(env, parent) orelse return null;
    var connection = try control_startup.connect(io, gpa, configured.socket, configured.epoch, configured.generation);
    errdefer connection.close();
    try connection.hello(health.version, if (build_options.running_commit.len == 0) null else build_options.running_commit);
    return connection;
}

pub fn serveHome(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_path: []const u8,
    options: server.Options,
    held: *lock.Held,
    out: *std.Io.Writer,
) !void {
    return serveHomeWithRecoveryTools(gpa, io, home_path, options, held, out, null);
}

fn serveHomeWithRecoveryTools(
    gpa: std.mem.Allocator,
    io: std.Io,
    home_path: []const u8,
    options: server.Options,
    held: *lock.Held,
    out: *std.Io.Writer,
    git_override: ?private_checkout.TrustedGit,
) !void {
    var startup_control = if (options.startup_control == null) try connectStartupControl(gpa, io, options.env, options.embedded_parent_pid) else null;
    defer if (startup_control) |*connection| connection.close();
    const home = try Home.open(gpa, io, home_path, held);
    defer home.close();
    var wired = options;
    if (startup_control) |*connection| wired.startup_control = connection;
    return runActivatedHome(gpa, io, home_path, home, wired, out, git_override, false);
}

pub fn serveActivatedHome(gpa: std.mem.Allocator, io: std.Io, home_path: []const u8, home: *Home, options: server.Options, out: *std.Io.Writer) !void {
    if (options.manager != null or options.hub != null) return error.ExternalServiceOwner;
    return runActivatedHome(gpa, io, home_path, home, options, out, null, true);
}

fn runActivatedHome(gpa: std.mem.Allocator, io: std.Io, home_path: []const u8, home: *Home, options: server.Options, out: *std.Io.Writer, git_override: ?private_checkout.TrustedGit, checked_shutdown: bool) !void {
    try home.home_lock.assertDirectory(home.dir);
    try @import("../federation/pair_routes.zig").importDeployInvite(&home.app, home_path);
    const deploy = @import("../deploy/request_run.zig");
    var deploy_home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const deploy_home = deploy_home_buf[0..try home.dir.realPath(io, &deploy_home_buf)];
    try deploy.recover(&home.app, deploy_home);
    if (!checked_shutdown) try @import("../selfupdate/recovery.zig").recover(&home.app, deploy_home);
    try recoverPrivateGit(&home.app, gpa, io, home_path, git_override);
    var fresh_arena: std.heap.ArenaAllocator = .init(gpa);
    defer fresh_arena.deinit();
    const fresh_linux = try loadFreshLinux(fresh_arena.allocator(), io, home_path, options);
    if (fresh_linux) |config| if (config.interview) |scope|
        try inspectInterviewSource(&home.app, fresh_arena.allocator(), config, scope);
    if (fresh_linux) |config| if (config.policy) |scope| {
        inspectInterviewSource(&home.app, fresh_arena.allocator(), config, scope) catch |err| switch (err) {
            error.InvalidFreshLinuxInterview, error.InvalidInterviewSource => return error.InvalidFreshLinuxPolicy,
            else => return err,
        };
    };
    var usage = if (options.env) |env| try usage_boot.Lifecycle.start(gpa, io, &home.app, env, home_path) else null;
    defer if (usage) |lifecycle| lifecycle.stop();
    var session_auth = auth.SessionAuth.init(&home.app, options.origin);
    var limiter = auth.RateLimiter.init(gpa, &home.app, options.trust_proxy);
    defer limiter.deinit();
    var first_run: enroll.FirstRun = .{ .app = &home.app, .gpa = gpa, .configured_origin = options.origin };
    var tunnel = tunnel_service.Service.init(gpa, io, home_path, options.env);
    defer tunnel.deinit();
    var wired = options;
    wired.tunnel = &tunnel;
    var smtp_owner = @import("../notify/smtp_worker.zig").Owner.init(gpa, io);
    if (checked_shutdown) wired.smtp_owner = &smtp_owner;
    wired.on_listening = options.on_listening orelse first_run.hook();
    wired.authenticator = options.authenticator orelse session_auth.authenticator();
    wired.throttle = options.throttle orelse limiter.throttle();
    // Every way of signing in ends with the personal org; the hook is the orgs slice's.
    const previous_hook = codes.personal_org_hook;
    codes.personal_org_hook = orgs_repo.personalOrgHook;
    defer codes.personal_org_hook = previous_hook;
    var socket_access = ws.Wiring.init(&home.app, &session_auth);
    var hub = hub_mod.Hub.init(gpa, io, socket_access.access(), .{});
    defer hub.deinit();
    try hub.start();
    wired.hub = options.hub orelse &hub;
    var chat_email: chat_email_mod.Dispatcher = .{
        .app = &home.app,
        .keys = if (wired.agents) |agents_ctx| &agents_ctx.keys else null,
        .test_mode = if (wired.agents) |agents_ctx| std.mem.eql(u8, agents_ctx.env.get("HARNESS_TEST") orelse "", "1") else false,
        .smtp_owner = wired.smtp_owner,
    };
    var runtime_mail: RuntimeMail = .{ .dispatcher = &chat_email, .origin = options.origin, .tunnel = &tunnel, .previous = wired.on_listening.? };
    wired.on_listening = .{ .ctx = &runtime_mail, .call = RuntimeMail.ready, .before_stop = RuntimeMail.stop };
    var approval_stream: approval_events.Stream = .{
        .app = &home.app,
        .registry = &wired.hub.?.registry,
        .pending = .{ .ctx = &runtime_mail, .send = RuntimeMail.sendApproval },
    };
    try approval_stream.start();
    defer approval_stream.stop();
    wired.home = home_path;
    var deploy_runner: deploy.Runner = .{ .home = deploy_home };
    defer deploy_runner.jobs.cancel(io);
    wired.deploy_runner = &deploy_runner;
    var empty_environment = std.process.Environ.Map.init(gpa);
    defer empty_environment.deinit();
    const selfupdate = @import("../selfupdate/request_run.zig");
    var selfupdate_runner = selfupdate.Runner.init(gpa, io, &home.app, options.env orelse &empty_environment, .{
        .home = deploy_home,
        .host = options.host,
        .port = options.port,
        .origin = options.origin,
        .trust_proxy = options.trust_proxy,
        .embedded_parent_pid = options.embedded_parent_pid,
    }, &home.health.instance_id);
    selfupdate_runner.embedded_updates = options.embedded_updates;
    defer selfupdate_runner.deinit() catch |err| {
        std.log.err("selfupdate ownership remains unresolved at shutdown: {t}", .{err});
        std.process.exit(1);
    };
    defer selfupdate_runner.shutdown() catch |err| {
        std.log.err("selfupdate shutdown could not be confirmed: {t}", .{err});
        std.process.exit(1);
    };
    wired.selfupdate_runner = &selfupdate_runner;
    var sweeps: std.Io.Group = .init;
    defer sweeps.cancel(io);
    try sweeps.concurrent(io, approvals.sweepLoop, .{&home.app});
    if (!builtin.is_test and if (options.env) |env| !std.mem.eql(u8, env.get("HARNESS_TEST") orelse "", "1") else true) {
        sweeps.concurrent(io, @import("../router/registry.zig").refreshLoop, .{&home.app}) catch |err|
            std.log.warn("could not start model registry refresh: {t}", .{err});
    }
    _ = try desktop_requests.pruneExpired(&home.app, null);
    try sweeps.concurrent(io, pruneDesktopRequests, .{&home.app});
    const triage = try task_triage.Service.init(gpa, io, &home.app, if (options.env) |env| env.get("OLLAYA_URL") else null);
    defer triage.deinit();
    defer triage.stopAndDrain() catch |err| failCheckedDrain(err);
    wired.triage = triage;
    var link_context: RuntimeLinks = .{
        .gpa = gpa,
        .io = io,
        .app = &home.app,
        .hub = wired.hub.?,
        .guard_client = if (fresh_linux == null) null else &triage.client,
        .approval_stream = true,
        .mail = &runtime_mail,
    };
    var owned_manager: ?runtime_manager.Manager = null;
    defer if (owned_manager) |*manager| {
        if (checked_shutdown) stopOwnedRuntimeChecked(io, manager) catch |err| failCheckedDrain(err) else stopOwnedRuntime(io, manager);
    };
    if (options.manager) |external| {
        wired.manager = external;
    } else if (options.agents) |agent_ctx| {
        owned_manager = runtime_manager.Manager.init(&home.app, link_context.callbacks(), agent_ctx.env);
        owned_manager.?.fresh_linux = fresh_linux;
        owned_manager.?.callback_hub = wired.hub;
        owned_manager.?.approval_timeout_ms = configuredApprovalTimeout(wired.env);
        wired.manager = &owned_manager.?;
    }
    {
        var memory_arena = std.heap.ArenaAllocator.init(gpa);
        defer memory_arena.deinit();
        memory_create.recover(&home.app, home_path, memory_arena.allocator()) catch |err| {
            std.log.warn("could not recover pending memory creates: {t}", .{err});
        };
        memory_update.recover(home.db, memory_arena.allocator(), io, home.dir) catch |err| {
            std.log.warn("could not recover pending memory updates: {t}", .{err});
        };
        legacy_lesson_recovery.recover(&home.app, home_path, memory_arena.allocator()) catch |err| {
            std.log.warn("could not recover legacy lesson links: {t}", .{err});
        };
        lesson_wakes.recover(&home.app, memory_arena.allocator()) catch |err| {
            std.log.warn("could not recover pending lesson reviews: {t}", .{err});
        };
    }
    var wake_tasks: std.Io.Group = .init;
    defer wake_tasks.cancel(io);
    var wake_listener: WakeListener = undefined;
    var pending_recovery: ?run_recovery.Startup = null;
    if (owned_manager) |*runs| {
        if (runs.fresh_linux != null) {
            const recovered = try run_recovery.atStartup(runs, fresh_arena.allocator());
            if (recovered.pending.items.len != 0) pending_recovery = recovered;
            if (recovered.stats.deferred > 0) std.log.warn("startup could not verify {d} interrupted sandbox runs", .{recovered.stats.deferred});
        }
    }
    if (fresh_linux) |config| if (config.assignment != null or config.interview != null or config.policy != null) {
        const runs = if (owned_manager != null) &owned_manager.? else return error.InvalidWakeAssignment;
        const agent = agent_specs.find(options.agents.?.specs, config.agent_id) orelse return error.InvalidWakeAssignment;
        if (agent.mode_option == null) return error.InvalidWakeAssignment;
        const spec = try runtime_routes.launchSpec(fresh_arena.allocator(), agent, config.agent_executable);
        wake_listener = .{
            .previous = wired.on_listening.?,
            .pool = &wake_tasks,
            .runs = runs,
            .assignment = if (config.assignment) |assignment| .{
                .scope = assignment,
                .source = config.source,
                .spec = spec,
            } else null,
            .interview = if (config.interview) |scope| .{ .scope = scope, .spec = spec } else null,
            .policy = if (config.policy) |scope| .{ .scope = scope, .spec = spec } else null,
        };
        wired.on_listening = .{ .ctx = &wake_listener, .call = WakeListener.ready, .before_stop = WakeListener.stop };
    };
    var recovery_tasks: std.Io.Group = .init;
    defer recovery_tasks.cancel(io);
    if (pending_recovery) |recovered| {
        const runs = &owned_manager.?;
        try recovery_tasks.concurrent(io, run_recovery.monitor, .{ runs, recovered });
    }
    try sweeps.concurrent(io, @import("../federation/lease_routes.zig").sweepLoop, .{ &home.app, wired.hub.? });
    const pull_enabled = if (options.env) |env|
        !std.mem.eql(u8, env.get("HARNESS_TEST") orelse "", "1") or
            std.mem.eql(u8, env.get("HARNESS_TEST_FEDERATION_PULL") orelse "", "1")
    else
        true;
    if (!builtin.is_test) if (wired.agents) |agents_ctx| {
        var sweep_arena = std.heap.ArenaAllocator.init(gpa);
        defer sweep_arena.deinit();
        @import("../notify/targets.zig").sweepOrphanAliases(&home.app, &agents_ctx.keys, sweep_arena.allocator()) catch |err|
            std.log.warn("notification secret cleanup failed: {t}", .{err});
        const copy_lease = @import("../federation/copy_lease.zig");
        const lease_ctx: copy_lease.Context = .{ .store = &agents_ctx.keys, .home = home_path, .instance_id = home.health.instance_id };
        try sweeps.concurrent(io, copy_lease.loop, .{ &home.app, lease_ctx });
        if (pull_enabled) try sweeps.concurrent(io, @import("../federation/pull_board.zig").loop, .{ &home.app, &agents_ctx.keys, home_path, &home.health.instance_id, wired.hub.? });
    };
    const email_config = @import("../notify/email_config.zig");
    var email_context: email_config.SignInDelivery = .{
        .app = &home.app,
        .keys = if (wired.agents) |agents_ctx| &agents_ctx.keys else null,
        .development_console = if (wired.env) |env| std.mem.eql(u8, env.get("NODE_ENV") orelse "", "development") else false,
        .smtp_owner = wired.smtp_owner,
    };
    var email_queue = auth_routes.EmailQueue.init(.{ .ctx = &email_context, .send_fn = email_config.SignInDelivery.send });
    wired.email_delivery = &email_queue;
    wired.chat_email = &chat_email;
    var serve_error: ?anyerror = null;
    server.run(gpa, io, &home.app, home.health, wired, out) catch |err| {
        serve_error = err;
    };
    if (checked_shutdown) {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        wake_tasks.cancel(io);
        recovery_tasks.cancel(io);
        sweeps.cancel(io);
        if (usage) |lifecycle| {
            lifecycle.stop();
            usage = null;
        }
        approval_stream.stopChecked() catch |err| failCheckedDrain(err);
        triage.stopAndDrain() catch |err| failCheckedDrain(err);
        if (owned_manager) |*manager| {
            stopOwnedRuntimeChecked(io, manager) catch |err| failCheckedDrain(err);
            owned_manager = null;
        }
        deploy_runner.shutdownChecked(io) catch |err| failCheckedDrain(err);
        selfupdate_runner.shutdown() catch |err| failCheckedDrain(err);
        tunnel.shutdownChecked() catch |err| failCheckedDrain(err);
        smtp_owner.closeAdmission();
        email_queue.shutdown(io);
        chat_email.shutdown();
        smtp_owner.shutdownChecked() catch |err| failCheckedDrain(err);
        if (wired.agents) |agents_ctx| agents_ctx.shutdownChecked() catch |err| failCheckedDrain(err);
        if (serve_error) |err| return err;
        return;
    }
    tunnel.shutdown() catch |err| {
        std.log.warn("tunnel shutdown could not be confirmed: {t}", .{err});
        if (serve_error == null) serve_error = err;
    };
    if (wired.agents) |agents_ctx| agents_ctx.stopLogins();
    email_queue.shutdown(io);
    chat_email.shutdown();
    deploy_runner.jobs.cancel(io);
    try selfupdate_runner.shutdown();
    recovery_tasks.cancel(io);
    if (owned_manager != null and owned_manager.?.fresh_linux != null) {
        stopOwnedRuntime(io, &owned_manager.?);
        owned_manager = null;
    }
    triage.stopAndDrain() catch |err| {
        std.log.err("task triage worker did not join; exiting before freeing its resources: {t}", .{err});
        std.process.exit(1);
    };
    if (owned_manager) |*manager| {
        stopOwnedRuntime(io, manager);
        owned_manager = null;
    }
    if (serve_error) |err| return err;
}

fn failCheckedDrain(cause: anyerror) noreturn {
    std.log.err("serving cleanup could not be confirmed: {t}", .{cause});
    std.process.exit(1);
}

fn stopOwnedRuntimeChecked(io: std.Io, manager: *runtime_manager.Manager) !void {
    _ = io;
    try manager.shutdown(5000);
    try manager.waitIdle();
    manager.deinit();
}

fn stopOwnedRuntime(io: std.Io, manager: *runtime_manager.Manager) void {
    if (manager.fresh_linux != null) {
        retryFreshRuntimeShutdown(io, manager);
    } else {
        manager.shutdown(5000) catch |err| {
            std.log.err("runtime shutdown failed; exiting before freeing resources in use by live work: {t}", .{err});
            std.process.exit(1);
        };
    }
    manager.waitIdle() catch |err| {
        std.log.err("runtime tasks did not join; exiting before freeing resources in use by live work: {t}", .{err});
        std.process.exit(1);
    };
    manager.deinit();
}

fn retryFreshRuntimeShutdown(io: std.Io, manager: anytype) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var grace_ms: i64 = 5000;
    while (true) {
        manager.shutdown(grace_ms) catch |err| {
            std.log.warn("runtime shutdown remains unresolved; retrying: {t}", .{err});
            io.sleep(.fromMilliseconds(100), .awake) catch unreachable;
            grace_ms = 0;
            continue;
        };
        return;
    }
}

fn hasIndexHtml(io: std.Io, gpa: std.mem.Allocator, dir: []const u8) bool {
    const probe = std.fs.path.join(gpa, &.{ dir, "index.html" }) catch return false;
    defer gpa.free(probe);
    std.Io.Dir.cwd().access(io, probe, .{}) catch return false;
    return true;
}

fn resolveUiDistForDir(gpa: std.mem.Allocator, io: std.Io, base_dir: ?[]const u8, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("HARNESS_UI_DIST")) |configured| {
        if (configured.len > 0) return try gpa.dupe(u8, configured);
    }
    const dir = base_dir orelse return null;
    const rels = [_][]const u8{
        "ui",
        "../ui",
        "../Resources/ui",
        "../share/harness/ui",
        "../../../ui/dist",
    };
    for (rels) |rel| {
        const candidate = try std.fs.path.resolve(gpa, &.{ dir, rel });
        if (hasIndexHtml(io, gpa, candidate)) return candidate;
        gpa.free(candidate);
    }
    return null;
}

fn resolveUiDist(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !?[]u8 {
    const exe_dir = std.process.executableDirPathAlloc(io, gpa) catch null;
    defer if (exe_dir) |d| gpa.free(d);
    return resolveUiDistForDir(gpa, io, exe_dir, env);
}

pub fn serve(init: std.process.Init) u8 {
    const gpa = init.gpa;
    const settings = config_mod.load(gpa, init.environ_map) catch |err| {
        std.debug.print("harness: invalid configuration: {t}\n", .{err});
        return 1;
    };
    defer settings.deinit(gpa);
    var startup_control = connectStartupControl(gpa, init.io, init.environ_map, settings.embedded_parent_pid) catch |err| {
        std.debug.print("harness: private startup failed: {t}\n", .{err});
        return 1;
    };
    defer if (startup_control) |*connection| connection.close();
    const ui_dist = resolveUiDist(gpa, init.io, init.environ_map) catch |err| {
        std.debug.print("harness: ui dist lookup failed: {t}\n", .{err});
        return 1;
    };
    defer if (ui_dist) |d| gpa.free(d);
    var out_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buffer);
    var held: lock.Held = .{};
    const agents_ctx = agents.Ctx.create(gpa, init.io, settings.home, init.environ_map) catch |err| {
        std.debug.print("harness: agents setup failed: {t}\n", .{err});
        return 1;
    };
    defer agents_ctx.destroy();
    serveHome(gpa, init.io, settings.home, .{
        .env = init.environ_map,
        .host = settings.host,
        .port = settings.port,
        .origin = settings.origin,
        .ui_dist = ui_dist,
        .trust_proxy = settings.trust_proxy,
        .embedded_parent_pid = settings.embedded_parent_pid,
        .startup_control = if (startup_control) |*connection| connection else null,
        .agents = agents_ctx,
    }, &held, &stdout.interface) catch |err| {
        if (err == error.AlreadyLocked) {
            std.debug.print("Another harness server (pid {d}) is already using {s}\n", .{ held.pid, settings.home });
        } else {
            std.debug.print("harness: server failed: {t}\n", .{err});
        }
        return 1;
    };
    return 0;
}

test "boot: borrowed activated serving joins shutdown writes and retains exclusion" {
    const testing = std.testing;
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try tempHome(testing.allocator, &temporary);
    defer testing.allocator.free(path);
    var held: lock.Held = .{};
    const home = try Home.open(testing.allocator, io, path, &held);
    var consumed = false;
    defer if (!consumed) home.close();
    try home.db.exec("CREATE TABLE borrowed_serving_marker(value TEXT); INSERT INTO update_requests(id,repo,branch,commit_sha,status,created_by,created_at,swapping_at) VALUES('borrowed','/fixture','main','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','swapping','fixture',1,123)");
    const Hook = struct {
        home: *Home,
        failed: bool = false,
        fn store(value: []const u8, state: *State) !void {
            const query = try (sqlite.Db{ .handle = state.db orelse return error.NoDatabase }).prepare("INSERT INTO borrowed_serving_marker VALUES(?)");
            defer query.finalize();
            try query.bindText(1, value);
            _ = try query.step();
        }
        fn ready(ctx: *anyopaque, _: u16, _: *std.Io.Writer) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.home.app.withLock(@as([]const u8, "ready"), store);
            server.requestStop();
        }
        fn stop(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.home.app.withLock(@as([]const u8, "shutdown"), store) catch {
                self.failed = true;
            };
        }
    };
    var hook: Hook = .{ .home = home };
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try serveActivatedHome(testing.allocator, io, path, home, .{ .host = "127.0.0.1", .port = 0, .on_listening = .{ .ctx = &hook, .call = Hook.ready, .before_stop = Hook.stop } }, &output.writer);
    try testing.expect(!hook.failed);
    const marker = try home.db.prepare("SELECT count(*) FROM borrowed_serving_marker");
    try testing.expect(try marker.step());
    try testing.expectEqual(@as(i64, 2), marker.int(0));
    marker.finalize();
    const update = try home.db.prepare("SELECT status,swapping_at FROM update_requests WHERE id='borrowed'");
    try testing.expect(try update.step());
    try testing.expectEqualStrings("swapping", (try update.text(0)).?);
    try testing.expectEqual(@as(i64, 123), update.int(1));
    update.finalize();
    var closed = try home.closeDatabaseRetainingLock();
    consumed = true;
    defer closed.close();
    try (try closed.homeLock()).assertHeld();
    try testing.expectError(error.AlreadyLocked, lock.acquire(io, (try closed.homeLock()).home, &held));
    const db_path = try std.fs.path.join(testing.allocator, &.{ path, "harness.db" });
    defer testing.allocator.free(db_path);
    const reopened = try sqlite.Db.openReadOnly(testing.allocator, db_path);
    defer reopened.close();
    const persisted = try reopened.prepare("SELECT count(*) FROM borrowed_serving_marker");
    defer persisted.finalize();
    try testing.expect(try persisted.step());
    try testing.expectEqual(@as(i64, 2), persisted.int(0));
}

fn tempHome(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buf);
    return std.fmt.allocPrint(gpa, "{s}/home", .{buf[0..len]});
}

fn expectLockGone(io: std.Io, home_path: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, home_path, .{});
    defer dir.close(io);
    try std.testing.expectError(error.FileNotFound, dir.access(io, lock.lock_name, .{}));
}

test "boot: health reports the stored instance, the schema is migrated and the lock goes with the home" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);

    var held: lock.Held = .{};
    const home = try Home.open(gpa, io, path, &held);
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), home.schema_version);
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), try home.db.userVersion());
    // A second server on the same home is refused while the first holds the lock.
    try std.testing.expectError(error.AlreadyLocked, Home.open(gpa, io, path, &held));

    const options: server.Options = .{ .host = "127.0.0.1", .port = 0, .threads = 2 };
    var handler = server.Server.init(.{ .app = &home.app, .health = home.health }, io, options);
    var running = try server.start(gpa, io, &handler, options);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/api/health", .{running.port});
    defer gpa.free(url);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(gpa);
    defer response.deinit();
    const result = try client.fetch(.{ .location = .{ .url = url }, .response_writer = &response.writer });
    running.stop();
    running.deinit();

    try std.testing.expectEqual(std.http.Status.ok, result.status);
    const expected = try health.body(gpa, &home.health.instance_id);
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, response.written());

    home.close();
    try expectLockGone(io, path);
}

test "boot: prepared home defers backfill until activation and consumes resources once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    const original = try Home.open(gpa, io, path, &held);
    const instance_id = original.health.instance_id;
    try original.db.exec("INSERT INTO orgs (id, slug, name, created_at) VALUES ('prepared-org', 'prepared-org', 'Prepared', 1)");
    original.close();
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var owner = try lock.acquire(io, dir, &held);
    defer owner.release();
    var prepared = try PreparedHome.openWithHeld(gpa, io, path, &owner);
    defer prepared.close();
    try std.testing.expect(owner.released);
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), prepared.resources.?.schema_version);
    try std.testing.expect(!try codes.exists(prepared.resources.?.db, "SELECT 1 FROM channels WHERE org_id = 'prepared-org'", &.{}));
    const home = try prepared.activate();
    defer home.close();
    try std.testing.expectEqualStrings(&instance_id, &home.health.instance_id);
    try std.testing.expect(try codes.exists(home.db, "SELECT 1 FROM channels WHERE org_id = 'prepared-org'", &.{}));
    try std.testing.expectError(error.PreparedHomeConsumed, prepared.activate());
    prepared.close();
    try home.home_lock.assertHeld();
}

test "boot: prepared existing home migrates without backfill or instance creation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const db_path = try std.fs.path.join(gpa, &.{ path, "harness.db" });
    defer gpa.free(db_path);
    const db = try sqlite.Db.open(gpa, db_path);
    _ = try migrate.run(db, migrate.embedded[0 .. migrate.embedded.len - 1]);
    const instance_id = try health.ensureInstance(gpa, io, db);
    defer gpa.free(instance_id);
    try db.exec("INSERT INTO orgs (id, slug, name, created_at) VALUES ('standby-org', 'standby-org', 'Standby', 1)");
    db.close();
    var held: lock.Held = .{};
    var owner = try lock.acquire(io, tmp.dir, &held);
    defer owner.release();
    var prepared = try PreparedHome.openWithHeld(gpa, io, path, &owner);
    defer prepared.close();
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), try prepared.resources.?.db.userVersion());
    try std.testing.expect(!try codes.exists(prepared.resources.?.db, "SELECT 1 FROM channels WHERE org_id = 'standby-org'", &.{}));
    try std.testing.expect(try codes.exists(prepared.resources.?.db, "SELECT 1 FROM instance WHERE id = ?", &.{.{ .text = instance_id }}));
    prepared.close();
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, lock.lock_name, .{}));
}

test "boot: prepared close releases its duplicate and leaves caller directory open" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    (try Home.open(gpa, io, path, &held)).close();
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var owner = try lock.acquire(io, dir, &held);
    defer owner.release();
    var prepared = try PreparedHome.openWithHeld(gpa, io, path, &owner);
    prepared.close();
    prepared.close();
    try std.testing.expectError(error.PreparedHomeConsumed, prepared.activate());
    try dir.access(io, "harness.db", .{});
    try std.testing.expectError(error.FileNotFound, dir.access(io, lock.lock_name, .{}));
    var next = try lock.acquire(io, dir, &held);
    next.release();
}

test "boot: prepared constructor refuses wrong home and missing instance without consuming owner" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    const home = try Home.open(gpa, io, path, &held);
    try home.db.exec("DELETE FROM instance");
    home.close();
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var owner = try lock.acquire(io, dir, &held);
    defer owner.release();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    const other_path = try other.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(other_path);
    try std.testing.expectError(error.HomeIdentityMismatch, PreparedHome.openWithHeld(gpa, io, other_path, &owner));
    try owner.assertHeld();
    try std.testing.expectError(error.MissingInstance, PreparedHome.openWithHeld(gpa, io, path, &owner));
    try owner.assertHeld();
    const db_path = try std.fs.path.join(gpa, &.{ path, "harness.db" });
    defer gpa.free(db_path);
    const db = try sqlite.Db.openExisting(gpa, db_path);
    defer db.close();
    try std.testing.expect(!try codes.exists(db, "SELECT 1 FROM instance", &.{}));
}

test "boot: prepared activation allocation failure retains the resource owner" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    (try Home.open(gpa, io, path, &held)).close();
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var owner = try lock.acquire(io, dir, &held);
    defer owner.release();
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, PreparedHome.openWithHeld(failing.allocator(), io, path, &owner));
    try owner.assertHeld();
    var prepared = try PreparedHome.openWithHeld(gpa, io, path, &owner);
    defer prepared.close();
    failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    prepared.gpa = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, prepared.activate());
    prepared.gpa = gpa;
    try prepared.resources.?.home_lock.assertHeld();
    const home = try prepared.activate();
    home.close();
    try expectLockGone(io, path);
}

test "boot: checked drain retains prepared database and lock while a statement is busy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    (try Home.open(gpa, io, path, &held)).close();
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var owner = try lock.acquire(io, dir, &held);
    defer owner.release();
    var prepared = try PreparedHome.openWithHeld(gpa, io, path, &owner);
    defer prepared.close();
    const statement = try prepared.resources.?.db.prepare("SELECT 42");
    try std.testing.expectError(error.Busy, prepared.closeDatabaseRetainingLock());
    try prepared.resources.?.home_lock.assertHeld();
    try std.testing.expectError(error.AlreadyLocked, lock.acquire(io, dir, &held));
    try prepared.resources.?.db.exec("CREATE TABLE drain_marker (value INTEGER); INSERT INTO drain_marker VALUES (7)");
    try std.testing.expect(try statement.step());
    try std.testing.expectEqual(@as(i64, 42), statement.int(0));
    statement.finalize();
    var closed = try prepared.closeDatabaseRetainingLock();
    defer closed.close();
    try closed.resources.?.home_lock.assertHeld();
    try std.testing.expectEqualStrings(path, closed.resources.?.canonical_path);
    try std.testing.expectError(error.AlreadyLocked, lock.acquire(io, dir, &held));
    try std.testing.expectError(error.PreparedHomeConsumed, prepared.activate());
    try std.testing.expectError(error.PreparedHomeConsumed, prepared.closeDatabaseRetainingLock());
    prepared.close();
    try closed.resources.?.home_lock.assertHeld();
    closed.close();
    closed.close();
    try std.testing.expect(closed.resources == null);
    var next = try lock.acquire(io, dir, &held);
    defer next.release();
    const db_path = try std.fs.path.join(gpa, &.{ path, "harness.db" });
    defer gpa.free(db_path);
    const reopened = try sqlite.Db.openExisting(gpa, db_path);
    defer reopened.close();
    try std.testing.expect(try codes.exists(reopened, "SELECT 1 FROM drain_marker WHERE value = 7", &.{}));
}

test "boot: checked drain rejects lost lock ownership without closing the database" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    (try Home.open(gpa, io, path, &held)).close();
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var owner = try lock.acquire(io, dir, &held);
    defer owner.release();
    var prepared = try PreparedHome.openWithHeld(gpa, io, path, &owner);
    defer prepared.close();
    try dir.writeFile(io, .{ .sub_path = lock.lock_name, .data = "1\n" });
    try std.testing.expectError(error.LockNotOwned, prepared.closeDatabaseRetainingLock());
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), try prepared.resources.?.db.userVersion());
    prepared.close();
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("1\n", try dir.readFile(io, lock.lock_name, &buffer));
}

test "boot: active checked drain retains a busy App then consumes Home without releasing its lock" {
    const Probe = struct {
        fn writeMarker(_: void, state: *State) !i64 {
            const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
            try db.exec("CREATE TABLE active_drain_marker (value INTEGER); INSERT INTO active_drain_marker VALUES (7)");
            return db.userVersion();
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    const home = try Home.open(gpa, io, path, &held);
    var consumed = false;
    defer if (!consumed) home.close();
    const statement = try home.db.prepare("SELECT 42");
    try std.testing.expectError(error.Busy, home.closeDatabaseRetainingLock());
    try home.home_lock.assertHeld();
    try std.testing.expectError(error.AlreadyLocked, Home.open(gpa, io, path, &held));
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), try home.app.withLock({}, Probe.writeMarker));
    try std.testing.expect(try statement.step());
    try std.testing.expectEqual(@as(i64, 42), statement.int(0));
    statement.finalize();
    var closed = try home.closeDatabaseRetainingLock();
    consumed = true;
    defer closed.close();
    try closed.resources.?.home_lock.assertHeld();
    try std.testing.expectEqualStrings(path, closed.resources.?.canonical_path);
    try std.testing.expectError(error.AlreadyLocked, Home.open(gpa, io, path, &held));
    closed.close();
    closed.close();
    const reopened = try Home.open(gpa, io, path, &held);
    defer reopened.close();
    try std.testing.expect(try codes.exists(reopened.db, "SELECT 1 FROM active_drain_marker WHERE value = 7", &.{}));
}

test "boot: active checked drain allocation failure retains the actual Home allocator and App" {
    const Probe = struct {
        fn version(_: void, state: *State) !i64 {
            const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
            return db.userVersion();
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var held: lock.Held = .{};
    const home = try Home.open(failing.allocator(), io, path, &held);
    var consumed = false;
    defer if (!consumed) home.close();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, home.closeDatabaseRetainingLock());
    try std.testing.expect(failing.has_induced_failure);
    try home.home_lock.assertHeld();
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), try home.app.withLock({}, Probe.version));
    failing.fail_index = std.math.maxInt(usize);
    var closed = try home.closeDatabaseRetainingLock();
    consumed = true;
    closed.close();
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try expectLockGone(io, path);
}

test "boot: active checked drain rejects mismatched directory identity before closing App" {
    const Probe = struct {
        fn version(_: void, state: *State) !i64 {
            const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
            return db.userVersion();
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    const home = try Home.open(gpa, io, path, &held);
    defer home.close();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var other_owner = try lock.acquire(io, other.dir, &held);
    defer other_owner.release();
    {
        const original = home.home_lock.home;
        home.home_lock.home = other.dir;
        defer home.home_lock.home = original;
        try std.testing.expectError(error.HomeIdentityMismatch, home.closeDatabaseRetainingLock());
    }
    try home.home_lock.assertHeld();
    try other_owner.assertHeld();
    try std.testing.expectEqual(@as(i64, migrate.embedded.len), try home.app.withLock({}, Probe.version));
}

test "boot: a failing stdout stops the listener and releases the lock" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);

    var held: lock.Held = .{};
    var out = std.Io.Writer.failing;
    try std.testing.expectError(error.WriteFailed, serveHome(gpa, io, path, .{ .host = "127.0.0.1", .port = 0, .threads = 2 }, &held, &out));
    try expectLockGone(io, path);
}

test "boot: selfupdate recovery runs before serving and preserves a live helper" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var held: lock.Held = .{};
    const home = try Home.open(gpa, io, path, &held);
    {
        defer home.close();
        try home.db.exec("INSERT INTO update_requests (id,repo,branch,commit_sha,status,created_by,created_at) VALUES ('pipeline','/fixture','main','pin','checking','fixture',1),('approval','/fixture','main','pin','awaiting_approval','fixture',1),('absent','/fixture','main','pin','swapping','fixture',1),('live','/fixture','main','pin','swapping','fixture',1)");
        try home.dir.createDir(io, "snapshots", .fromMode(0o700));
        var marker_buffer: [32]u8 = undefined;
        try home.dir.writeFile(io, .{ .sub_path = "snapshots/live-swap.pid", .data = try std.fmt.bufPrint(&marker_buffer, "{d}\n", .{std.c.getpid()}) });
    }
    var out = std.Io.Writer.failing;
    try std.testing.expectError(error.WriteFailed, serveHome(gpa, io, path, .{ .host = "127.0.0.1", .port = 0, .threads = 2 }, &held, &out));
    try expectLockGone(io, path);
    const db_path = try std.fs.path.join(gpa, &.{ path, "harness.db" });
    defer gpa.free(db_path);
    const db = try sqlite.Db.openReadOnly(gpa, db_path);
    defer db.close();
    const rows = try db.prepare("SELECT id, status, reason FROM update_requests ORDER BY id");
    defer rows.finalize();
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "absent", "failed", "swap_interrupted" },
        .{ "approval", "awaiting_approval", null },
        .{ "live", "swapping", null },
        .{ "pipeline", "failed", "server stopped during the pipeline" },
    }) |expected| {
        try std.testing.expect(try rows.step());
        try std.testing.expectEqualStrings(expected[0], (try rows.text(0)).?);
        try std.testing.expectEqualStrings(expected[1], (try rows.text(1)).?);
        try std.testing.expectEqualDeep(expected[2], try rows.text(2));
    }
    try std.testing.expect(!try rows.step());
}

test "boot: Git recovery rejects unresolved cleanup but defers clean Git errors" {
    try std.testing.expectError(error.GitRecoveryCleanupUnconfirmed, cleanupGitFailure(.{ .cause = error.GitCommandFailed, .cleanup_error = error.GroupSurvivedKill }));
    try cleanupGitFailure(.{ .cause = error.GitCommandFailed });
}

test "boot: startup resumes an already-published private Git journal" {
    try expectJournalRecovery(.published);
}

test "boot: startup publishes an unpublished private Git journal" {
    try expectJournalRecovery(.unpublished);
}

test "boot: startup records a diverged private Git journal without moving the source ref" {
    try expectJournalRecovery(.diverged);
}

fn expectJournalRecovery(scenario: enum { published, unpublished, diverged }) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home_path = try std.fs.path.join(arena, &.{ root, "home" });
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const relative_home = try std.fs.path.relativeAlloc(arena, "/", null, cwd, home_path);
    const source = try std.fs.path.join(arena, &.{ root, "source" });
    const source_git = try std.fs.path.join(arena, &.{ source, ".git" });
    const tooling = try std.fs.path.join(arena, &.{ root, "tooling" });
    const git_home = try std.fs.path.join(arena, &.{ tooling, "home" });
    const xdg = try std.fs.path.join(arena, &.{ tooling, "xdg" });
    const temp = try std.fs.path.join(arena, &.{ tooling, "tmp" });
    const template = try std.fs.path.join(arena, &.{ tooling, "template" });
    try tmp.dir.createDirPath(io, "source");
    try tmp.dir.createDirPath(io, "tooling/home");
    try tmp.dir.createDirPath(io, "tooling/xdg");
    try tmp.dir.createDirPath(io, "tooling/tmp");
    try tmp.dir.createDirPath(io, "tooling/template");
    const executable = "/usr/bin/git";
    const exec_stdout = try fixtureGit(arena, gpa, io, git_home, &.{"--exec-path"});
    const exec_path = try std.Io.Dir.realPathFileAbsoluteAlloc(io, exec_stdout, arena);
    _ = try fixtureGit(arena, gpa, io, git_home, &.{ "init", "--quiet", "--", source });
    try tmp.dir.writeFile(io, .{ .sub_path = "source/base.txt", .data = "base\n" });
    _ = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "add", "base.txt" });
    _ = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "base" });
    const base_oid = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "rev-parse", "HEAD" });
    const owner_id = "018e1234-5678-7abc-8def-0123456789ab";
    const paths = try private_checkout.layout(arena, home_path, owner_id);
    const input: private_checkout.FilesystemContextInput = .{
        .canonical_home = home_path,
        .source_worktree = source,
        .source_git_dir = source_git,
        .protected_roots = &.{},
        .owner_id = owner_id,
        .trusted_git = .{ .executable = executable, .upload_pack = "/usr/bin/git-upload-pack", .exec_path = exec_path, .home = git_home, .xdg_config_home = xdg, .temp_dir = temp, .template_dir = template },
    };

    var held: lock.Held = .{};
    const home = try Home.open(gpa, io, home_path, &held);
    var home_open = true;
    errdefer if (home_open) home.close();
    try home.db.exec("INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES ('018e1234-5678-7abc-8def-0123456789ac', 'test', '/source', 'recovery', 'queued', 1)");
    const source_repo = try checkout_owners.createOwner(home.db, arena, .{ .ownerId = owner_id, .canonicalSourceRepo = source, .sourceGitDir = source_git, .checkoutPath = paths.checkout_path, .privateGitDir = paths.private_git_dir, .objectFormat = .sha1, .baseOid = base_oid }, 2);
    _ = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "update-ref", source_repo.publicRef, base_oid });
    const prepared = try private_checkout.prepareOwned(gpa, io, input, source_repo);
    try std.testing.expect(prepared == .prepared and prepared.prepared == .created);
    const ready = try checkout_owners.markReady(home.db, arena, source_repo, 3);
    _ = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", paths.checkout_path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "worker" });
    const new_oid = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", paths.checkout_path, "rev-parse", "HEAD" });
    const pending = try checkout_owners.stagePublication(home.db, arena, ready, base_oid, new_oid, 4);
    const before_boot = switch (scenario) {
        .published => published: {
            const imported = try private_checkout.importPendingOwned(gpa, io, input, pending);
            try std.testing.expect(imported == .imported);
            const published = try private_checkout.publishPinnedOwned(gpa, io, input, pending);
            try std.testing.expect(published == .published);
            break :published new_oid;
        },
        .unpublished => unpublished: {
            try std.testing.expectError(error.Conflict, checkout_owners.finishPublication(home.db, arena, pending, pending.publicationGeneration.? + 1, 5));
            try std.testing.expectEqual(checkout_owners.State.publishing, (try checkout_owners.require(home.db, arena, owner_id)).state);
            break :unpublished base_oid;
        },
        .diverged => diverged: {
            _ = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "diverged" });
            const diverged_oid = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "rev-parse", "HEAD" });
            _ = try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "update-ref", ready.publicRef, diverged_oid, base_oid });
            break :diverged diverged_oid;
        },
    };
    try std.testing.expectEqualStrings(before_boot, try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "rev-parse", ready.publicRef }));
    home.close();
    home_open = false;

    var output = std.Io.Writer.failing;
    const git_override = if (scenario == .published) null else input.trusted_git;
    try std.testing.expectError(error.WriteFailed, serveHomeWithRecoveryTools(gpa, io, relative_home, .{ .host = "127.0.0.1", .port = 0, .threads = 2 }, &held, &output, git_override));
    try expectLockGone(io, relative_home);
    if (scenario == .published) for ([_][]const u8{ ".git-tooling", ".git-tooling/home", ".git-tooling/xdg", ".git-tooling/tmp", ".git-tooling/empty-template" }) |relative| {
        const path = try std.fs.path.join(arena, &.{ home_path, relative });
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        try std.testing.expect(stat.permissions.toMode() & 0o077 == 0);
    };

    const reopened = try Home.open(gpa, io, home_path, &held);
    defer reopened.close();
    const recovered = try checkout_owners.require(reopened.db, arena, owner_id);
    try std.testing.expectEqual(pending.revision + 1, recovered.revision);
    try std.testing.expectEqual(pending.publicationGeneration, recovered.publicationGeneration);
    const expected_ref = if (scenario == .diverged) before_boot else new_oid;
    try std.testing.expectEqualStrings(expected_ref, try fixtureGit(arena, gpa, io, git_home, &.{ "-C", source, "rev-parse", recovered.publicRef }));
    if (scenario == .diverged) {
        try std.testing.expectEqual(checkout_owners.State.conflict, recovered.state);
        try std.testing.expectEqualStrings("source-reference-conflict", recovered.conflictReason.?);
        try std.testing.expectEqualStrings(base_oid, recovered.publishedOid);
        try std.testing.expectEqualStrings(new_oid, recovered.pendingNewOid.?);
        try std.testing.expectEqualStrings(base_oid, recovered.pendingExpectedOid.?);
    } else {
        try std.testing.expectEqual(checkout_owners.State.ready, recovered.state);
        try std.testing.expectEqualStrings(new_oid, recovered.publishedOid);
        try std.testing.expect(recovered.pendingNewOid == null and recovered.pendingExpectedOid == null);
    }
}

test "boot: runtime teardown only releases the ended run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(gpa, io);
    defer fixture.destroy();
    var session_auth = auth.SessionAuth.init(&fixture.app, null);
    var socket_access = ws.Wiring.init(&fixture.app, &session_auth);
    var hub = hub_mod.Hub.init(gpa, io, socket_access.access(), .{});
    defer hub.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var links: RuntimeLinks = .{ .gpa = gpa, .io = io, .app = &fixture.app, .hub = &hub };
    var manager = runtime_manager.Manager.init(&fixture.app, links.callbacks(), &env);
    defer manager.deinit();
    var request_arena: std.heap.ArenaAllocator = .init(gpa);
    defer request_arena.deinit();
    const arena = request_arena.allocator();

    const run_ids = [_][]const u8{ "ended", "other" };
    var credentials: [run_ids.len][tokens.token_len]u8 = undefined;
    var approvals_created: [run_ids.len]approvals.Created = undefined;
    var log_rows: [run_ids.len]i64 = undefined;
    for (run_ids, 0..) |run_id, i| {
        try runtime_manager.insertRun(fixture.db, .{ .id = run_id, .agent_id = "test", .repo = "/test", .prompt = "test" }, 1);
        credentials[i] = try tokens.mint(&fixture.app, run_id, &.{.report}, .none, 1);
        approvals_created[i] = try approvals.create(fixture.db, io, .{ .run_id = run_id, .action = "{}", .l1 = "{}", .timeout_ms = 60_000 });
        log_rows[i] = (try logs_api.appendEvent(gpa, fixture.db, run_id, 1, .{ .kind = .message, .run_id = run_id, .body = run_id })) orelse return error.ExpectedRunEvent;
    }

    try fixture.db.exec("CREATE TEMP TRIGGER fail_token_revocation BEFORE DELETE ON run_tokens BEGIN SELECT RAISE(ABORT, 'fixture revocation failed'); END");
    try std.testing.expectError(error.Constraint, manager.finalize(run_ids[0], "test", .completed, null));
    const queued_run = (try runtime_manager.getRun(fixture.db, arena, run_ids[0])) orelse return error.ExpectedRun;
    try std.testing.expectEqual(runtime_manager.RunState.queued, queued_run.state);
    try std.testing.expectEqual(@as(?i64, null), queued_run.ended_at);
    try std.testing.expect((try tokens.verify(&fixture.app, arena, &credentials[0])) != null);
    {
        const end_event = try fixture.db.prepare("SELECT 1 FROM events WHERE run_id = 'ended' AND kind = 'run'");
        defer end_event.finalize();
        try std.testing.expect(!try end_event.step());
    }
    try fixture.db.exec("DROP TRIGGER fail_token_revocation");
    try manager.finalize(run_ids[0], "test", .completed, null);

    const ended_run = (try runtime_manager.getRun(fixture.db, arena, run_ids[0])) orelse return error.ExpectedRun;
    try std.testing.expectEqual(runtime_manager.RunState.completed, ended_run.state);
    try std.testing.expect((try tokens.verify(&fixture.app, arena, &credentials[0])) == null);
    const active = (try tokens.verify(&fixture.app, arena, &credentials[1])) orelse return error.ExpectedRunIdentity;
    try std.testing.expectEqualStrings(run_ids[1], active.run_id);
    for (run_ids, 0..) |run_id, i| {
        const approval = (try approvals.get(fixture.db, arena, &approvals_created[i].id)) orelse return error.ExpectedRunApproval;
        try std.testing.expectEqual(if (i == 0) approvals.Status.expired else .pending, approval.status);
        const payload = (try logs_api.readBody(arena, fixture.db, log_rows[i])) orelse return error.ExpectedRunLog;
        try std.testing.expectEqualStrings(run_id, payload);
    }
    const pending = try fixture.db.prepare("SELECT run_id FROM pending_payloads");
    defer pending.finalize();
    try std.testing.expect(try pending.step());
    try std.testing.expectEqualStrings(run_ids[1], (try pending.text(0)) orelse return error.ExpectedRunLog);
    try std.testing.expect(!try pending.step());
}

test "boot: supplied environment starts usage and cancels it on listener failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var held: lock.Held = .{};
    var out = std.Io.Writer.failing;
    const options: server.Options = .{ .env = &env, .host = "127.0.0.1", .port = 0, .threads = 2 };
    try std.testing.expectError(error.NoHomeDir, serveHome(gpa, io, path, options, &held, &out));
    try expectLockGone(io, path);
    try env.put("HOME", path);
    const start = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.WriteFailed, serveHome(gpa, io, path, options, &held, &out));
    try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 5000);
    try expectLockGone(io, path);
    const reopened = try Home.open(gpa, io, path, &held);
    reopened.close();
}

test "boot: resolveUiDistForDir prefers HARNESS_UI_DIST and falls back to packaged locations" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "prefix/bin");
    try tmp.dir.createDirPath(io, "prefix/share/harness/ui");
    try tmp.dir.writeFile(io, .{ .sub_path = "prefix/share/harness/ui/index.html", .data = "<!doctype html>" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const bin_dir = try std.fs.path.join(gpa, &.{ root, "prefix/bin" });
    defer gpa.free(bin_dir);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();

    const share_ui = (try resolveUiDistForDir(gpa, io, bin_dir, &env)) orelse return error.TestExpectedNonNull;
    defer gpa.free(share_ui);
    try std.testing.expect(std.mem.endsWith(u8, share_ui, "/prefix/share/harness/ui"));

    try tmp.dir.createDirPath(io, "prefix/ui");
    try tmp.dir.writeFile(io, .{ .sub_path = "prefix/ui/index.html", .data = "<!doctype html>" });
    const retained_ui = (try resolveUiDistForDir(gpa, io, bin_dir, &env)) orelse return error.TestExpectedNonNull;
    defer gpa.free(retained_ui);
    try std.testing.expect(std.mem.endsWith(u8, retained_ui, "/prefix/ui"));

    try tmp.dir.createDirPath(io, "prefix/bin/ui");
    try tmp.dir.writeFile(io, .{ .sub_path = "prefix/bin/ui/index.html", .data = "<!doctype html>" });
    const local_ui = (try resolveUiDistForDir(gpa, io, bin_dir, &env)) orelse return error.TestExpectedNonNull;
    defer gpa.free(local_ui);
    try std.testing.expect(std.mem.endsWith(u8, local_ui, "/prefix/bin/ui"));

    try env.put("HARNESS_UI_DIST", "/custom/ui");
    const explicit = (try resolveUiDistForDir(gpa, io, bin_dir, &env)) orelse return error.TestExpectedNonNull;
    defer gpa.free(explicit);
    try std.testing.expectEqualStrings("/custom/ui", explicit);
}

test "boot: the standard build ignores Linux sandbox admission configuration" {
    if (@import("build_options").fresh_linux_runs) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HARNESS_FRESH_LINUX_RUN", "invalid configuration");
    try std.testing.expect((try loadFreshLinux(std.testing.allocator, std.testing.io, "/unused", .{ .env = &env, .host = "127.0.0.1", .port = 4100 })) == null);
}

test "boot: fresh runtime shutdown retries while its callback port is reserved" {
    const testing = std.testing;
    const Runtime = struct {
        attempts: usize = 0,
        grace: [2]i64 = undefined,
        callback_port: std.Io.net.Server,

        fn shutdown(self: *@This(), grace: i64) !void {
            if (self.attempts >= self.grace.len) unreachable;
            self.grace[self.attempts] = grace;
            self.attempts += 1;
            const occupied = self.callback_port.socket.address.listen(testing.io, .{});
            if (occupied) |socket| {
                var unexpected = socket;
                unexpected.deinit(testing.io);
                unreachable;
            } else |err| {
                if (err != error.AddressInUse) unreachable;
            }
            if (self.attempts == 1) return error.AgentSurvived;
            self.callback_port.deinit(testing.io);
        }
    };
    const ip: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    var runtime: Runtime = .{ .callback_port = try ip.listen(testing.io, .{}) };
    const bound = runtime.callback_port.socket.address;
    retryFreshRuntimeShutdown(testing.io, &runtime);
    try testing.expectEqual([2]i64{ 5000, 0 }, runtime.grace);
    var replacement = try bound.listen(testing.io, .{});
    replacement.deinit(testing.io);
}

test "boot: private startup requires complete routing and the actual embedded parent" {
    if (builtin.os.tag != .macos) return;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parent = std.posix.getppid();
    try std.testing.expect(try startupControlConfig(&env, null) == null);
    const names = [_][]const u8{ "HARNESS_EMBEDDED_CONTROL_SOCKET", "HARNESS_EMBEDDED_CONTROL_EPOCH", "HARNESS_EMBEDDED_CONTROL_GENERATION" };
    const values = [_][]const u8{ "/tmp/harness-startup.sock", "0123456789abcdef0123456789abcdef", "1" };
    for (names, values) |name, value| {
        var partial = std.process.Environ.Map.init(std.testing.allocator);
        defer partial.deinit();
        try partial.put(name, value);
        try std.testing.expectError(error.IncompleteEmbeddedControl, startupControlConfig(&partial, parent));
    }
    for (names, values) |name, value| try env.put(name, value);
    try std.testing.expectError(error.InvalidEmbeddedControlParent, startupControlConfig(&env, null));
    try std.testing.expectError(error.InvalidEmbeddedControlParent, startupControlConfig(&env, parent + 1));
    const configured = (try startupControlConfig(&env, parent)).?;
    try std.testing.expectEqualStrings(values[0], configured.socket);
    try std.testing.expectEqual(@as(u64, 1), configured.generation);
    for ([_][]const u8{ "", "0", "-1", "+1", "1.0", "1e0", "9007199254740992", "18446744073709551616" }) |invalid| {
        try env.put(names[2], invalid);
        try std.testing.expectError(error.InvalidGeneration, startupControlConfig(&env, parent));
    }
    try env.put(names[2], "1");
    try env.put(names[1], "A123456789abcdef0123456789abcdef");
    try std.testing.expectError(error.InvalidEpoch, startupControlConfig(&env, parent));
    try env.put(names[1], values[1]);
    for ([_][]const u8{ "", "relative.sock", "/tmp/invalid\x00sock", "/tmp/invalid\xffsock" }) |invalid| {
        try env.put(names[0], invalid);
        try std.testing.expectError(error.InvalidPath, startupControlConfig(&env, parent));
    }
}

test "boot: rejected private startup leaves the home unopened" {
    if (builtin.os.tag != .macos) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempHome(gpa, &tmp);
    defer gpa.free(path);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HARNESS_EMBEDDED_CONTROL_SOCKET", "/tmp/harness-startup.sock");
    var held: lock.Held = .{};
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try std.testing.expectError(error.IncompleteEmbeddedControl, serveHome(gpa, io, path, .{
        .env = &env,
        .host = "127.0.0.1",
        .port = 0,
        .embedded_parent_pid = std.posix.getppid(),
    }, &held, &output.writer));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    try std.testing.expectEqual(@as(usize, 0), output.written().len);
}
