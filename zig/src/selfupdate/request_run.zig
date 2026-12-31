const std = @import("std");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const sessions = @import("../auth/sessions.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const config = @import("../config.zig");
const routes = @import("../http/routes.zig");
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const requests = @import("requests.zig");
const proc = @import("proc.zig");
const git = @import("git.zig");
const pipeline = @import("pipeline.zig");
const snapshot = @import("snapshot.zig");
const swap = @import("swap.zig");
const process = @import("../runtimes/process.zig");
const owned = @import("owned_directory.zig");
const Allocator = std.mem.Allocator;
extern "c" fn harness_raw_waitid(pid: std.c.pid_t, exited: *c_int, error_number: *c_int) c_int;

pub const Mailbox = struct {
    gate: std.Io.Mutex = .init,
    owner: ?*pipeline.Pipeline = null,
    claimed: bool = false,

    fn publish(self: *Mailbox, io: std.Io, retained: *?*pipeline.Pipeline) !void {
        self.gate.lockUncancelable(io);
        defer self.gate.unlock(io);
        if (self.owner != null) return error.UpdateInProgress;
        const owner = retained.* orelse return error.NotPrepared;
        if (!owner.prepared or owner.cleaned or owner.swapping) return error.NotPrepared;
        self.owner = owner;
        self.claimed = false;
        retained.* = null;
    }

    pub fn busy(self: *Mailbox, io: std.Io) bool {
        self.gate.lockUncancelable(io);
        defer self.gate.unlock(io);
        return self.owner != null;
    }

    pub fn take(self: *Mailbox, io: std.Io) ?*pipeline.Pipeline {
        self.gate.lockUncancelable(io);
        defer self.gate.unlock(io);
        if (self.claimed) return null;
        const owner = self.owner orelse return null;
        self.claimed = true;
        return owner;
    }

    pub fn complete(self: *Mailbox, io: std.Io, owner: *pipeline.Pipeline) !void {
        self.gate.lockUncancelable(io);
        defer self.gate.unlock(io);
        if (!self.claimed or self.owner != owner) return error.InvalidOwner;
        try owner.destroy();
        self.owner = null;
        self.claimed = false;
    }
};

pub const Runner = struct {
    gpa: Allocator,
    io: std.Io,
    app: *App,
    env: *const std.process.Environ.Map,
    configuration: config.Config,
    instance_id: []const u8,
    jobs: std.Io.Group = .init,
    gate: std.Io.Mutex = .init,
    resolver: proc.Runner,
    resolution_diagnostic: git.Diagnostic = .{},
    active: bool = false,
    stopping: bool = false,
    retained: ?*pipeline.Pipeline = null,
    helper: ?*process.Process = null,
    transferred: bool = false,
    installation_unconfirmed: bool = false,
    restoration: ?Restoration = null,
    embedded_updates: ?*Mailbox = null,

    const Restoration = struct { current: []const u8, previous: []const u8, candidate: []const u8, parent_identity: owned.DirectoryIdentity };

    pub fn init(gpa: Allocator, io: std.Io, app: *App, env: *const std.process.Environ.Map, configuration: config.Config, instance_id: []const u8) Runner {
        return .{ .gpa = gpa, .io = io, .app = app, .env = env, .configuration = configuration, .instance_id = instance_id, .resolver = proc.Runner.init(gpa, io, env) };
    }

    pub fn queue(self: *Runner, actor: routes.Actor, id: []const u8, port: u16) !void {
        try self.gate.lock(self.io);
        defer self.gate.unlock(self.io);
        return self.queueLocked(actor, id, port);
    }

    fn queueLocked(self: *Runner, actor: routes.Actor, id: []const u8, port: u16) !void {
        if (self.active or self.retained != null or self.helper != null or self.resolver.hasPending() or self.stopping) return error.UpdateInProgress;
        if (self.embedded_updates) |mailbox| if (mailbox.busy(self.io)) return error.UpdateInProgress;
        var job: Job = .{ .runner = self, .actor = actor, .id = try self.gpa.dupe(u8, id), .port = port };
        errdefer self.gpa.free(job.id);
        job.actor.user_id = try self.gpa.dupe(u8, actor.user_id);
        errdefer self.gpa.free(job.actor.user_id);
        job.actor.session_id = try self.gpa.dupe(u8, actor.session_id);
        errdefer self.gpa.free(job.actor.session_id);
        job.actor.method = try self.gpa.dupe(u8, actor.method);
        errdefer self.gpa.free(job.actor.method);
        self.active = true;
        self.jobs.concurrent(self.io, Job.run, .{job}) catch |err| {
            self.active = false;
            return err;
        };
    }

    pub fn shutdown(self: *Runner) !void {
        self.gate.lockUncancelable(self.io);
        self.stopping = true;
        self.gate.unlock(self.io);
        self.jobs.cancel(self.io);
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        if (self.helper != null and !self.transferred) try self.stopHelper();
        if (self.restoration != null) try self.restoreCurrent();
        if (self.installation_unconfirmed) return error.CleanupUnconfirmed;
        if (self.retained) |owner| {
            try owner.cleanup(if (self.transferred) .keep_bundle else .discard_bundle);
            try owner.destroy();
            self.retained = null;
        }
        try self.resolver.cleanup();
    }

    pub fn deinit(self: *Runner) !void {
        if (self.active or self.retained != null or self.restoration != null or self.resolver.hasPending() or (self.helper != null and !self.transferred)) return error.CleanupRequired;
    }

    pub fn handoffPrepared(self: *Runner) !void {
        self.gate.lockUncancelable(self.io);
        defer self.gate.unlock(self.io);
        if (self.stopping) return error.Canceled;
        const mailbox = self.embedded_updates orelse return error.UnsupportedLaunchMode;
        try mailbox.publish(self.io, &self.retained);
    }

    fn rememberCurrent(self: *Runner, current: []const u8, previous: []const u8, candidate: []const u8) !void {
        const owned_current = try self.gpa.dupe(u8, current);
        errdefer self.gpa.free(owned_current);
        const owned_previous = try self.gpa.dupe(u8, previous);
        errdefer self.gpa.free(owned_previous);
        const owned_candidate = try self.gpa.dupe(u8, candidate);
        errdefer self.gpa.free(owned_candidate);
        self.restoration = .{ .current = owned_current, .previous = owned_previous, .candidate = owned_candidate, .parent_identity = try owned.directoryIdentity(self.io, std.fs.path.dirname(current) orelse return error.InvalidPath) };
    }

    fn forgetCurrent(self: *Runner) void {
        const saved = self.restoration orelse return;
        self.gpa.free(saved.current);
        self.gpa.free(saved.previous);
        self.gpa.free(saved.candidate);
        self.restoration = null;
    }

    fn restoreCurrent(self: *Runner) !void {
        if (self.helper != null) return error.CleanupUnconfirmed;
        const saved = self.restoration orelse return;
        try unchangedDirectory(self.io, std.fs.path.dirname(saved.current) orelse return error.InvalidPath, saved.parent_identity);
        const previous_target = try std.Io.Dir.cwd().realPathFileAlloc(self.io, saved.previous, self.gpa);
        defer self.gpa.free(previous_target);
        if (!std.mem.eql(u8, previous_target, saved.previous)) return error.PreviousChanged;
        const current_target = try std.Io.Dir.cwd().realPathFileAlloc(self.io, saved.current, self.gpa);
        defer self.gpa.free(current_target);
        if (!std.mem.eql(u8, current_target, saved.previous)) {
            if (!std.mem.eql(u8, current_target, saved.candidate)) return error.CurrentChanged;
            try swap.flipCurrent(self.gpa, self.io, saved.current, saved.previous);
        }
        self.forgetCurrent();
        self.installation_unconfirmed = false;
    }

    fn stopHelper(self: *Runner) !void {
        const child = self.helper orelse return;
        _ = child.terminate(2000) catch return error.CleanupUnconfirmed;
        child.destroy();
        self.helper = null;
    }
};

const Authority = struct {
    actor: routes.Actor,
    now: i64,
    fn check(db: sqlite.Db, args: Authority) !void {
        if (!(try sessions.currentInstanceAdmin(db, args.actor, args.now) orelse return error.Unauthorized)) return error.Forbidden;
        const stmt = try codes.prepared(db, "SELECT step_up_at FROM sessions WHERE id = ? AND user_id = ? AND method = ?", &.{ .{ .text = args.actor.session_id }, .{ .text = args.actor.user_id }, .{ .text = args.actor.method } });
        defer stmt.finalize();
        if (!try stmt.step()) return error.Unauthorized;
        if (!sessions.hasFreshStepUp(if (stmt.isNull(0)) null else stmt.int(0), args.now)) return error.StepUpRequired;
    }
};

const Claim = struct {
    arena: Allocator,
    authority: Authority,
    input: requests.CreateInput,
    approval: bool,
    fn save(db: sqlite.Db, args: Claim) !requests.Update {
        try Authority.check(db, args.authority);
        if (args.approval) {
            const current = (try requests.getRequest(db, args.arena, args.input.id)) orelse return error.NotFound;
            if (!std.mem.eql(u8, current.repo, args.input.repo) or !std.mem.eql(u8, current.branch, args.input.branch)) return error.BranchMoved;
            return requests.approve(db, args.arena, args.input.id, args.input.commitSha, args.authority.actor.user_id, args.authority.now);
        }
        return (try requests.createIfIdle(db, args.arena, args.input)) orelse error.UpdateInProgress;
    }
};

const Lookup = struct {
    arena: Allocator,
    id: []const u8,
    fn read(db: sqlite.Db, args: Lookup) !?requests.Update {
        return requests.getRequest(db, args.arena, args.id);
    }
};

fn report(call: *routes.Call, err: anyerror) !void {
    return switch (err) {
        error.StepUpRequired => headers.sendError(call.res, 403, "step_up_required"),
        error.UpdateInProgress, error.CleanupUnconfirmed => headers.sendError(call.res, 409, "update_in_progress"),
        error.UnknownBranch => headers.sendError(call.res, 400, "unknown_branch"),
        error.BranchMoved => headers.sendError(call.res, 409, "branch_moved"),
        error.NotAwaitingApproval => headers.sendError(call.res, 409, "not_awaiting_approval"),
        error.NotFound => headers.sendNotFoundJson(call.res),
        else => err,
    };
}

pub fn resolutionError(err: anyerror, approval: bool) anyerror {
    if (err == error.GitCommandFailed) return if (approval) error.BranchMoved else error.UnknownBranch;
    return err;
}

pub fn validateResolutionInput(io: std.Io, repo: []const u8, branch: []const u8, approval: bool) !void {
    const invalid = if (approval) error.BranchMoved else error.UnknownBranch;
    if (std.mem.findScalar(u8, repo, 0) != null or std.mem.findScalar(u8, branch, 0) != null) return invalid;
    var directory = std.Io.Dir.cwd().openDir(io, repo, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return invalid,
        else => return err,
    };
    directory.close(io);
}

pub fn create(call: *routes.Call) !void {
    return handle(call, false) catch |err| report(call, err);
}
pub fn approve(call: *routes.Call) !void {
    return handle(call, true) catch |err| report(call, err);
}

fn handle(call: *routes.Call, approval: bool) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const app = call.services.app;
    const runner = call.services.selfupdate_runner orelse return routes.notImplemented(call);
    try codes.run(app, Authority{ .actor = actor, .now = ids.nowMs(app.io) }, Authority.check);
    const arena = call.res.arena;
    var input: requests.CreateInput = undefined;
    if (approval) {
        const id = try middleware.percentDecode(arena, call.req.param("id") orelse "");
        const row = (try codes.run(app, Lookup{ .arena = arena, .id = id }, Lookup.read)) orelse return error.NotFound;
        if (!std.mem.eql(u8, row.status, "awaiting_approval")) return error.NotAwaitingApproval;
        input = .{ .id = row.id, .repo = row.repo, .branch = row.branch, .commitSha = "", .createdBy = actor.user_id, .now = 0 };
    } else {
        const body = try headers.parseBody(struct { repo: json.Str, branch: json.Str }, call.req);
        if (body.repo.text.len == 0 or body.branch.text.len == 0) return error.InvalidBody;
        const uuid = ids.uuidV7(app.io);
        input = .{ .id = try arena.dupe(u8, &uuid), .repo = body.repo.text, .branch = body.branch.text, .commitSha = "", .createdBy = actor.user_id, .now = 0 };
    }
    try runner.gate.lock(app.io);
    defer runner.gate.unlock(app.io);
    if (runner.active or runner.retained != null or runner.helper != null or runner.resolver.hasPending() or runner.stopping) return error.UpdateInProgress;
    if (runner.embedded_updates) |mailbox| if (mailbox.busy(runner.io)) return error.UpdateInProgress;
    runner.resolution_diagnostic = .{};
    try validateResolutionInput(app.io, input.repo, input.branch, approval);
    const repository: git.Git = .{ .runner = &runner.resolver, .allocator = arena, .diagnostic = &runner.resolution_diagnostic };
    input.commitSha = repository.resolveCommit(input.repo, input.branch) catch |err| {
        const diagnostic = &runner.resolution_diagnostic;
        std.log.warn("selfupdate Git resolution failed: {t}; exit={?d}; command={s}; stdout={s}; stderr={s}", .{ err, diagnostic.code, diagnostic.commandText(), diagnostic.stdoutText(), diagnostic.stderrText() });
        return resolutionError(err, approval);
    };
    input.now = ids.nowMs(app.io);
    const row = try codes.runTx(app, Claim{ .arena = arena, .authority = .{ .actor = actor, .now = input.now }, .input = input, .approval = approval }, Claim.save);
    runner.queueLocked(actor, row.id, call.port) catch |err| {
        const protection = app.io.swapCancelProtection(.blocked);
        defer _ = app.io.swapCancelProtection(protection);
        try codes.run(app, Failure{ .id = row.id, .reason = @errorName(err) }, Failure.save);
        return headers.sendError(call.res, 503, "temporarily_unavailable");
    };
    call.res.status = 202;
    try headers.sendJson(call.res, row);
}

const Failure = struct {
    id: []const u8,
    reason: []const u8,
    fn note(db: sqlite.Db, args: Failure) !void {
        try requests.appendLog(db, std.heap.page_allocator, args.id, args.reason);
    }
    fn save(db: sqlite.Db, args: Failure) !void {
        try codes.execute(db, "UPDATE update_requests SET status = 'failed', reason = ? WHERE id = ? AND status IN ('queued','checking','building','verifying','swapping')", &.{ .{ .text = args.reason }, .{ .text = args.id } });
    }
};

const Job = struct {
    runner: *Runner,
    actor: routes.Actor,
    id: []const u8,
    port: u16,

    fn run(job: Job) void {
        const self = job.runner;
        defer self.gpa.free(job.id);
        defer self.gpa.free(job.actor.user_id);
        defer self.gpa.free(job.actor.session_id);
        defer self.gpa.free(job.actor.method);
        defer {
            self.gate.lockUncancelable(self.io);
            self.active = false;
            self.gate.unlock(self.io);
        }
        var storage = std.heap.ArenaAllocator.init(self.gpa);
        defer storage.deinit();
        job.execute(storage.allocator()) catch |err| {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            var clean = !self.installation_unconfirmed;
            self.stopHelper() catch {
                clean = false;
            };
            if (self.retained) |owner| {
                if (clean) {
                    owner.cleanup(.discard_bundle) catch {
                        clean = false;
                    };
                    if (clean) {
                        owner.destroy() catch {
                            clean = false;
                        };
                        if (clean) self.retained = null;
                    }
                }
            }
            if (clean) {
                codes.run(self.app, Failure{ .id = job.id, .reason = @errorName(err) }, Failure.save) catch |failure| std.log.err("selfupdate result write failed: {t}", .{failure});
            } else {
                codes.run(self.app, Failure{ .id = job.id, .reason = "CleanupUnconfirmed" }, Failure.note) catch |failure| std.log.err("selfupdate cleanup diagnostic failed: {t}", .{failure});
            }
        };
    }

    fn execute(job: Job, arena: Allocator) !void {
        const self = job.runner;
        const home = self.configuration.home;
        const bin = try std.fs.path.join(arena, &.{ home, "bin" });
        const scratch = try std.fs.path.join(arena, &.{ home, ".selfupdate-scratch" });
        const snapshots = try std.fs.path.join(arena, &.{ home, "snapshots" });
        const home_directory = try std.Io.Dir.openDirAbsolute(self.io, home, .{ .follow_symlinks = false });
        defer home_directory.close(self.io);
        for ([_][]const u8{ "bin", ".selfupdate-scratch", "snapshots" }) |name| {
            home_directory.createDir(self.io, name, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
            const directory = try home_directory.openDir(self.io, name, .{ .follow_symlinks = false });
            defer directory.close(self.io);
            const canonical = try directory.realPathFileAlloc(self.io, ".", arena);
            if (!std.mem.eql(u8, canonical, try std.fs.path.join(arena, &.{ home, name }))) return error.UntrustedPath;
        }
        const home_identity = try owned.descriptorIdentity(home_directory);
        const bin_identity = try owned.directoryIdentity(self.io, bin);
        const snapshots_identity = try owned.directoryIdentity(self.io, snapshots);
        const source = try std.fs.path.join(arena, &.{ home, "harness.db" });
        self.retained = try pipeline.Pipeline.create(self.gpa, self.io, self.app, self.env, .{
            .actor = job.actor,
            .source_db = source,
            .worktree_path = try std.fmt.allocPrint(arena, "{s}/.selfupdate-worktree-{s}", .{ home, job.id }),
            .version_directory = try std.fmt.allocPrint(arena, "{s}/selfupdate-{s}", .{ bin, job.id }),
            .scratch_parent = scratch,
            .fresh_linux_runs = @import("build_options").fresh_linux_runs,
        });
        const owner = self.retained.?;
        const outcome = try owner.prepare(job.id);
        if (outcome == .awaiting_approval) {
            try owner.cleanup(.discard_bundle);
            try owner.destroy();
            self.retained = null;
            return;
        }
        const prepared = outcome.prepared;
        if (self.embedded_updates != null) {
            try self.handoffPrepared();
            return;
        }
        try requireStandalone(self.configuration, self.env);
        try swap.requireWriteSafeHandoff();
        const current = try std.fs.path.join(arena, &.{ bin, "current" });
        const previous = std.Io.Dir.cwd().realPathFileAlloc(self.io, current, arena) catch return error.UnsupportedInstallation;
        try stablePrevious(arena, self.io, bin, previous);
        var nonce_bytes: [32]u8 = undefined;
        try self.io.randomSecure(&nonce_bytes);
        const nonce = try arena.dupe(u8, &std.fmt.bytesToHex(nonce_bytes, .lower));
        const options: swap.Options = .{
            .home = home,
            .current = current,
            .previous = previous,
            .candidate = prepared.bundle.executable,
            .snapshot = try std.fmt.allocPrint(arena, "{s}/{s}-rollback.db", .{ snapshots, job.id }),
            .request = job.id,
            .commit = prepared.request.commitSha,
            .old_pid = std.c.getpid(),
            .port = job.port,
            .host = self.configuration.host,
            .origin = self.configuration.origin,
            .trust_proxy = self.configuration.trust_proxy,
            .fresh_linux_run = self.env.get("HARNESS_FRESH_LINUX_RUN"),
            .version = prepared.bundle.version,
            .instance_id = self.instance_id,
            .nonce = nonce,
        };
        try swap.validateOptions(options);
        try unchangedDirectory(self.io, home, home_identity);
        try unchangedDirectory(self.io, bin, bin_identity);
        try unchangedDirectory(self.io, snapshots, snapshots_identity);
        try owner.beginSwap();
        try snapshot.copy(self.gpa, self.io, source, options.snapshot);
        try unchangedDirectory(self.io, home, home_identity);
        try unchangedDirectory(self.io, bin, bin_identity);
        try unchangedDirectory(self.io, snapshots, snapshots_identity);
        try owner.validatePrepared();
        try unchangedDirectory(self.io, home, home_identity);
        try unchangedDirectory(self.io, bin, bin_identity);
        try unchangedDirectory(self.io, snapshots, snapshots_identity);
        try self.rememberCurrent(current, previous, prepared.bundle.executable);
        var acknowledged = false;
        defer if (!acknowledged) {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            if (self.stopHelper()) |_| {
                self.restoreCurrent() catch |err| {
                    self.installation_unconfirmed = true;
                    std.log.err("selfupdate current restoration failed: {t}", .{err});
                };
            } else |err| {
                self.installation_unconfirmed = true;
                std.log.err("selfupdate helper cleanup retained: {t}", .{err});
            }
        };
        try swap.flipCurrent(self.gpa, self.io, current, prepared.bundle.executable);
        var environment = try swap.environment(self.gpa, self.env, options);
        defer environment.deinit();
        const argv = try helperArgs(arena, options);
        const tee = try std.fmt.allocPrint(arena, "{s}/selfupdate-{s}-handoff.log", .{ home, job.id });
        self.helper = try process.Process.spawn(self.gpa, self.io, .{ .argv = argv, .cwd = home, .env = &environment, .tee_path = tee, .max_line = 1024 });
        try waitAcknowledgement(self.helper.?, job.id, nonce, 5000);
        try helperAlive(self.helper.?);
        try self.helper.?.finishHandoff(2000);
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        acknowledged = true;
        self.transferred = true;
        self.forgetCurrent();
        owner.cleanup(.keep_bundle) catch |err| std.log.err("selfupdate retained worktree cleanup failed: {t}", .{err});
        if (owner.cleaned) {
            owner.destroy() catch |err| {
                std.log.err("selfupdate cleanup ownership retained: {t}", .{err});
                @import("../http/server.zig").requestStop();
                return;
            };
            self.retained = null;
        }
        @import("../http/server.zig").requestStop();
    }
};

fn unchangedDirectory(io: std.Io, path: []const u8, identity: owned.DirectoryIdentity) !void {
    if (!owned.sameIdentity(identity, try owned.directoryIdentity(io, path))) return error.DirectoryIdentityChanged;
}

pub fn requireStandalone(configuration: config.Config, env: *const std.process.Environ.Map) !void {
    if (configuration.embedded_parent_pid != null or env.get("HARNESS_EMBEDDED_PARENT_PID") != null or env.get("INVOCATION_ID") != null or env.get("NOTIFY_SOCKET") != null or env.get("LAUNCH_JOBKEY_LABEL") != null) return error.UnsupportedLaunchMode;
}

pub fn stablePrevious(arena: Allocator, io: std.Io, bin: []const u8, executable: []const u8) !void {
    if (executable.len <= bin.len or !std.mem.startsWith(u8, executable, bin) or executable[bin.len] != '/') return error.UnsupportedInstallation;
    if (!std.mem.eql(u8, std.fs.path.basename(executable), "harness")) return error.UnsupportedInstallation;
    const executable_directory = std.fs.path.dirname(executable) orelse return error.UnsupportedInstallation;
    if (!std.mem.eql(u8, std.fs.path.basename(executable_directory), "bin")) return error.UnsupportedInstallation;
    const directory = std.fs.path.dirname(executable_directory) orelse return error.UnsupportedInstallation;
    if (std.mem.eql(u8, directory, bin) or !std.mem.startsWith(u8, directory, bin)) return error.UnsupportedInstallation;
    for ([_][]const u8{ "harness", "harness-hook", "harness-mcp-stdio" }) |name| {
        const path = try std.fs.path.join(arena, &.{ executable_directory, name });
        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.UnsupportedInstallation;
        if (stat.kind != .file) return error.UnsupportedInstallation;
    }
    for ([_][]const u8{ "ui", "adapters" }) |name| {
        const path = try std.fs.path.join(arena, &.{ directory, name });
        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.UnsupportedInstallation;
        if (stat.kind != .directory) return error.UnsupportedInstallation;
    }
}

pub fn helperArgs(arena: Allocator, options: swap.Options) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ options.candidate, "swap" });
    inline for (.{ "home", "current", "previous", "candidate", "snapshot", "request", "commit", "host", "version", "nonce" }) |field| try argv.appendSlice(arena, &.{ "--" ++ field, @field(options, field) });
    try argv.appendSlice(arena, &.{ "--old-pid", try std.fmt.allocPrint(arena, "{d}", .{options.old_pid}), "--port", try std.fmt.allocPrint(arena, "{d}", .{options.port}), "--instance-id", options.instance_id, "--trust-proxy", if (options.trust_proxy) "true" else "false", "--mode", "standalone", "--previous-version", options.previous_version });
    if (options.origin) |origin| try argv.appendSlice(arena, &.{ "--origin", origin });
    if (options.fresh_linux_run) |admission| try argv.appendSlice(arena, &.{ "--fresh-linux-run", admission });
    return argv.toOwnedSlice(arena);
}

pub fn acknowledgementMatches(line: []const u8, request: []const u8, nonce: []const u8, pid: std.c.pid_t) bool {
    var expected_buffer: [512]u8 = undefined;
    const expected = std.fmt.bufPrint(&expected_buffer, "ready:{s}:{d}:{s}", .{ request, pid, nonce }) catch return false;
    return std.mem.eql(u8, line, expected);
}

fn helperAlive(child: *process.Process) !void {
    var exited: c_int = 0;
    var error_number: c_int = 0;
    if (harness_raw_waitid(child.pgid, &exited, &error_number) != 0) return error.HelperStateUnknown;
    if (exited != 0) return error.HelperExited;
}

fn nextAcknowledgement(child: *process.Process, request: []const u8, nonce: []const u8) !void {
    const line = try child.lines.getOne(child.io);
    switch (line) {
        .text => |bytes| {
            defer child.gpa.free(bytes);
            if (!acknowledgementMatches(bytes, request, nonce, child.pgid)) return error.InvalidAcknowledgement;
            try helperAlive(child);
        },
        .eof => return error.HelperExited,
        .failed => |err| return err,
    }
}
fn sleep(io: std.Io, milliseconds: i64) std.Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(milliseconds), .awake);
}
pub fn waitAcknowledgement(child: *process.Process, request: []const u8, nonce: []const u8, timeout_ms: i64) !void {
    const Race = union(enum) { ready: anyerror!void, timeout: std.Io.Cancelable!void };
    var select: std.Io.Select(Race) = .init(child.io, &.{});
    defer select.cancelDiscard();
    try select.concurrent(.ready, nextAcknowledgement, .{ child, request, nonce });
    try select.concurrent(.timeout, sleep, .{ child.io, timeout_ms });
    switch (try select.await()) {
        .ready => |ready| try ready,
        .timeout => return error.AcknowledgementTimeout,
    }
}

test {
    _ = @import("request_run_test.zig");
}
