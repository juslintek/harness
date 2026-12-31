//! The agents HTTP routes, routes.ts and the state of api.ts: list, link, login, models, key
//! status and key save, and the Ollaya probe. `Ctx` holds what api.ts keeps in module variables
//! (discovery cache, logins in flight, probes in flight) plus the specs and the secrets store.
//! Everything behind `/api/agents` needs an instance admin; the session gate has checked that.
const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const process_mod = @import("../runtimes/process.zig");
const raw_process = @import("../runtimes/raw_process.zig");
const sqlite = @import("../db/sqlite.zig");
const discover = @import("discover.zig");
const keys = @import("keys.zig");
const models_mod = @import("models.zig");
const ollaya = @import("ollaya.zig");
const runner_mod = @import("runner.zig");
const specs_mod = @import("specs.zig");

const App = app_mod.App;
const State = app_mod.State;
const Io = std.Io;
const Spec = specs_mod.Spec;
const Pid = std.posix.pid_t;

extern "c" fn harness_raw_waitid(pid: Pid, exited: *c_int, error_number: *c_int) c_int;
extern "c" fn harness_raw_group_state(pgid: Pid, leader: Pid, error_number: *c_int) c_int;
extern "c" fn harness_raw_signal_group(pgid: Pid, signal_number: c_int, error_number: *c_int) c_int;

/// `CACHE_MS`
const cache_ms: i64 = 60_000;
/// `LOGIN_TIMEOUT_MS`
const login_timeout_ms: i64 = 600_000;

pub const AccountOperation = struct {
    pub const Kind = enum { login, probe, removal };
    active: ?Kind = null,
    cleanup: runner_mod.LogoutCleanup = .{},
    cleanup_kind: Kind = .removal,
};

pub const DeployProbe = struct {
    mutex: Io.Mutex = .init,
    pending: ?raw_process.Failure = null,

    pub fn clear(self: *DeployProbe) bool {
        if (self.pending) |*failure| {
            _ = failure.retryCleanup();
            if (failure.survivor != null or failure.cleanup_error != null) return false;
        }
        self.pending = null;
        return true;
    }
};

pub const Work = opaque {};

const WorkOwner = struct {
    state: enum { live, released, failed } = .live,
    borrows: usize = 0,
    failure: ?anyerror = null,
};

pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// The harness home (HARNESS_HOME, expanded); outlives the context.
    home: []const u8,
    /// The server's environment; outlives the context.
    env: *const std.process.Environ.Map,
    specs: []const Spec,
    specs_arena: std.heap.ArenaAllocator,
    process_runner: runner_mod.ProcessRunner,
    /// What discovery, models and the key store run commands through; tests swap it.
    runner: runner_mod.Runner,
    keys: keys.Store,
    flights: models_mod.Flights = .{},
    /// Hooked up by the runtimes slice; without it the ACP model probe answers 502.
    list_acp: ?models_mod.ListAcp = null,
    probe_timeout_ms: i64 = discover.probe_timeout_ms,
    login_timeout_ms: i64 = login_timeout_ms,
    /// SIGTERM to SIGKILL for a login that outlives its timeout.
    login_grace_ms: i64 = runner_mod.kill_grace_ms,
    ollaya_timeout_ms: i64 = ollaya.health_timeout_ms,
    /// Guards `cache` and `logins`.
    mutex: Io.Mutex = .init,
    cache: ?discover.Snapshot = null,
    logins: std.StringHashMapUnmanaged(*LoginRun) = .empty,
    account_changed: Io.Condition = .init,
    login_tasks: Io.Group = .init,
    account_operations: std.StringHashMapUnmanaged(AccountOperation) = .empty,
    deploy_probes: [2]DeployProbe = @splat(.{}),
    deploy_transport: DeployProbe = .{},
    drain_state: enum { open, draining, drained, failed } = .open,
    active_work: usize = 0,
    work_owners: std.AutoHashMapUnmanaged(*const Work, *WorkOwner) = .empty,
    finalization_failure: ?anyerror = null,
    drain_timeout_ms: i64 = 5_000,

    /// On the heap: the pieces point at each other. `home` and `env` must outlive the result.
    pub fn create(gpa: std.mem.Allocator, io: Io, home: []const u8, env: *const std.process.Environ.Map) !*Ctx {
        const self = try gpa.create(Ctx);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .home = home,
            .env = env,
            .specs = &.{},
            .specs_arena = .init(gpa),
            .process_runner = .{ .gpa = gpa, .io = io, .base_env = env },
            // `runner()` only takes the address, which is final: `self` is on the heap.
            .runner = runner_mod.ProcessRunner.runner(&self.process_runner),
            .keys = .{ .gpa = gpa, .io = io, .home = home, .env = env, .runner = runner_mod.ProcessRunner.runner(&self.process_runner) },
        };
        errdefer self.specs_arena.deinit();
        const arena = self.specs_arena.allocator();
        const paths: specs_mod.Paths = .{ .adapter_dir = try adapterDir(arena, io), .home = env.get("HOME") orelse "" };
        self.specs = try specs_mod.load(arena, env, try specs_mod.builtin(arena, paths));
        return self;
    }

    fn adapterDir(arena: std.mem.Allocator, io: Io) ![]const u8 {
        const exe_dir = std.process.executableDirPathAlloc(io, arena) catch return "node_modules/.bin";
        return adapterDirAt(arena, io, exe_dir);
    }

    fn adapterDirAt(arena: std.mem.Allocator, io: Io, exe_dir: []const u8) ![]const u8 {
        const bundled = try std.fs.path.resolve(arena, &.{ exe_dir, "../adapters/.bin" });
        const stat = std.Io.Dir.cwd().statFile(io, bundled, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                arena.free(bundled);
                return std.fs.path.resolve(arena, &.{ exe_dir, "../../../code/node_modules/.bin" });
            },
            else => {
                arena.free(bundled);
                return err;
            },
        };
        if (stat.kind != .directory) {
            arena.free(bundled);
            return error.NotAdapterDirectory;
        }
        return bundled;
    }

    /// Commands of discovery, models and the key store go through this runner.
    pub fn setRunner(self: *Ctx, runner: runner_mod.Runner) void {
        self.runner = runner;
        self.keys.runner = runner;
    }

    pub fn stopLogins(self: *Ctx) void {
        self.login_tasks.cancel(self.io);
    }

    pub fn admitWork(self: *Ctx) !*Work {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.drain_state != .open) return error.AgentAdmissionClosed;
        const owner = try self.gpa.create(WorkOwner);
        errdefer self.gpa.destroy(owner);
        owner.* = .{};
        const admission: *Work = @ptrCast(owner);
        try self.work_owners.put(self.gpa, admission, owner);
        self.active_work += 1;
        return admission;
    }

    fn workOwner(self: *Ctx, admission: *const Work) !*WorkOwner {
        const owner = self.work_owners.get(admission) orelse return error.AgentAdmissionUnknown;
        if (owner.state != .live) return error.AgentAdmissionExpired;
        return owner;
    }

    pub fn checkWork(self: *Ctx, admission: *const Work) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = try self.workOwner(admission);
    }

    pub fn borrowWork(self: *Ctx, admission: *const Work) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const owner = try self.workOwner(admission);
        owner.borrows += 1;
    }

    pub fn returnWork(self: *Ctx, admission: *const Work) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const owner = try self.workOwner(admission);
        if (owner.borrows == 0) return error.AgentAdmissionNotBorrowed;
        owner.borrows -= 1;
    }

    pub fn releaseWork(self: *Ctx, admission: *const Work) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const owner = try self.workOwner(admission);
        if (owner.borrows != 0) return error.AgentAdmissionBorrowed;
        owner.state = .released;
        self.active_work -= 1;
        self.account_changed.broadcast(self.io);
    }

    pub fn failWork(self: *Ctx, admission: *const Work, failure: anyerror) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const owner = try self.workOwner(admission);
        if (owner.borrows != 0) return error.AgentAdmissionBorrowed;
        owner.state = .failed;
        owner.failure = failure;
        if (self.finalization_failure == null) self.finalization_failure = failure;
        self.drain_state = .failed;
        self.account_changed.broadcast(self.io);
    }

    pub fn beginWork(self: *Ctx) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.drain_state != .open) return error.AgentAdmissionClosed;
        self.active_work += 1;
    }

    pub fn endWork(self: *Ctx) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(self.active_work > 0);
        self.active_work -= 1;
        self.account_changed.broadcast(self.io);
    }

    pub fn shutdownChecked(self: *Ctx) !void {
        self.mutex.lockUncancelable(self.io);
        switch (self.drain_state) {
            .drained => {
                self.mutex.unlock(self.io);
                return;
            },
            .draining, .failed => {
                const failure = self.finalization_failure orelse error.AgentDrainUnconfirmed;
                self.mutex.unlock(self.io);
                return failure;
            },
            .open => self.drain_state = .draining,
        }
        var running = self.logins.valueIterator();
        while (running.next()) |entry| entry.*.stop_requested.store(true, .release);
        self.account_changed.broadcast(self.io);
        self.mutex.unlock(self.io);
        errdefer {
            self.mutex.lockUncancelable(self.io);
            self.drain_state = .failed;
            self.mutex.unlock(self.io);
        }
        self.login_tasks.cancel(self.io);
        const deadline = loginDeadline(self.io, self.drain_timeout_ms);
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const failure = self.finalization_failure;
            var active = self.active_work != 0;
            var operations = self.account_operations.valueIterator();
            while (operations.next()) |entry| active = active or entry.active != null;
            self.mutex.unlock(self.io);
            if (failure) |err| return err;
            if (!active) break;
            if (loginExpired(self.io, deadline)) return error.AgentWorkUnconfirmed;
            try self.io.sleep(.fromMilliseconds(login_poll_ms), .awake);
        }
        var unconfirmed = false;
        var logins = self.logins.valueIterator();
        while (logins.next()) |entry| {
            entry.*.cleanup() catch {
                unconfirmed = true;
                continue;
            };
        }
        var operations = self.account_operations.valueIterator();
        while (operations.next()) |entry| {
            _ = entry.cleanup.retry() catch {
                unconfirmed = true;
                continue;
            };
        }
        for (&self.deploy_probes) |*probe_owner| {
            if (!probe_owner.clear()) unconfirmed = true;
        }
        if (!self.deploy_transport.clear()) unconfirmed = true;
        if (unconfirmed) return error.AgentCleanupUnconfirmed;
        self.mutex.lockUncancelable(self.io);
        self.drain_state = .drained;
        self.mutex.unlock(self.io);
    }

    pub fn destroy(self: *Ctx) void {
        if (self.drain_state == .failed or self.drain_state == .draining or self.active_work != 0) return;
        const checked = self.drain_state == .drained;
        if (!checked) self.stopLogins();
        var logins = self.logins.valueIterator();
        while (logins.next()) |entry| {
            const run = entry.*;
            if (!checked) run.cleanup() catch |err| std.log.warn("agent login cleanup remains unconfirmed at shutdown: {t}", .{err});
            run.destroy();
        }
        if (self.cache) |*snapshot| snapshot.deinit();
        self.logins.deinit(self.gpa);
        var operations = self.account_operations.iterator();
        while (operations.next()) |entry| {
            if (!checked) _ = entry.value_ptr.cleanup.retry() catch false;
            self.gpa.free(entry.key_ptr.*);
        }
        self.account_operations.deinit(self.gpa);
        for (&self.deploy_probes) |*discovery| {
            if (!checked and !discovery.clear()) std.log.err("deploy discovery process cleanup could not be confirmed", .{});
        }
        if (!checked and !self.deploy_transport.clear()) std.log.err("deploy transport process cleanup could not be confirmed", .{});
        var work_owners = self.work_owners.valueIterator();
        while (work_owners.next()) |owner| self.gpa.destroy(owner.*);
        self.work_owners.deinit(self.gpa);
        self.flights.deinit(self.gpa);
        self.specs_arena.deinit();
        self.gpa.destroy(self);
    }

    fn probe(self: *const Ctx) discover.Probe {
        const key = self.env.get("GEMINI_API_KEY");
        return .{ .runner = self.runner, .timeout_ms = self.probe_timeout_ms, .gemini_key = key != null and key.?.len > 0 };
    }

    /// `discovered`: the cached pass while it is under a minute old, else a new one. The answer is a
    /// copy in `arena`, so a pass that replaces the cache meanwhile does not pull it away.
    fn discovered(self: *Ctx, arena: std.mem.Allocator) ![]discover.Discovered {
        const started = ids.nowMs(self.io);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.cache) |*snapshot| if (started - snapshot.at <= cache_ms) return snapshot.cloneInto(arena);
        }
        var fresh = try discover.discoverAll(self.gpa, self.io, self.probe(), self.specs, started);
        errdefer fresh.deinit();
        const answer = try fresh.cloneInto(arena);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.cache) |*old| old.deinit();
        self.cache = fresh;
        return answer;
    }

    fn invalidate(self: *Ctx) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.cache) |*snapshot| snapshot.deinit();
        self.cache = null;
    }
};

// ---- GET /api/agents ----

pub const View = struct {
    id: []const u8,
    name: []const u8,
    lane: []const u8,
    installed: bool,
    path: ?[]const u8,
    version: ?[]const u8,
    loggedIn: ?bool,
    @"error": ?[]const u8,
    canLogin: bool,
    enabled: bool,
    models: []const models_mod.Model,
};

const Link = struct { agent_id: []const u8, enabled: bool };
const ModelRow = struct { agent_id: []const u8, model: models_mod.Model };
const Stored = struct { links: []const Link, models: []const ModelRow };

const LoadError = sqlite.Error || std.mem.Allocator.Error || error{NoDatabase};

fn loadLocked(arena: *const std.mem.Allocator, state: *State) LoadError!Stored {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    const a = arena.*;
    var links: std.ArrayList(Link) = .empty;
    {
        const stmt = try db.prepare("SELECT agent_id, enabled FROM agent_links");
        defer stmt.finalize();
        while (try stmt.step()) try links.append(a, .{
            .agent_id = try stmt.textAlloc(a, 0) orelse return error.Step,
            .enabled = stmt.int(1) == 1,
        });
    }
    var rows: std.ArrayList(ModelRow) = .empty;
    {
        const stmt = try db.prepare("SELECT agent_id, model_id, name FROM agent_models ORDER BY name");
        defer stmt.finalize();
        while (try stmt.step()) try rows.append(a, .{
            .agent_id = try stmt.textAlloc(a, 0) orelse return error.Step,
            .model = .{
                .id = try stmt.textAlloc(a, 1) orelse return error.Step,
                .name = try stmt.textAlloc(a, 2) orelse return error.Step,
            },
        });
    }
    return .{ .links = links.items, .models = rows.items };
}

/// `listAgents`
pub fn listViews(ctx: *Ctx, app: *App, arena: std.mem.Allocator) ![]View {
    try ctx.beginWork();
    defer ctx.endWork();
    const found = try ctx.discovered(arena);
    const stored = try app.withLock(&arena, loadLocked);
    const views = try arena.alloc(View, ctx.specs.len);
    for (ctx.specs, views) |spec, *view| {
        var info: ?discover.Discovered = null;
        for (found) |item| if (std.mem.eql(u8, item.id, spec.id)) {
            info = item;
            break;
        };
        var enabled = false;
        for (stored.links) |stored_link| if (std.mem.eql(u8, stored_link.agent_id, spec.id)) {
            enabled = stored_link.enabled;
            break;
        };
        var own: std.ArrayList(models_mod.Model) = .empty;
        for (stored.models) |row| if (std.mem.eql(u8, row.agent_id, spec.id)) try own.append(arena, row.model);
        view.* = .{
            .id = spec.id,
            .name = spec.name,
            .lane = @tagName(spec.lane),
            .installed = if (info) |item| item.installed else false,
            .path = if (info) |item| item.path else null,
            .version = if (info) |item| item.version else null,
            .loggedIn = if (info) |item| item.logged_in else null,
            .@"error" = if (info) |item| item.err else null,
            .canLogin = spec.login_args != null,
            .enabled = enabled,
            .models = own.items,
        };
    }
    return views;
}

fn context(call: *routes.Call) ?*Ctx {
    return call.services.agents;
}

pub fn list(call: *routes.Call) anyerror!void {
    const ctx = context(call) orelse return routes.notImplemented(call);
    const views = try listViews(ctx, call.services.app, call.res.arena);
    if (call.services.manager) |manager| if (manager.fresh_linux) |fresh| {
        for (views) |*view| {
            if (!std.mem.eql(u8, view.id, fresh.agent_id)) continue;
            view.installed = true;
            view.enabled = true;
            view.path = fresh.agent_executable;
            view.version = null;
            view.loggedIn = null;
            view.@"error" = null;
            view.canLogin = false;
        }
    };
    try headers.sendJson(call.res, views);
}

// ---- keys ----

const KeyStatusOut = struct { provider: []const u8, source: ?[]const u8, legacyLeft: bool };

pub fn keyStatus(call: *routes.Call) anyerror!void {
    const ctx = context(call) orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    const arena = call.res.arena;
    var diag: keys.Diag = .{};
    const status = ctx.keys.status(arena, &diag) catch |err| return keysFailure(call.res, err, diag);
    const out = try arena.alloc(KeyStatusOut, status.len);
    for (status, out) |entry, *slot| slot.* = .{
        .provider = @tagName(entry.provider),
        .source = if (entry.source) |source| @tagName(source) else null,
        .legacyLeft = entry.legacy_left,
    };
    try headers.sendJson(call.res, out);
}

/// A plain `Error` in TS is a 400 with its message (`routeError`); anything else is a 500.
fn keysFailure(res: *@import("httpz").Response, err: anyerror, diag: keys.Diag) anyerror!void {
    if (err == error.StoreRefused) return headers.sendError(res, 400, diag.message);
    return err;
}

/// `/^[\x20-\x7e]{20,400}$/`
fn validKey(key: []const u8) bool {
    if (key.len < 20 or key.len > 400) return false;
    for (key) |byte| if (byte < 0x20 or byte > 0x7e) return false;
    return true;
}

pub fn freshStepUp(call: *routes.Call) !bool {
    const actor = call.actor orelse return error.Unauthorized;
    return middleware.requireStepUp(call.res, actor, ids.nowMs(call.services.app.io));
}

pub fn keySave(call: *routes.Call) anyerror!void {
    const ctx = context(call) orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    if (!try freshStepUp(call)) return;
    const name = call.req.param("provider") orelse return headers.sendError(call.res, 404, "unknown provider");
    const provider = std.meta.stringToEnum(keys.Provider, name) orelse return headers.sendError(call.res, 404, "unknown provider");
    const Body = struct { key: json.Str };
    const body = headers.parseBody(Body, call.req) catch return headers.sendError(call.res, 400, "invalid key");
    if (!validKey(body.key.text)) return headers.sendError(call.res, 400, "invalid key");
    var diag: keys.Diag = .{};
    ctx.keys.put(call.res.arena, &diag, provider, body.key.text) catch |err| return keysFailure(call.res, err, diag);
    try headers.sendJson(call.res, .{ .ok = true });
}

pub fn ollayaStatus(call: *routes.Call) anyerror!void {
    const ctx = context(call) orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    const base = ctx.env.get("OLLAYA_URL") orelse ollaya.default_url;
    const answer = try ollaya.status(ctx.gpa, call.res.arena, ctx.io, base, ctx.ollaya_timeout_ms);
    try headers.sendJson(call.res, .{ .up = answer.up, .version = answer.version });
}

// ---- link ----

const LinkArgs = struct { id: []const u8, enabled: bool, now: i64 };

fn linkLocked(db: sqlite.Db, args: LinkArgs) !void {
    try codes.execute(db,
        \\INSERT INTO agent_links (agent_id, enabled, updated_at) VALUES (?, ?, ?)
        \\ ON CONFLICT(agent_id) DO UPDATE SET enabled = excluded.enabled, updated_at = excluded.updated_at
    , &.{ .{ .text = args.id }, .{ .int = @intFromBool(args.enabled) }, .{ .int = args.now } });
    if (!args.enabled) return;
    try codes.execute(db,
        \\INSERT OR IGNORE INTO agent_accounts (id, runtime, kind, label, home, state, max_concurrent, created_at, updated_at)
        \\VALUES ('default:' || ?1, ?1, 'login', 'default', NULL, 'unknown', CASE ?1 WHEN 'codex' THEN 1 ELSE 2 END, ?2, ?2)
    , &.{ .{ .text = args.id }, .{ .int = args.now } });
    if (!try codes.exists(db, "SELECT 1 FROM agent_accounts WHERE id = 'default:' || ?", &.{.{ .text = args.id }}))
        return error.DefaultAccountMissing;
}

pub fn link(call: *routes.Call) anyerror!void {
    const ctx = context(call) orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    if (!try freshStepUp(call)) return;
    const spec = findSpec(ctx, call) orelse return headers.sendError(call.res, 404, "unknown agent");
    const Body = struct { enabled: bool };
    const body = try headers.parseBody(Body, call.req);
    const app = call.services.app;
    try codes.runTx(app, LinkArgs{ .id = spec.id, .enabled = body.enabled, .now = ids.nowMs(app.io) }, linkLocked);
    try headers.sendJson(call.res, .{ .ok = true });
}

fn findSpec(ctx: *const Ctx, call: *routes.Call) ?*const Spec {
    return specs_mod.find(ctx.specs, call.req.param("id") orelse return null);
}

// ---- models ----

pub fn refreshModels(call: *routes.Call) anyerror!void {
    const ctx = context(call) orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    const app = call.services.app;
    const id = call.req.param("id") orelse return headers.sendError(call.res, 404, "unknown agent");
    const deps: models_mod.Deps = .{ .app = app, .specs = ctx.specs, .runner = ctx.runner, .list_acp = ctx.list_acp };
    const outcome = try ctx.flights.refresh(ctx.gpa, ctx.io, call.res.arena, deps, id, ids.nowMs(ctx.io));
    switch (outcome) {
        .models => |found| try headers.sendJson(call.res, .{ .models = found }),
        .refused => |refused| try headers.sendError(call.res, refused.status, refused.message),
        .conflict => try headers.sendError(call.res, 409, "conflict"),
    }
}

// ---- login ----

pub const LoginStart = union(enum) {
    started: []const []const u8,
    failed: []const u8,
};

const login_poll_ms = 10;
const login_cleanup_ms = 2_000;
const login_cleanup_error = "login process group exit could not be confirmed";

const LoginRun = struct {
    ctx: *Ctx,
    child: std.process.Child,
    pgid: Pid,
    id: []const u8,
    account_app: ?*App,
    spec: *const Spec,
    stop_requested: std.atomic.Value(bool) = .init(false),
    watching: bool = true,

    fn leaderExited(run: *LoginRun) !bool {
        var exited: c_int = 0;
        var error_number: c_int = 0;
        if (harness_raw_waitid(run.pgid, &exited, &error_number) != 0) return error.LeaderObservationFailed;
        return exited != 0;
    }

    fn signal(run: *LoginRun, sig: std.posix.SIG) !void {
        std.debug.assert(run.child.id != null);
        var error_number: c_int = 0;
        if (harness_raw_signal_group(run.pgid, @intCast(@backingInt(sig)), &error_number) < 0)
            return error.GroupSignalFailed;
    }

    fn remainingMembers(run: *LoginRun) !bool {
        var error_number: c_int = 0;
        const state = harness_raw_group_state(run.pgid, run.pgid, &error_number);
        if (state < 0) return error.GroupStateFailed;
        return state != 0;
    }

    fn waitForExit(run: *LoginRun) !bool {
        const io = run.ctx.io;
        var deadline = loginDeadline(io, run.ctx.login_timeout_ms);
        var sent_term = false;
        while (!run.stop_requested.load(.acquire)) {
            if (try run.leaderExited()) return true;
            if (loginExpired(io, deadline)) {
                if (sent_term) return true;
                try run.signal(.TERM);
                sent_term = true;
                deadline = loginDeadline(io, run.ctx.login_grace_ms);
            }
            try io.sleep(.fromMilliseconds(login_poll_ms), .awake);
        }
        return false;
    }

    fn cleanup(run: *LoginRun) !void {
        const io = run.ctx.io;
        const previous = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(previous);
        const deadline = loginDeadline(io, login_cleanup_ms);
        var sent_kill = false;
        while (run.child.id != null) {
            if (try run.leaderExited()) {
                if (builtin.os.tag == .macos) {
                    if (!try run.remainingMembers()) {
                        _ = try run.child.wait(io);
                        return;
                    }
                } else if (sent_kill) {
                    _ = try run.child.wait(io);
                    break;
                }
            }
            if (!sent_kill) {
                try run.signal(.KILL);
                sent_kill = true;
            }
            if (loginExpired(io, deadline)) return error.GroupSurvivedKill;
            try io.sleep(.fromMilliseconds(login_poll_ms), .awake);
        }
        while (process_mod.groupExists(run.pgid)) {
            if (loginExpired(io, deadline)) return error.GroupSurvivedKill;
            try io.sleep(.fromMilliseconds(login_poll_ms), .awake);
        }
    }

    fn destroy(run: *LoginRun) void {
        run.ctx.gpa.free(run.id);
        run.ctx.gpa.destroy(run);
    }
};

fn loginDeadline(io: Io, ms: i64) Io.Clock.Timestamp {
    return Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(ms), .clock = .awake });
}

fn loginExpired(io: Io, deadline: Io.Clock.Timestamp) bool {
    return Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds >= deadline.raw.nanoseconds;
}

fn watchLogin(run: *LoginRun) void {
    const probe = run.waitForExit() catch false;
    const ctx = run.ctx;
    run.cleanup() catch |err| {
        ctx.mutex.lockUncancelable(ctx.io);
        run.watching = false;
        run.account_app = null;
        ctx.account_changed.broadcast(ctx.io);
        ctx.mutex.unlock(ctx.io);
        std.log.warn("agent login cleanup needs retry: {t}", .{err});
        return;
    };

    ctx.mutex.lockUncancelable(ctx.io);
    _ = ctx.logins.remove(run.id);
    if (ctx.cache) |*snapshot| snapshot.deinit();
    ctx.cache = null;
    ctx.account_changed.broadcast(ctx.io);
    ctx.mutex.unlock(ctx.io);
    defer run.destroy();
    if (probe and !run.stop_requested.load(.acquire)) if (run.account_app) |app| {
        ctx.io.checkCancel() catch return;
        @import("account_routes.zig").probeAfterLogin(app, ctx, run.spec, run.id);
    };
}

fn retryLoginCleanup(ctx: *Ctx, run: *LoginRun) !void {
    run.cleanup() catch return error.LoginExitUnconfirmed;
    _ = ctx.logins.remove(run.id);
    if (ctx.cache) |*snapshot| snapshot.deinit();
    ctx.cache = null;
    run.destroy();
}

pub fn stopAccountLogin(ctx: *Ctx, id: []const u8) !void {
    ctx.mutex.lockUncancelable(ctx.io);
    defer ctx.mutex.unlock(ctx.io);
    while (ctx.logins.get(id)) |run| {
        if (!run.watching) return retryLoginCleanup(ctx, run);
        run.stop_requested.store(true, .release);
        ctx.account_changed.waitUncancelable(ctx.io, &ctx.mutex);
    }
}

const AccountLogin = struct {
    id: []const u8,
    app: *App,
    home: ?specs_mod.EnvPair,
};

/// `startLogin`: a second request while one runs gets the same command back.
pub fn startLogin(ctx: *Ctx, arena: std.mem.Allocator, spec: *const Spec, account: ?AccountLogin) !LoginStart {
    const command = spec.login_args.?;
    const id = if (account) |target| target.id else spec.id;
    ctx.mutex.lockUncancelable(ctx.io);
    defer ctx.mutex.unlock(ctx.io);
    if (ctx.drain_state != .open) return error.AgentAdmissionClosed;
    if (ctx.logins.get(id)) |existing| {
        if (existing.watching) return .{ .started = command };
        retryLoginCleanup(ctx, existing) catch return .{ .failed = login_cleanup_error };
    }

    var env = if (account != null) try ctx.env.clone(ctx.gpa) else null;
    defer if (env) |*map| map.deinit();
    if (account) |target| if (target.home) |home| try env.?.put(home.name, home.value);

    try ctx.logins.ensureUnusedCapacity(ctx.gpa, 1);
    const owned_id = try ctx.gpa.dupe(u8, id);
    const run = ctx.gpa.create(LoginRun) catch |err| {
        ctx.gpa.free(owned_id);
        return err;
    };
    run.ctx = ctx;
    run.id = owned_id;
    var registered = false;
    defer if (!registered) run.destroy();
    const child = std.process.spawn(ctx.io, .{
        .argv = command,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
        .environ_map = if (env) |*map| map else null,
    }) catch return .{ .failed = try std.fmt.allocPrint(arena, "{s} could not be started, is it installed?", .{command[0]}) };
    run.* = .{
        .ctx = ctx,
        .child = child,
        .pgid = child.id.?,
        .id = owned_id,
        .account_app = if (account) |target| target.app else null,
        .spec = spec,
    };
    ctx.logins.putAssumeCapacityNoClobber(owned_id, run);
    registered = true;
    ctx.login_tasks.concurrent(ctx.io, watchLogin, .{run}) catch |err| {
        run.cleanup() catch {
            run.watching = false;
            run.account_app = null;
            return .{ .failed = login_cleanup_error };
        };
        _ = ctx.logins.remove(id);
        registered = false;
        return err;
    };
    return .{ .started = command };
}

pub fn login(call: *routes.Call) anyerror!void {
    const ctx = context(call) orelse return routes.notImplemented(call);
    if (!try freshStepUp(call)) return;
    const spec = findSpec(ctx, call) orelse return headers.sendError(call.res, 404, "no login command");
    if (spec.login_args == null) return headers.sendError(call.res, 404, "no login command");
    switch (try startLogin(ctx, call.res.arena, spec, null)) {
        .started => |command| try headers.sendJson(call.res, .{ .command = command }),
        .failed => |message| try headers.sendError(call.res, 409, message),
    }
}

test "agents: bundled adapters survive a checkout-independent executable layout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const exe_dir = try std.fs.path.join(gpa, &.{ root, "version/bin" });
    defer gpa.free(exe_dir);
    try tmp.dir.createDirPath(io, "version/bin");
    const development = try Ctx.adapterDirAt(gpa, io, exe_dir);
    defer gpa.free(development);
    const expected_dev = try std.fs.path.resolve(gpa, &.{ exe_dir, "../../../code/node_modules/.bin" });
    defer gpa.free(expected_dev);
    try std.testing.expectEqualStrings(expected_dev, development);
    try tmp.dir.createDirPath(io, "version/adapters/.bin");
    const bundled = try Ctx.adapterDirAt(gpa, io, exe_dir);
    defer gpa.free(bundled);
    const expected = try std.fs.path.join(gpa, &.{ root, "version/adapters/.bin" });
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, bundled);
    try tmp.dir.deleteDir(io, "version/adapters/.bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "version/adapters/.bin", .data = "invalid" });
    try std.testing.expectError(error.NotAdapterDirectory, Ctx.adapterDirAt(gpa, io, exe_dir));
}

test {
    _ = @import("routes_test.zig");
    _ = @import("checked_drain_test.zig");
}
