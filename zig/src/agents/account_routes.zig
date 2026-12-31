const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const query = @import("../http/query.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const logs = @import("../logs/api.zig");
const log_repo = @import("../logs/repo.zig");
const account_probe = @import("account_probe.zig");
const discover = @import("discover.zig");
const LogoutCleanup = @import("runner.zig").LogoutCleanup;
const agents = @import("routes.zig");
const Ctx = agents.Ctx;
const AccountOperation = agents.AccountOperation;
const specs = @import("specs.zig");

const View = struct {
    id: []const u8,
    runtime: []const u8,
    kind: []const u8,
    label: []const u8,
    home: ?[]const u8,
    state: []const u8,
    identityHint: ?[]const u8,
    maxConcurrent: i64,
    priority: i64,
    exhaustedUntil: ?i64,
    lastProbeAt: ?i64,
    createdAt: i64,
    updatedAt: i64,
};

const Request = struct {
    arena: std.mem.Allocator,
    runtime: []const u8,
};

const account_columns = "id, runtime, kind, label, home, state, identity_hint, max_concurrent," ++
    " priority, exhausted_until, last_probe_at, created_at, updated_at";

fn readView(rows: sqlite.Stmt, arena: std.mem.Allocator) !View {
    return .{
        .id = (try rows.textAlloc(arena, 0)) orelse return error.CorruptAccount,
        .runtime = (try rows.textAlloc(arena, 1)) orelse return error.CorruptAccount,
        .kind = (try rows.textAlloc(arena, 2)) orelse return error.CorruptAccount,
        .label = (try rows.textAlloc(arena, 3)) orelse return error.CorruptAccount,
        .home = try rows.textAlloc(arena, 4),
        .state = (try rows.textAlloc(arena, 5)) orelse return error.CorruptAccount,
        .identityHint = try rows.textAlloc(arena, 6),
        .maxConcurrent = rows.int(7),
        .priority = rows.int(8),
        .exhaustedUntil = if (rows.isNull(9)) null else rows.int(9),
        .lastProbeAt = if (rows.isNull(10)) null else rows.int(10),
        .createdAt = rows.int(11),
        .updatedAt = rows.int(12),
    };
}

fn readLocked(db: sqlite.Db, request: Request) ![]View {
    const rows = try codes.prepared(db, "SELECT " ++ account_columns ++
        " FROM agent_accounts WHERE runtime = ? ORDER BY priority DESC, created_at, id", &.{.{ .text = request.runtime }});
    defer rows.finalize();

    var views: std.ArrayList(View) = .empty;
    while (try rows.step()) try views.append(request.arena, try readView(rows, request.arena));
    return views.items;
}

pub fn list(call: *routes.Call) anyerror!void {
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("id") orelse "");
    const spec = specs.find(ctx.specs, id) orelse return headers.sendError(call.res, 404, "unknown agent");
    const views = try codes.run(call.services.app, Request{ .arena = arena, .runtime = spec.id }, readLocked);
    try headers.sendJson(call.res, views);
}

const eql = std.mem.eql;
const Dir = std.Io.Dir;

const Mutation = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    runtime: []const u8,
    id: []const u8,
    now: i64,
};

fn readAccount(db: sqlite.Db, mutation: Mutation) !View {
    const rows = try codes.prepared(db, "SELECT " ++ account_columns ++
        " FROM agent_accounts WHERE runtime = ? AND id = ?", &.{
        .{ .text = mutation.runtime },
        .{ .text = mutation.id },
    });
    defer rows.finalize();
    if (!try rows.step()) return error.UnknownAccount;
    return readView(rows, mutation.arena);
}

fn audit(db: sqlite.Db, mutation: Mutation, kind: []const u8, label: []const u8, detail: []const u8) !void {
    const body = try std.fmt.allocPrint(mutation.arena, "{s} {s}{s}{s}", .{
        mutation.id, label, if (detail.len > 0) " " else "", detail,
    });
    const clean = try logs.redactSecrets(mutation.arena, body);
    const id = ids.uuidV7(mutation.io);
    const stmt = try codes.prepared(db, "INSERT INTO events (id, ts, agent, kind, source, account_id) VALUES (?, ?, ?, ?, 'accounts', ?) RETURNING rowid", &.{ .{ .text = &id }, .{ .int = ids.nowMs(mutation.io) }, .{ .text = mutation.runtime }, .{ .text = kind }, .{ .text = mutation.id } });
    defer stmt.finalize();
    if (!try stmt.step()) return error.AuditInsertFailed;
    const rowid = stmt.int(0);
    _ = try stmt.step();
    try log_repo.indexEvent(db, rowid, null, clean, null);
}

const Add = struct {
    mutation: Mutation,
    label: []const u8,
    home: []const u8,
};

fn createAccount(db: sqlite.Db, args: Add) !View {
    const m = args.mutation;
    const n = try codes.touched(db,
        \\INSERT INTO agent_accounts (id, runtime, kind, label, home, state, max_concurrent, created_at, updated_at)
        \\VALUES (?, ?, 'login', ?, ?, 'pending', ?, ?, ?)
        \\ON CONFLICT(runtime, label) DO NOTHING RETURNING id
    , &.{
        .{ .text = m.id },                                     .{ .text = m.runtime }, .{ .text = args.label }, .{ .text = args.home },
        .{ .int = if (eql(u8, m.runtime, "codex")) 1 else 2 }, .{ .int = m.now },      .{ .int = m.now },
    });
    if (n == 0) return error.DuplicateLabel;
    try audit(db, m, "account.added", args.label, "");
    return readAccount(db, m);
}

fn validLabel(label: []const u8) bool {
    if (label.len == 0 or label.len > 64 or !std.ascii.isAlphanumeric(label[0])) return false;
    for (label[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, " ._@+-", byte) == null) return false;
    }
    return true;
}

fn newMutation(call: *routes.Call, ctx: *Ctx, runtime: []const u8, id: []const u8) Mutation {
    return .{ .arena = call.res.arena, .io = ctx.io, .runtime = runtime, .id = id, .now = ids.nowMs(ctx.io) };
}

fn runtimeSpec(call: *routes.Call, ctx: *Ctx) !?*const specs.Spec {
    const id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse "");
    return specs.find(ctx.specs, id);
}

pub fn add(call: *routes.Call) anyerror!void {
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    if (!try agents.freshStepUp(call)) return;
    const body = headers.parseBody(struct { label: json.Str }, call.req) catch
        return headers.sendError(call.res, 400, "invalid label");
    const label = body.label.text;
    if (!validLabel(label)) return headers.sendError(call.res, 400, "invalid label");
    const spec = (try runtimeSpec(call, ctx)) orelse return headers.sendError(call.res, 404, "unknown agent");
    if (!spec.account_isolation) return headers.sendError(call.res, 409, "this runtime is not enabled for extra accounts yet");
    if (std.ascii.eqlIgnoreCase(label, "default"))
        return headers.sendError(call.res, 409, "the label default is reserved for the runtime's own login");

    const arena = call.res.arena;
    const id = ids.uuidV7(ctx.io);
    const cwd = Dir.cwd();
    const canonical_home = try cwd.realPathFileAlloc(ctx.io, ctx.home, arena);
    const root_path = try std.fs.path.join(arena, &.{ canonical_home, "accounts" });
    const home = try std.fs.path.join(arena, &.{ root_path, &id });
    _ = try cwd.createDirPathStatus(ctx.io, root_path, .fromMode(0o700));
    var root = try cwd.openDir(ctx.io, root_path, .{ .follow_symlinks = false });
    defer root.close(ctx.io);
    try root.createDir(ctx.io, &id, .fromMode(0o700));
    var persisted = false;
    defer if (!persisted) root.deleteDir(ctx.io, &id) catch {};

    var account_dir = try root.openDir(ctx.io, &id, .{ .follow_symlinks = false, .iterate = true });
    defer account_dir.close(ctx.io);
    try account_dir.setPermissions(ctx.io, .fromMode(0o700));
    const account = codes.runTx(call.services.app, Add{
        .mutation = newMutation(call, ctx, spec.id, &id),
        .label = label,
        .home = home,
    }, createAccount) catch |err| switch (err) {
        error.DuplicateLabel => return headers.sendError(call.res, 409, try std.fmt.allocPrint(
            arena,
            "an account named {s} already exists for {s}",
            .{ label, spec.id },
        )),
        else => return err,
    };
    persisted = true;
    call.res.status = 201;
    try headers.sendJson(call.res, account);
}

const Patch = struct { mutation: Mutation, enabled: bool };

fn setEnabled(db: sqlite.Db, args: Patch) !View {
    const m = args.mutation;
    const account = try readAccount(db, m);
    if (eql(u8, account.state, "removed")) return error.AlreadyRemoved;
    if (eql(u8, account.state, "removing")) return error.Removing;
    if (args.enabled != eql(u8, account.state, "disabled")) return account;
    try codes.execute(db, "UPDATE agent_accounts SET state = ?, updated_at = ? WHERE id = ?", &.{
        .{ .text = if (args.enabled) "unknown" else "disabled" }, .{ .int = m.now }, .{ .text = m.id },
    });
    try audit(db, m, if (args.enabled) "account.enabled" else "account.disabled", account.label, "");
    return readAccount(db, m);
}

pub fn patch(call: *routes.Call) anyerror!void {
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    if (!try agents.freshStepUp(call)) return;
    const body = headers.parseBody(struct { enabled: bool }, call.req) catch
        return headers.sendError(call.res, 400, "invalid body");
    const spec = (try runtimeSpec(call, ctx)) orelse return headers.sendError(call.res, 404, "unknown agent");
    const id = try middleware.percentDecode(call.res.arena, call.req.param("acct") orelse "");
    const account = codes.runTx(call.services.app, Patch{
        .mutation = newMutation(call, ctx, spec.id, id),
        .enabled = body.enabled,
    }, setEnabled) catch |err| switch (err) {
        error.UnknownAccount => return headers.sendError(call.res, 404, "unknown account"),
        error.AlreadyRemoved => return headers.sendError(call.res, 409, "the account is removed"),
        error.Removing => return headers.sendError(call.res, 409, "the account is removing"),
        else => return err,
    };
    try headers.sendJson(call.res, account);
}

const OperationClaim = union(enum) { busy: AccountOperation.Kind, acquired: AccountOperation };

fn beginOperation(ctx: *Ctx, id: []const u8, kind: AccountOperation.Kind, background_probe: bool) !OperationClaim {
    ctx.mutex.lockUncancelable(ctx.io);
    defer ctx.mutex.unlock(ctx.io);
    if (ctx.drain_state != .open) return error.AgentAdmissionClosed;
    while (ctx.account_operations.getPtr(id)) |entry| {
        if (ctx.drain_state != .open) return error.AgentAdmissionClosed;
        if (entry.active) |active| {
            if (active == .login or (background_probe and active == .probe)) {
                try ctx.account_changed.wait(ctx.io, &ctx.mutex);
                continue;
            }
            return .{ .busy = active };
        }
        entry.active = kind;
        const acquired = entry.*;
        entry.cleanup = .{};
        return .{ .acquired = acquired };
    }
    if (ctx.drain_state != .open) return error.AgentAdmissionClosed;
    const owned = try ctx.gpa.dupe(u8, id);
    errdefer ctx.gpa.free(owned);
    const operation: AccountOperation = .{ .active = kind, .cleanup_kind = kind };
    try ctx.account_operations.put(ctx.gpa, owned, operation);
    return .{ .acquired = operation };
}

fn endOperation(ctx: *Ctx, id: []const u8, operation: AccountOperation) void {
    ctx.mutex.lockUncancelable(ctx.io);
    defer ctx.mutex.unlock(ctx.io);
    if (operation.cleanup.failure != null) {
        const entry = ctx.account_operations.getPtr(id).?;
        entry.* = operation;
        entry.active = null;
    } else if (ctx.account_operations.fetchRemove(id)) |entry| {
        ctx.gpa.free(entry.key);
    }
    ctx.account_changed.broadcast(ctx.io);
}

fn busyOperation(kind: AccountOperation.Kind) anyerror {
    return switch (kind) {
        .login => unreachable,
        .probe => error.ProbeInProgress,
        .removal => error.RemovalInProgress,
    };
}

const OwnedHome = struct {
    root: Dir,
    leaf: Dir,
    path: []const u8,

    fn close(self: OwnedHome, io: std.Io) void {
        self.leaf.close(io);
        self.root.close(io);
    }

    fn matches(before: OwnedHome, after: OwnedHome, io: std.Io) !bool {
        return (try before.root.stat(io)).inode == (try after.root.stat(io)).inode and
            (try before.leaf.stat(io)).inode == (try after.leaf.stat(io)).inode;
    }
};

fn ownedHome(ctx: *Ctx, arena: std.mem.Allocator, account: View) !?OwnedHome {
    const home = account.home orelse return error.DefaultAccount;
    if (home.len == 0 or account.id.len == 0 or eql(u8, account.id, ".") or
        eql(u8, account.id, "..") or std.mem.findAny(u8, account.id, "/\\\x00") != null or
        std.mem.findScalar(u8, home, 0) != null) return error.UnownedHome;

    const cwd = Dir.cwd();
    const canonical_home = try cwd.realPathFileAlloc(ctx.io, ctx.home, arena);
    const root_path = try std.fs.path.join(arena, &.{ canonical_home, "accounts" });
    const expected = try std.fs.path.join(arena, &.{ root_path, account.id });
    const path = cwd.realPathFileAlloc(ctx.io, home, arena) catch |err| {
        if (err != error.FileNotFound) return err;
        _ = cwd.statFile(ctx.io, expected, .{ .follow_symlinks = false }) catch |stat_err| switch (stat_err) {
            error.FileNotFound => return null,
            else => return stat_err,
        };
        return error.UnownedHome;
    };
    if (!eql(u8, path, expected)) {
        cwd.access(ctx.io, root_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.NoAccountsDirectory,
            else => return err,
        };
        return error.UnownedHome;
    }
    const root = Dir.openDirAbsolute(ctx.io, root_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.NoAccountsDirectory,
        error.NotDir, error.SymLinkLoop => return error.UnownedHome,
        else => return err,
    };
    const leaf = root.openDir(ctx.io, account.id, .{ .follow_symlinks = false }) catch |err| {
        root.close(ctx.io);
        return switch (err) {
            error.FileNotFound => null,
            error.NotDir, error.SymLinkLoop => error.UnownedHome,
            else => err,
        };
    };
    return .{ .root = root, .leaf = leaf, .path = path };
}

fn checkAccountState(account: View) !void {
    if (eql(u8, account.state, "disabled")) return error.Disabled;
    if (eql(u8, account.state, "removing")) return error.Removing;
    if (eql(u8, account.state, "removed")) return error.AlreadyRemoved;
}

fn accountError(call: *routes.Call, err: anyerror) !void {
    return switch (err) {
        error.UnknownAccount => headers.sendError(call.res, 404, "unknown account"),
        error.Disabled => headers.sendError(call.res, 409, "the account is disabled"),
        error.Removing => headers.sendError(call.res, 409, "the account is removing"),
        error.AlreadyRemoved => headers.sendError(call.res, 409, "the account is removed"),
        error.UnownedHome, error.NoAccountsDirectory => headers.sendError(call.res, 409, "the account home is not a dedicated accounts directory"),
        error.HomeReplaced => headers.sendError(call.res, 409, "the account home changed during the test"),
        error.AccountChanged => headers.sendError(call.res, 409, "the account changed during the test"),
        error.ProbeExitUnconfirmed => headers.sendError(call.res, 409, "account probe process exit could not be confirmed"),
        error.RemovalInProgress => headers.sendError(call.res, 409, "the account is already being removed"),
        error.ProbeInProgress => headers.sendError(call.res, 409, "the account is being tested"),
        error.AccountIsolationDisabled => headers.sendError(call.res, 409, "this runtime is not enabled for extra accounts yet"),
        else => err,
    };
}

const ProbeUpdate = struct {
    mutation: Mutation,
    ctx: *Ctx,
    before: View,
    owned: ?OwnedHome,
    result: account_probe.Result,
};

fn saveProbe(db: sqlite.Db, args: ProbeUpdate) !View {
    const m = args.mutation;
    const current = try readAccount(db, m);
    try checkAccountState(current);
    if (current.createdAt != args.before.createdAt or current.updatedAt != args.before.updatedAt or
        current.lastProbeAt != args.before.lastProbeAt or !eql(u8, current.state, args.before.state))
        return error.AccountChanged;
    if (args.owned) |before| {
        const after = (try ownedHome(args.ctx, m.arena, current)) orelse return error.HomeReplaced;
        defer after.close(m.io);
        if (!try before.matches(after, m.io)) return error.HomeReplaced;
    } else if (current.home != null) return error.AccountChanged;
    const state = @tagName(args.result.state);
    const now = ids.nowMs(m.io);
    try codes.execute(db,
        \\UPDATE agent_accounts SET state = ?, identity_hint = ?, last_probe_at = ?, updated_at = ?
        \\WHERE runtime = ? AND id = ?
    , &.{ .{ .text = state }, .opt(args.result.hint), .{ .int = now }, .{ .int = now }, .{ .text = m.runtime }, .{ .text = m.id } });
    try audit(db, m, "account.tested", current.label, state);
    return readAccount(db, m);
}

fn usableHome(ctx: *Ctx, arena: std.mem.Allocator, spec: *const specs.Spec, account: View) !?OwnedHome {
    const default_id = try std.fmt.allocPrint(arena, "default:{s}", .{spec.id});
    const is_default = eql(u8, account.id, default_id);
    if (!is_default and (!spec.account_isolation or account_probe.homeKey(spec.id) == null))
        return error.AccountIsolationDisabled;
    if (is_default != (account.home == null)) return error.UnownedHome;
    if (is_default) return null;
    return (try ownedHome(ctx, arena, account)) orelse error.UnownedHome;
}

fn accountEnv(spec: *const specs.Spec, owned: ?OwnedHome) ?specs.EnvPair {
    const home = owned orelse return null;
    return .{ .name = account_probe.homeKey(spec.id).?, .value = home.path };
}

const App = @import("../app.zig").App;

fn probeAccount(app: *App, ctx: *Ctx, spec: *const specs.Spec, m: Mutation, background: bool) !View {
    const initial = try codes.run(app, m, readAccount);
    try checkAccountState(initial);
    var operation = switch (try beginOperation(ctx, m.id, .probe, background)) {
        .busy => |kind| return busyOperation(kind),
        .acquired => |entry| entry,
    };
    defer endOperation(ctx, m.id, operation);

    const account = try codes.run(app, m, readAccount);
    try checkAccountState(account);
    _ = operation.cleanup.retry() catch return error.ProbeExitUnconfirmed;
    operation.cleanup_kind = .probe;

    const owned = try usableHome(ctx, m.arena, spec, account);
    defer if (owned) |home| home.close(ctx.io);
    const result = try account_probe.run(ctx.gpa, m.arena, ctx.io, ctx.env, spec, accountEnv(spec, owned), &operation.cleanup);
    return codes.runTx(app, ProbeUpdate{
        .mutation = m,
        .ctx = ctx,
        .before = account,
        .owned = owned,
        .result = result,
    }, saveProbe);
}

pub fn probeAfterLogin(app: *App, ctx: *Ctx, spec: *const specs.Spec, id: []const u8) void {
    ctx.beginWork() catch return;
    defer ctx.endWork();
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    _ = probeAccount(app, ctx, spec, .{
        .arena = arena.allocator(),
        .io = ctx.io,
        .runtime = spec.id,
        .id = id,
        .now = ids.nowMs(ctx.io),
    }, true) catch |err| switch (err) {
        error.Canceled,
        error.Disabled,
        error.Removing,
        error.AlreadyRemoved,
        error.UnknownAccount,
        error.RemovalInProgress,
        error.UnownedHome,
        error.NoAccountsDirectory,
        error.HomeReplaced,
        error.AccountChanged,
        error.AccountIsolationDisabled,
        => return,
        else => std.log.warn("account probe after login failed for {s}: {t}", .{ id, err }),
    };
}

pub fn probe(call: *routes.Call) anyerror!void {
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    if (!try agents.freshStepUp(call)) return;
    const spec = (try runtimeSpec(call, ctx)) orelse return headers.sendError(call.res, 404, "unknown agent");
    const id = try middleware.percentDecode(call.res.arena, call.req.param("acct") orelse "");
    const updated = probeAccount(call.services.app, ctx, spec, newMutation(call, ctx, spec.id, id), false) catch |err|
        return accountError(call, err);
    try headers.sendJson(call.res, updated);
}

pub fn login(call: *routes.Call) anyerror!void {
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    if (!try agents.freshStepUp(call)) return;
    const spec = (try runtimeSpec(call, ctx)) orelse return headers.sendError(call.res, 404, "unknown agent");
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("acct") orelse "");
    const m = newMutation(call, ctx, spec.id, id);
    var operation = switch (try beginOperation(ctx, id, .login, false)) {
        .busy => |kind| return accountError(call, busyOperation(kind)),
        .acquired => |entry| entry,
    };
    defer endOperation(ctx, id, operation);
    const account = codes.run(call.services.app, m, readAccount) catch |err| return accountError(call, err);
    checkAccountState(account) catch |err| return accountError(call, err);
    const owned = usableHome(ctx, arena, spec, account) catch |err| return accountError(call, err);
    defer if (owned) |home| home.close(ctx.io);

    if (spec.login_args == null or spec.login_args.?.len == 0) {
        const message = try std.fmt.allocPrint(arena, "no login command for {s}", .{spec.id});
        return headers.sendError(call.res, 409, message);
    }
    _ = operation.cleanup.retry() catch |err| return accountError(call, if (operation.cleanup_kind == .probe)
        error.ProbeExitUnconfirmed
    else
        err);
    switch (try agents.startLogin(ctx, arena, spec, .{
        .id = id,
        .app = call.services.app,
        .home = accountEnv(spec, owned),
    })) {
        .started => |command| try headers.sendJson(call.res, .{ .command = command }),
        .failed => |message| try headers.sendError(call.res, 409, message),
    }
}

const Remove = struct {
    mutation: Mutation,
    ctx: *Ctx,
    drain: bool,
};

const Claim = struct { account: View, finalize: bool };

fn claimRemoval(db: sqlite.Db, args: Remove) !Claim {
    const m = args.mutation;
    const account = try readAccount(db, m);
    const default_id = try std.fmt.allocPrint(m.arena, "default:{s}", .{m.runtime});
    if (eql(u8, account.id, default_id) or account.home == null) return error.DefaultAccount;
    if (eql(u8, account.state, "removed")) return error.AlreadyRemoved;
    const removing = eql(u8, account.state, "removing");
    if (removing and args.drain) return .{ .account = account, .finalize = false };

    const live = try codes.exists(db, "SELECT 1 FROM runs WHERE account_id = ? AND state IN ('running', 'starting', 'queued')", &.{.{ .text = m.id }});
    if (live and !args.drain) return error.LiveRuns;
    if (try ownedHome(args.ctx, m.arena, account)) |owned| owned.close(m.io);
    if (!removing) try codes.execute(db, "UPDATE agent_accounts SET state = 'removing', updated_at = ? WHERE id = ?", &.{
        .{ .int = m.now }, .{ .text = m.id },
    });
    if (live) try audit(db, m, "account.removed", account.label, "draining");
    return .{ .account = try readAccount(db, m), .finalize = !live };
}

fn logout(ctx: *Ctx, arena: std.mem.Allocator, spec: *const specs.Spec, path: []const u8, cleanup: *LogoutCleanup) ![]const u8 {
    const argv = spec.logout_args orelse return "no logout command";
    if (argv.len == 0) return "logout failed";
    const env_key = if (eql(u8, spec.id, "codex")) "CODEX_HOME" else if (eql(u8, spec.id, "claude")) "CLAUDE_CONFIG_DIR" else return "no logout command";
    const logged_out = try ctx.process_runner.runLogout(arena, argv, discover.probe_timeout_ms, &.{
        .{ .name = env_key, .value = path },
    }, cleanup);
    return if (logged_out) "logged out" else "logout failed";
}

const Finish = struct {
    mutation: Mutation,
    label: []const u8,
    detail: []const u8,
};

fn finishRemoval(db: sqlite.Db, args: Finish) !View {
    const m = args.mutation;
    const tombstone = try std.fmt.allocPrint(m.arena, "{s}~removed~{s}", .{ args.label, m.id });
    try codes.execute(db, "UPDATE agent_accounts SET state = 'removed', label = ?, updated_at = ? WHERE id = ?", &.{
        .{ .text = tombstone }, .{ .int = ids.nowMs(m.io) }, .{ .text = m.id },
    });
    try audit(db, m, "account.removed", args.label, args.detail);
    return readAccount(db, m);
}

fn removalFailed(db: sqlite.Db, args: Finish) !void {
    try audit(db, args.mutation, "account.remove_failed", args.label, args.detail);
}

fn removeHome(ctx: *Ctx, arena: std.mem.Allocator, spec: *const specs.Spec, account: View, operation: *AccountOperation) ![]const u8 {
    const retried = operation.cleanup.retry() catch |err| {
        return if (operation.cleanup_kind == .probe) error.ProbeExitUnconfirmed else err;
    };
    const retried_logout = retried and operation.cleanup_kind == .removal;
    operation.cleanup_kind = .removal;
    const before = try ownedHome(ctx, arena, account) orelse return "no logout command";
    defer before.close(ctx.io);
    const detail = if (retried_logout) "logout failed" else try logout(ctx, arena, spec, before.path, &operation.cleanup);
    if (try ownedHome(ctx, arena, account)) |owned| {
        defer owned.close(ctx.io);
        if (!try before.matches(owned, ctx.io)) return error.HomeReplaced;
        try owned.root.deleteTree(ctx.io, account.id);
    }
    return detail;
}

fn homeError(err: anyerror) []const u8 {
    return switch (err) {
        error.UnownedHome => "the account home is outside the accounts directory, not deleting",
        error.LogoutExitUnconfirmed => "logout process exit could not be confirmed",
        error.LoginExitUnconfirmed => "login process group exit could not be confirmed",
        error.ProbeExitUnconfirmed => "account probe process exit could not be confirmed",
        error.HomeReplaced => "the account home changed during logout, not deleting",
        error.NoAccountsDirectory => "the accounts directory is missing, not deleting the home",
        error.AccessDenied, error.PermissionDenied => "EACCES",
        else => "error",
    };
}

fn completeRemoval(call: *routes.Call, ctx: *Ctx, spec: *const specs.Spec, mutation: Mutation, account: View, operation: *AccountOperation) !View {
    try agents.stopAccountLogin(ctx, account.id);
    const detail = try removeHome(ctx, mutation.arena, spec, account, operation);
    return codes.runTx(call.services.app, Finish{ .mutation = mutation, .label = account.label, .detail = detail }, finishRemoval);
}

pub fn remove(call: *routes.Call) anyerror!void {
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    try ctx.beginWork();
    defer ctx.endWork();
    if (!try agents.freshStepUp(call)) return;
    const spec = (try runtimeSpec(call, ctx)) orelse return headers.sendError(call.res, 404, "unknown agent");
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("acct") orelse "");
    const drain = if (try query.first(arena, call.req.url.query, "drain")) |value| eql(u8, value, "1") else false;
    var operation = switch (try beginOperation(ctx, id, .removal, false)) {
        .busy => |kind| return accountError(call, busyOperation(kind)),
        .acquired => |entry| entry,
    };
    defer endOperation(ctx, id, operation);

    const m = newMutation(call, ctx, spec.id, id);
    const app = call.services.app;
    const claim = codes.runTx(app, Remove{ .mutation = m, .ctx = ctx, .drain = drain }, claimRemoval) catch |err| switch (err) {
        error.UnknownAccount => return headers.sendError(call.res, 404, "unknown account"),
        error.DefaultAccount => return headers.sendError(call.res, 409, "the default account cannot be removed, unlink the runtime instead"),
        error.AlreadyRemoved => return headers.sendError(call.res, 409, "the account is already removed"),
        error.LiveRuns => return headers.sendError(call.res, 409, "the account has live runs, retry with ?drain=1"),
        error.UnownedHome, error.NoAccountsDirectory => return headers.sendError(call.res, 409, homeError(err)),
        else => return err,
    };
    if (!claim.finalize) return headers.sendJson(call.res, claim.account);

    const removed = completeRemoval(call, ctx, spec, m, claim.account, &operation) catch |err| {
        const reason = homeError(err);
        try codes.runTx(app, Finish{ .mutation = m, .label = claim.account.label, .detail = reason }, removalFailed);
        const message = try std.fmt.allocPrint(arena, "removal failed ({s}), the account stays in removing", .{reason});
        return headers.sendError(call.res, 409, message);
    };
    try headers.sendJson(call.res, removed);
}

test "agents: unconfirmed logout keeps the account home on subsequent removals" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const ctx = try Ctx.create(testing.allocator, io, home, &env);
    defer ctx.destroy();
    var spec = specs.find(ctx.specs, "codex").?.*;
    spec.logout_args = null;
    try tmp.dir.createDirPath(io, "accounts/fixture");
    try tmp.dir.writeFile(io, .{ .sub_path = "accounts/fixture/marker", .data = "fake" });
    const account: View = .{
        .id = "fixture",
        .runtime = spec.id,
        .kind = "login",
        .label = "fixture",
        .home = "accounts/fixture",
        .state = "removing",
        .identityHint = null,
        .maxConcurrent = 1,
        .priority = 0,
        .exhaustedUntil = null,
        .lastProbeAt = null,
        .createdAt = 1,
        .updatedAt = 2,
    };
    for ([_]AccountOperation.Kind{ .removal, .probe }) |origin| {
        const key = @tagName(origin);
        const claimed = try beginOperation(ctx, key, origin, false);
        try testing.expect(claimed == .acquired);
        var operation = claimed.acquired;
        operation.cleanup.failure = .{
            .cause = error.CleanupFailed,
            .cleanup_error = error.GroupSurvivedKill,
        };
        endOperation(ctx, key, operation);
        for (0..2) |_| {
            const retry = try beginOperation(ctx, key, .removal, false);
            try testing.expect(retry == .acquired);
            operation = retry.acquired;
            defer endOperation(ctx, key, operation);
            const err = if (origin == .probe) error.ProbeExitUnconfirmed else error.LogoutExitUnconfirmed;
            try testing.expectError(err, removeHome(ctx, alloc, &spec, account, &operation));
            try tmp.dir.access(io, "accounts/fixture/marker", .{});
        }
    }
}
