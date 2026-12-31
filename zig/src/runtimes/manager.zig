//! Run rows, the run state machine and the live-run table. Port of runs-repo.ts, manager.ts,
//! outcome.ts and shutdown.ts in code/src/server/features/runtimes.
//!
//! Locking: every database call happens inside `App.withLock`. The live table has its own mutex,
//! never held across the database lock, a spawn or a wait. The other slices the TS manager calls
//! directly (events with redaction, usage, guard, realtime) are reached through `Links`,
//! so this file depends on none of them.
const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("../app.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const mcp_tokens = @import("../mcp/tokens.zig");
const types = @import("types.zig");
const acp = @import("acp.zig");
const launch_mod = @import("launch.zig");
const worktree_mod = @import("worktree.zig");
const Listener = @import("../http/run_listener.zig").Listener;
const sandbox = @import("../guard/sandbox.zig");
const guard_check = @import("../guard/check.zig");
const codes = @import("../auth/codes.zig");
const launch_artifacts = @import("launch_artifacts.zig");
const reviewers = @import("reviewer_admission.zig");
const policy_wakes = @import("policy_wake_admission.zig");
const Hub = @import("../realtime/hub.zig").Hub;
const checkout_owners = @import("checkout_owners.zig");
const private_checkout = @import("private_checkout.zig");
const raw_process = @import("raw_process.zig");
const process_mod = @import("process.zig");
const process_identity = @import("process_identity.zig");
const admission = @import("../heartbeat/admission.zig");
const interviews = @import("interview_admission.zig");
const interview_rounds = @import("../hiring/rounds.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const default_idle_timeout_ms = 300_000;
const finalize_attempts = 4;
/// Added to the approval timeout, which the guard enforces itself, so the lane's own cut-off
/// only fires when the guard hangs (APPROVAL_SLACK_MS in manager.ts).
pub const approval_slack_ms = 30_000;

pub const RunState = enum {
    queued,
    starting,
    running,
    completed,
    failed,
    blocked,
    cancelled,
    killed,

    pub fn isLive(state: RunState) bool {
        return state == .queued or state == .starting or state == .running;
    }
};

pub const RunRow = struct {
    id: []const u8,
    task_id: ?[]const u8,
    member_id: ?[]const u8,
    agent_id: []const u8,
    model: ?[]const u8,
    repo: []const u8,
    worktree: ?[]const u8,
    branch: ?[]const u8,
    prompt: []const u8,
    state: RunState,
    reason: ?[]const u8,
    created_at: i64,
    started_at: ?i64,
    ended_at: ?i64,
    attempt: i64,
    batch_id: ?[]const u8,
};

pub const NewRun = struct {
    id: []const u8,
    task_id: ?[]const u8 = null,
    member_id: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
    org_id: ?[]const u8 = null,
    charged_to: ?[]const u8 = null,
    agent_id: []const u8,
    account_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    repo: []const u8,
    prompt: []const u8,
    attempt: i64 = 1,
    batch_id: ?[]const u8 = null,
};

fn bindOpt(stmt: sqlite.Stmt, index: c_int, value: ?[]const u8) sqlite.Error!void {
    if (value) |text| try stmt.bindText(index, text) else try stmt.bindNull(index);
}

fn optText(stmt: sqlite.Stmt, a: Allocator, column: c_int) (sqlite.Error || Allocator.Error)!?[]const u8 {
    return try stmt.textAlloc(a, column);
}

fn optInt(stmt: sqlite.Stmt, column: c_int) ?i64 {
    return if (stmt.isNull(column)) null else stmt.int(column);
}

const select_run = "SELECT id, task_id, member_id, agent_id, model, repo, worktree, branch, prompt, state, reason, " ++
    "created_at, started_at, ended_at, attempt, batch_id FROM runs";

fn readRow(stmt: sqlite.Stmt, a: Allocator) !RunRow {
    const state_text = (try stmt.text(9)) orelse return error.CorruptRun;
    return .{
        .id = (try optText(stmt, a, 0)).?,
        .task_id = try optText(stmt, a, 1),
        .member_id = try optText(stmt, a, 2),
        .agent_id = (try optText(stmt, a, 3)).?,
        .model = try optText(stmt, a, 4),
        .repo = (try optText(stmt, a, 5)).?,
        .worktree = try optText(stmt, a, 6),
        .branch = try optText(stmt, a, 7),
        .prompt = (try optText(stmt, a, 8)).?,
        .state = std.meta.stringToEnum(RunState, state_text) orelse return error.CorruptRun,
        .reason = try optText(stmt, a, 10),
        .created_at = stmt.int(11),
        .started_at = optInt(stmt, 12),
        .ended_at = optInt(stmt, 13),
        .attempt = stmt.int(14),
        .batch_id = try optText(stmt, a, 15),
    };
}

pub fn insertRun(db: sqlite.Db, run: NewRun, now_ms: i64) !void {
    const stmt = try db.prepare("INSERT INTO runs (id, task_id, member_id, project_id, agent_id, model, repo, prompt, state, " ++
        "created_at, attempt, batch_id, charged_to, org_id, account_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?, ?, ?, " ++
        "COALESCE(?, (SELECT org_id FROM members WHERE id = ?3)), ?)");
    defer stmt.finalize();
    try stmt.bindText(1, run.id);
    try bindOpt(stmt, 2, run.task_id);
    try bindOpt(stmt, 3, run.member_id);
    try bindOpt(stmt, 4, run.project_id);
    try stmt.bindText(5, run.agent_id);
    try bindOpt(stmt, 6, run.model);
    try stmt.bindText(7, run.repo);
    try stmt.bindText(8, run.prompt);
    try stmt.bindInt(9, now_ms);
    try stmt.bindInt(10, run.attempt);
    try bindOpt(stmt, 11, run.batch_id);
    try bindOpt(stmt, 12, run.charged_to);
    try bindOpt(stmt, 13, run.org_id);
    try bindOpt(stmt, 14, run.account_id);
    _ = try stmt.step();
}

fn rowsChanged(db: sqlite.Db) !i64 {
    const stmt = try db.prepare("SELECT changes()");
    defer stmt.finalize();
    _ = try stmt.step();
    return stmt.int(0);
}

/// False when the run has already ended (shutdown got there first): its row is left alone.
pub fn setStarting(db: sqlite.Db, id: []const u8, worktree: ?[]const u8, branch: ?[]const u8) !bool {
    return setStartingMarker(db, id, worktree, branch, null);
}

fn setStartingMarker(db: sqlite.Db, id: []const u8, worktree: ?[]const u8, branch: ?[]const u8, marker: ?[]const u8) !bool {
    const stmt = try db.prepare("UPDATE runs SET worktree = ?, branch = ?, pid_identity = COALESCE(?, pid_identity), state = 'starting' WHERE id = ? AND ended_at IS NULL");
    defer stmt.finalize();
    try bindOpt(stmt, 1, worktree);
    try bindOpt(stmt, 2, branch);
    try bindOpt(stmt, 3, marker);
    try stmt.bindText(4, id);
    _ = try stmt.step();
    return try rowsChanged(db) > 0;
}

/// False when the run has already ended.
pub fn markRunning(db: sqlite.Db, id: []const u8, now_ms: i64) !bool {
    const stmt = try db.prepare("UPDATE runs SET state = 'running', started_at = ? WHERE id = ? AND ended_at IS NULL");
    defer stmt.finalize();
    try stmt.bindInt(1, now_ms);
    try stmt.bindText(2, id);
    _ = try stmt.step();
    return try rowsChanged(db) > 0;
}

pub fn markEnded(db: sqlite.Db, id: []const u8, state: RunState, reason: ?[]const u8, now_ms: i64) !void {
    const stmt = try db.prepare("UPDATE runs SET state = ?, reason = ?, ended_at = ? WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, @tagName(state));
    try bindOpt(stmt, 2, reason);
    try stmt.bindInt(3, now_ms);
    try stmt.bindText(4, id);
    _ = try stmt.step();
}

pub fn setPid(db: sqlite.Db, id: []const u8, pid: i64, identity: ?[]const u8) !void {
    const stmt = try db.prepare("UPDATE runs SET pid = ?, pid_identity = ? WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindInt(1, pid);
    try bindOpt(stmt, 2, identity);
    try stmt.bindText(3, id);
    _ = try stmt.step();
}

/// Strings are allocated from `a`.
pub fn getRun(db: sqlite.Db, a: Allocator, id: []const u8) !?RunRow {
    const stmt = try db.prepare(select_run ++ " WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, id);
    if (!try stmt.step()) return null;
    return try readRow(stmt, a);
}

pub fn listRuns(db: sqlite.Db, a: Allocator, limit: i64) ![]RunRow {
    const stmt = try db.prepare(select_run ++ " ORDER BY created_at DESC, id DESC LIMIT ?");
    defer stmt.finalize();
    try stmt.bindInt(1, limit);
    var rows: std.ArrayList(RunRow) = .empty;
    while (try stmt.step()) try rows.append(a, try readRow(stmt, a));
    return rows.toOwnedSlice(a);
}

pub fn listLiveRuns(db: sqlite.Db, a: Allocator) ![]RunRow {
    const stmt = try db.prepare(select_run ++ " WHERE state IN ('queued', 'starting', 'running')");
    defer stmt.finalize();
    var rows: std.ArrayList(RunRow) = .empty;
    while (try stmt.step()) try rows.append(a, try readRow(stmt, a));
    return rows.toOwnedSlice(a);
}

/// Returns how many rows changed.
pub fn failLiveRuns(db: sqlite.Db, reason: []const u8, now_ms: i64) !i64 {
    const stmt = try db.prepare("UPDATE runs SET state = 'failed', reason = ?, ended_at = ? " ++
        "WHERE state IN ('queued', 'starting', 'running')");
    defer stmt.finalize();
    try stmt.bindText(1, reason);
    try stmt.bindInt(2, now_ms);
    _ = try stmt.step();
    const changes = try db.prepare("SELECT changes()");
    defer changes.finalize();
    _ = try changes.step();
    return changes.int(0);
}

pub fn getFlag(db: sqlite.Db, a: Allocator, key: []const u8) !?[]const u8 {
    const stmt = try db.prepare("SELECT value FROM instance_flags WHERE key = ?");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    if (!try stmt.step()) return null;
    return try optText(stmt, a, 0);
}

pub fn setFlag(db: sqlite.Db, key: []const u8, value: []const u8) !void {
    const stmt = try db.prepare("INSERT INTO instance_flags (key, value) VALUES (?, ?) " ++
        "ON CONFLICT(key) DO UPDATE SET value = excluded.value");
    defer stmt.finalize();
    try stmt.bindText(1, key);
    try stmt.bindText(2, value);
    _ = try stmt.step();
}

pub fn hasExpiredApproval(db: sqlite.Db, run_id: []const u8) !bool {
    const stmt = try db.prepare("SELECT count(*) FROM approvals WHERE run_id = ? AND status = 'expired'");
    defer stmt.finalize();
    try stmt.bindText(1, run_id);
    _ = try stmt.step();
    return stmt.int(0) > 0;
}

/// A plain INSERT into events for tests only (`appendIn` refuses to use it in a real build).
/// Production sets `Links.append_event` to `logs/api.zig`'s `appendLinked`, which redacts secrets
/// and writes the base row, the pending body and both text indexes in one transaction: this one
/// does not redact and a failure between its statements leaves a half-stored event.
pub fn insertEventPlain(db: sqlite.Db, event: types.NewEvent, id: []const u8, now_ms: i64) !void {
    const stmt = try db.prepare("INSERT INTO events (id, ts, run_id, task_id, agent, kind, gen_ai_operation_name, " ++
        "gen_ai_tool_name, gen_ai_conversation_id, gen_ai_request_model, gen_ai_usage_input_tokens, " ++
        "gen_ai_usage_output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, reported_cost_usd, " ++
        "command, exit_code, duration_ms, guard_layer, guard_verdict, guard_rule, source, dedupe_key) " ++
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)");
    defer stmt.finalize();
    try stmt.bindText(1, id);
    try stmt.bindInt(2, event.ts orelse now_ms);
    try bindOpt(stmt, 3, event.run_id);
    try bindOpt(stmt, 4, event.task_id);
    try bindOpt(stmt, 5, event.agent);
    try stmt.bindText(6, @tagName(event.kind));
    try bindOpt(stmt, 7, event.operation);
    try bindOpt(stmt, 8, event.tool_name);
    try bindOpt(stmt, 9, event.conversation_id);
    try bindOpt(stmt, 10, event.model);
    inline for (.{ event.input_tokens, event.output_tokens, event.cache_read_tokens, event.cache_write_tokens, event.reasoning_tokens }, 11..) |value, index| {
        if (value) |n| try stmt.bindInt(index, n) else try stmt.bindNull(index);
    }
    if (event.reported_cost_usd) |cost| try stmt.bindReal(16, cost) else try stmt.bindNull(16);
    try bindOpt(stmt, 17, event.command);
    if (event.exit_code) |n| try stmt.bindInt(18, n) else try stmt.bindNull(18);
    if (event.duration_ms) |n| try stmt.bindInt(19, n) else try stmt.bindNull(19);
    try bindOpt(stmt, 20, if (event.guard_layer) |layer| @tagName(layer) else null);
    try bindOpt(stmt, 21, if (event.guard_verdict) |verdict| @tagName(verdict) else null);
    try bindOpt(stmt, 22, event.guard_rule);
    try bindOpt(stmt, 23, event.source);
    try bindOpt(stmt, 24, event.dedupe_key);
    _ = try stmt.step();
    // As indexEvent in logs/repo.ts: the raw body waits in pending_payloads for the logs slice to
    // seal it, and both text indexes are fed.
    const rowid_stmt = try db.prepare("SELECT last_insert_rowid()");
    defer rowid_stmt.finalize();
    _ = try rowid_stmt.step();
    const rowid = rowid_stmt.int(0);
    if (event.body) |body| {
        const payload = try db.prepare("INSERT INTO pending_payloads (event_rowid, run_id, body) VALUES (?, ?, ?)");
        defer payload.finalize();
        try payload.bindInt(1, rowid);
        try bindOpt(payload, 2, event.run_id);
        try payload.bindText(3, body);
        _ = try payload.step();
        const fts = try db.prepare("INSERT INTO events_fts (rowid, body) VALUES (?, ?)");
        defer fts.finalize();
        try fts.bindInt(1, rowid);
        try fts.bindText(2, body);
        _ = try fts.step();
    }
    if (event.command) |command| {
        const fts = try db.prepare("INSERT INTO commands_fts (rowid, text) VALUES (?, ?)");
        defer fts.finalize();
        try fts.bindInt(1, rowid);
        try fts.bindText(2, command);
        _ = try fts.step();
    }
}

const rate_limit_words = [_][]const u8{ "ratelimit", "quota", "usage limit", "overloaded" };

/// /rate.?limit|\b429\b|quota|usage limit|overloaded/i from outcome.ts.
pub fn looksRateLimited(text: []const u8) bool {
    for (rate_limit_words) |word| {
        if (std.ascii.findIgnoreCase(text, word) != null) return true;
    }
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, "rate")) |at| : (from = at + 1) {
        const rest = text[at + 4 ..];
        if (rest.len >= 6 and std.ascii.startsWithIgnoreCase(rest[1..], "limit")) return true;
    }
    from = 0;
    while (std.mem.findPos(u8, text, from, "429")) |at| : (from = at + 1) {
        const before_ok = at == 0 or !isWordChar(text[at - 1]);
        const after_ok = at + 3 >= text.len or !isWordChar(text[at + 3]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub const End = struct { state: RunState, reason: ?[]const u8 };

/// How a run ended, from what the lane reported (endState in outcome.ts).
pub fn endState(
    kill_reason: ?[]const u8,
    expired_approval: bool,
    denied: bool,
    quota_full: bool,
    outcome: *const types.Outcome,
) End {
    if (kill_reason) |reason| return .{ .state = .killed, .reason = reason };
    if (expired_approval) return .{ .state = .blocked, .reason = "approval_timeout" };
    return switch (outcome.stop_reason) {
        .end_turn => .{ .state = .completed, .reason = null },
        .cancelled => if (denied) .{ .state = .blocked, .reason = "guard_denied" } else .{ .state = .cancelled, .reason = null },
        .refusal => .{ .state = .failed, .reason = "refusal" },
        .max_tokens => .{ .state = .failed, .reason = "max_tokens" },
        .@"error", .timeout => blk: {
            if (quota_full or looksRateLimited(outcome.error_text orelse "")) break :blk .{ .state = .failed, .reason = "rate_limited" };
            break :blk .{ .state = .failed, .reason = outcome.error_text orelse @tagName(outcome.stop_reason) };
        },
    };
}

/// What other slices plug in. All optional: without `decide` every permission request is denied,
/// the fail-closed default.
pub const Links = struct {
    ctx: ?*anyopaque = null,
    /// Appends an event under the App lock, `id` being its fresh UUIDv7. Required outside tests,
    /// where it defaults to `insertEventPlain`; production sets `logs.appendLinked`. The end event
    /// of a run is appended inside a transaction the manager has opened, so an implementation
    /// must not BEGIN its own (use a savepoint).
    append_event: ?*const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, db: sqlite.Db, event: types.NewEvent, id: []const u8, now_ms: i64) anyerror!void = null,
    /// Realtime and anything else that listens to run events. Runs outside the lock; the event is
    /// borrowed for the call.
    on_event: ?*const fn (ctx: ?*anyopaque, event: types.NewEvent) void = null,
    /// The guard. May block for an approval; it must wait through cancelable Io calls.
    decide: ?*const fn (ctx: ?*anyopaque, decision: Decision, ask: types.Ask) anyerror!types.Verdict = null,
    record_usage: ?*const fn (ctx: ?*anyopaque, db: sqlite.Db, run_id: []const u8, agent: []const u8, conversation_id: ?[]const u8, usage: []const types.UsageRecord) anyerror!void = null,
    record_quota: ?*const fn (ctx: ?*anyopaque, db: sqlite.Db, agent: []const u8, quota: types.Quota) anyerror!void = null,
    /// Expires the run's pending approvals; runs under the lock.
    expire_approvals: ?*const fn (ctx: ?*anyopaque, db: sqlite.Db, run_id: []const u8) void = null,
    /// Seals the run's log segments; runs under the lock after the run ends.
    release_run: ?*const fn (ctx: ?*anyopaque, db: sqlite.Db, run_id: []const u8) void = null,
    /// Where error-level failures go instead of the log, for alerting.
    report_error: ?*const fn (ctx: ?*anyopaque, message: []const u8) void = null,
    /// Context fill reported by the agent; the circuit breaker listens.
    on_progress: ?*const fn (ctx: ?*anyopaque, run_id: []const u8, context_tokens: i64) void = null,
};

pub const Decision = struct {
    run: ?guard_check.Run,
    options: guard_check.Options,
};

pub const WakeAssignment = admission.Scope;
pub const InterviewScope = interviews.Scope;

pub const FreshLinux = struct {
    home: []const u8,
    source: []const u8,
    user_home: []const u8,
    agent_id: []const u8,
    agent_executable: []const u8,
    srt: []const u8,
    git: private_checkout.TrustedGit,
    mcp_stdio: []const u8,
    assignment: ?WakeAssignment = null,
    interview: ?InterviewScope = null,
    policy: ?policy_wakes.Scope = null,
};

const FreshRun = struct {
    context: private_checkout.FilesystemContextInput,
    default_branch: ?[]const u8 = null,
    source_guard: ?Io.File = null,
    owner_guard: ?Io.File = null,
    owner: ?checkout_owners.Owner = null,
    git_failure: ?raw_process.Failure = null,
    deferred_stage: ?private_checkout.DeferredStageCleanup = null,
    run_parent: ?Io.Dir = null,
    scratch_parent: ?Io.Dir = null,
    run_identity: ?launch_artifacts.Witness = null,
    scratch_identity: ?launch_artifacts.Witness = null,
};

pub const StartInput = struct {
    fresh_linux: bool = false,
    fixture_home: ?[]const u8 = null,
    wake_id: ?[]const u8 = null,
    interview: ?interviews.Round = null,
    hiring_wake_id: ?[]const u8 = null,
    policy_wake_id: ?[]const u8 = null,
    spec: types.Spec,
    repo: []const u8,
    prompt: []const u8,
    model: ?[]const u8 = null,
    account_id: ?[]const u8 = null,
    task_id: ?[]const u8 = null,
    member_id: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
    org_id: ?[]const u8 = null,
    charged_to: ?[]const u8 = null,
    attempt: i64 = 1,
    batch_id: ?[]const u8 = null,
    inject_terminate_failures: u32 = 0,
    /// Test hook: the scrubbed run env carries nothing a fake agent needs, so its script arrives here.
    extra_env: []const launch_mod.Extra = &.{},

    fn guarded(input: StartInput) bool {
        return input.wake_id != null or input.isolated();
    }

    fn hiring(input: StartInput) bool {
        return input.interview != null or input.hiring_wake_id != null;
    }

    fn isolated(input: StartInput) bool {
        return input.hiring() or input.policy_wake_id != null;
    }
};

const Live = struct {
    arena: std.heap.ArenaAllocator,
    manager: *Manager,
    id: []const u8,
    agent: []const u8,
    input: StartInput,
    hiring_phase: ?reviewers.Phase = null,
    policy_kind: ?policy_wakes.Kind = null,
    fresh: ?FreshRun = null,
    fixture_worktree: ?[]const u8 = null,
    abort: Io.Event = .unset,
    permission_mutex: Io.Mutex = .init,
    guard_run: ?guard_check.Run = null,
    /// Set once under `Manager.mutex`, never changed or freed before the Live is.
    kill_reason: ?[]const u8 = null,
    denied: std.atomic.Value(bool) = .init(false),
    quota_full: std.atomic.Value(bool) = .init(false),
    pid: std.atomic.Value(std.posix.pid_t) = .init(0),
    /// Both under `Manager.mutex`. An orphaned record is freed by whichever of the owner task and
    /// shutdown comes second, so it is never freed under a task that has not returned.
    owner_done: bool = false,
    /// The agent process of a run whose group could not be ended, kept (under `Manager.mutex`)
    /// with its pgid published so shutdown retries the kill. The record stays registered.
    survivor: ?*process_mod.Process = null,
    survivor_callback: ?*Listener = null,
    shutdown_took: bool = false,
    /// Set under `Manager.mutex` when the run's own task could not write its end state. The record
    /// then stays registered, so shutdown retries the finalize with the intended outcome and
    /// frees it.
    orphaned: bool = false,
    pending_state: RunState = .failed,
    pending_reason: ?[]const u8 = null,
};

pub const Manager = struct {
    app: *app_mod.App,
    gpa: Allocator,
    io: Io,
    links: Links,
    /// The server's environment, scrubbed per run.
    parent_env: *const std.process.Environ.Map,
    fresh_linux: ?FreshLinux = null,
    callback_hub: ?*Hub = null,
    unresolved_preflight: ?*Live = null,
    idle_timeout_ms: i64 = default_idle_timeout_ms,
    approval_timeout_ms: ?i64 = null,
    mutex: Io.Mutex = .init,
    live: std.StringHashMapUnmanaged(*Live) = .empty,
    tasks: Io.Group = .init,
    shutting_down: std.atomic.Value(bool) = .init(false),
    /// `startRun` calls between their initial admission check and completion, under `mutex`.
    /// Shutdown waits for them, or its caller could tear the manager down under them.
    starters: u32 = 0,
    /// How many agent groups the last `shutdown` could not end; those runs stay registered.
    survivors_after_shutdown: usize = 0,
    /// Test hook: that many end-state writes fail with Busy, like a locked database.
    inject_end_failures: std.atomic.Value(u32) = .init(0),
    /// Test hooks: that many event appends, or approval-expiry reads, fail with Busy.
    inject_append_failures: std.atomic.Value(u32) = .init(0),
    inject_expired_failures: std.atomic.Value(u32) = .init(0),
    /// Test hooks: `orphan_reached` is set, then the task waits for `orphan_gate`, right after a
    /// run is flagged orphaned. `signal_count` counts the signals shutdown sends to agent groups.
    orphan_reached: ?*Io.Event = null,
    orphan_gate: ?*Io.Event = null,
    signal_count: std.atomic.Value(u32) = .init(0),
    /// Test hooks: `startRun` sets `admission_reached` and then waits for `admission_gate` after
    /// reserving its live record and persisting the row.
    admission_reached: ?*Io.Event = null,
    admission_gate: ?*Io.Event = null,

    pub fn init(app: *app_mod.App, links: Links, parent_env: *const std.process.Environ.Map) Manager {
        return .{ .app = app, .gpa = app.gpa, .io = app.io, .links = links, .parent_env = parent_env };
    }

    /// Call after a `shutdown` that returned without error, or when no run is live. A record
    /// that is still registered (a failed shutdown left an agent group alive) is the only owner
    /// able to end that group, so it is neither freed nor forgotten silently: deinit reports it at
    /// error level and leaks the registry instead.
    pub fn deinit(m: *Manager) void {
        m.tasks.cancel(m.io);
        if (m.unresolved_preflight != null) {
            m.loud("deinit with an unresolved private Git preparation", .{});
            return;
        }
        if (m.live.count() > 0) {
            m.loud("deinit with {d} run(s) still registered: their records are leaked on purpose", .{m.live.count()});
            return;
        }
        m.live.deinit(m.gpa);
    }

    fn lock(m: *Manager) void {
        m.mutex.lockUncancelable(m.io);
    }

    fn unlock(m: *Manager) void {
        m.mutex.unlock(m.io);
    }

    // The database, always through the App lock.

    fn dbOf(state: *app_mod.State) error{NoDatabase}!sqlite.Db {
        return .{ .handle = state.db orelse return error.NoDatabase };
    }

    const InsertCtx = struct {
        run: NewRun,
        now_ms: i64,
        arena: Allocator,
        proposed_owner: ?checkout_owners.NewOwner,
        wake_id: ?[]const u8 = null,
        wake_scope: ?WakeAssignment = null,
        interview: ?struct { scope: InterviewScope, round: interviews.Round } = null,
        hiring_wake: ?struct { scope: InterviewScope, wake_id: []const u8 } = null,
        policy_wake: ?struct { scope: policy_wakes.Scope, wake_id: []const u8 } = null,
    };

    const Inserted = struct {
        owner: ?checkout_owners.Owner = null,
        work: ?admission.Work = null,
        manual_prompt: ?[]const u8 = null,
        wake_skipped: bool = false,
        interview: ?interviews.Work = null,
        hiring_wake: ?struct { work: reviewers.Work, prompt: []const u8 } = null,
        policy_wake: ?struct { work: policy_wakes.Work, prompt: []const u8 } = null,
    };

    fn insertLocked(ctx: InsertCtx, state: *app_mod.State) !Inserted {
        return (try dbOf(state)).transaction(ctx, insertTx);
    }

    fn matchesAttribution(provided: ?[]const u8, assigned: []const u8) bool {
        return std.mem.eql(u8, provided orelse return true, assigned);
    }

    const AccountSelection = struct { runtime: []const u8, id: []const u8 };

    fn validateRunAccountLocked(selection: AccountSelection, state: *app_mod.State) !void {
        return validateRunAccount(try dbOf(state), selection.runtime, selection.id);
    }

    fn validateRunAccount(db: sqlite.Db, runtime: []const u8, id: []const u8) !void {
        const row = try db.prepare("SELECT runtime, state, kind, home FROM agent_accounts WHERE id = ?");
        defer row.finalize();
        try row.bindText(1, id);
        if (!try row.step()) return error.AccountUnknown;
        if (!std.mem.eql(u8, (try row.text(0)).?, runtime)) return error.AccountWrongRuntime;
        const State = enum { active, unknown, pending, logged_out, probe_failed, disabled, removing, removed };
        switch (std.meta.stringToEnum(State, (try row.text(1)).?) orelse return error.CorruptAccount) {
            .active, .unknown => {},
            .pending => return error.AccountPending,
            .logged_out => return error.AccountLoggedOut,
            .probe_failed => return error.AccountProbeFailed,
            .disabled => return error.AccountDisabled,
            .removing => return error.AccountRemoving,
            .removed => return error.AccountRemoved,
        }
        const prefix = "default:";
        if (!std.mem.startsWith(u8, id, prefix) or !std.mem.eql(u8, id[prefix.len..], runtime) or
            !std.mem.eql(u8, (try row.text(2)).?, "login") or !row.isNull(3)) return error.AccountNotDefault;
    }

    fn insertTx(ctx: InsertCtx, db: sqlite.Db) !Inserted {
        var result: Inserted = .{};
        var run = ctx.run;
        if (ctx.wake_id) |wake_id| {
            if (ctx.proposed_owner == null) return error.WakeRequiresFreshRun;
            const work = admission.pending(db, ctx.arena, wake_id, run.repo, run.agent_id, ctx.now_ms, ctx.wake_scope) catch |err| switch (err) {
                error.WakeNoAccess => {
                    try admission.skipPendingManual(db, wake_id, ctx.now_ms);
                    return .{ .wake_skipped = true };
                },
                else => return err,
            };
            if (!matchesAttribution(run.task_id, work.task_id) or !matchesAttribution(run.member_id, work.member_id) or
                !matchesAttribution(run.project_id, work.project_id) or !matchesAttribution(run.org_id, work.org_id)) return error.WakeUnavailable;
            run.task_id = work.task_id;
            run.member_id = work.member_id;
            run.project_id = work.project_id;
            run.org_id = work.org_id;
            if (!matchesAttribution(run.batch_id, wake_id)) return error.WakeUnavailable;
            run.batch_id = wake_id;
            result.work = work;
            if (work.manual) {
                run.prompt = try admission.manualPrompt(db, ctx.arena, work.task_id);
                result.manual_prompt = run.prompt;
            }
        }
        if (ctx.interview) |interview| {
            if (ctx.proposed_owner == null or ctx.wake_id != null or run.member_id != null or
                run.task_id != null or run.project_id != null or run.batch_id != null or
                !std.mem.eql(u8, run.repo, interview.scope.source)) return error.InterviewUnavailable;
            const work = try interviews.validate(db, ctx.arena, interview.scope, interview.round, run.agent_id, null, ctx.now_ms);
            const default_id = try std.fmt.allocPrint(ctx.arena, "default:{s}", .{run.agent_id});
            run.account_id = default_id;
            run.org_id = interview.scope.org_id;
            run.charged_to = work.requester;
            run.model = work.model;
            result.interview = work;
        }
        if (ctx.hiring_wake) |review| {
            if (ctx.proposed_owner == null or run.task_id != null or run.project_id != null or
                !std.mem.eql(u8, run.repo, review.scope.source)) return error.ReviewerUnavailable;
            const work = try reviewers.validate(db, ctx.arena, review.scope, review.wake_id, run.agent_id, null, ctx.now_ms);
            if (!matchesAttribution(run.member_id, work.member_id) or !matchesAttribution(run.org_id, review.scope.org_id) or
                !matchesAttribution(run.charged_to, work.member_id) or !matchesAttribution(run.batch_id, review.wake_id)) return error.ReviewerUnavailable;
            run.account_id = try std.fmt.allocPrint(ctx.arena, "default:{s}", .{run.agent_id});
            run.org_id = review.scope.org_id;
            run.member_id = work.member_id;
            run.charged_to = work.member_id;
            run.batch_id = review.wake_id;
            run.model = work.model;
            run.prompt = try reviewers.prompt(db, ctx.arena, review.scope, work);
            result.hiring_wake = .{ .work = work, .prompt = run.prompt };
        }
        if (ctx.policy_wake) |policy| {
            if (ctx.proposed_owner == null or run.task_id != null or run.project_id != null or
                !std.mem.eql(u8, run.repo, policy.scope.source)) return error.PolicyWakeUnavailable;
            const work = try policy_wakes.validate(db, ctx.arena, policy.scope, policy.wake_id, run.agent_id, null, ctx.now_ms);
            if (!matchesAttribution(run.member_id, work.member_id) or !matchesAttribution(run.org_id, policy.scope.org_id) or
                !matchesAttribution(run.charged_to, work.member_id) or !matchesAttribution(run.batch_id, policy.wake_id)) return error.PolicyWakeUnavailable;
            run.account_id = try std.fmt.allocPrint(ctx.arena, "default:{s}", .{run.agent_id});
            run.org_id = policy.scope.org_id;
            run.member_id = work.member_id;
            run.charged_to = work.member_id;
            run.batch_id = policy.wake_id;
            run.model = work.model;
            run.prompt = try policy_wakes.prompt(db, ctx.arena, policy.scope, work);
            result.policy_wake = .{ .work = work, .prompt = run.prompt };
        }
        if (run.account_id) |id| try validateRunAccount(db, run.agent_id, id);
        try insertRun(db, run, ctx.now_ms);
        if (ctx.proposed_owner) |owner| result.owner = try checkout_owners.reserveFreshLinuxRunInTx(db, ctx.arena, run.id, owner, ctx.now_ms);
        if (ctx.interview) |interview| try interviews.claim(db, interview.round, run.id);
        if (ctx.hiring_wake) |review| try reviewers.claim(db, review.wake_id, run.id, ctx.now_ms);
        if (ctx.policy_wake) |policy| try policy_wakes.claim(db, policy.scope, policy.wake_id, run.id, ctx.now_ms);
        if (ctx.wake_id) |wake_id| {
            const stmt = try db.prepare("UPDATE wakeups SET status = 'started', run_id = ?, started_at = ?, ended_at = NULL, not_before = NULL " ++
                "WHERE id = ? AND status = 'pending' AND run_id IS NULL AND (not_before IS NULL OR not_before <= ?2)");
            defer stmt.finalize();
            try stmt.bindText(1, run.id);
            try stmt.bindInt(2, ctx.now_ms);
            try stmt.bindText(3, wake_id);
            _ = try stmt.step();
            if (try rowsChanged(db) != 1) return error.WakeUnavailable;
        }
        return result;
    }

    const StartingCtx = struct {
        id: []const u8,
        now_ms: i64,
        owner: ?checkout_owners.Owner = null,
        fixture_checkout: ?worktree_mod.Worktree = null,
    };

    const Begin = enum { started, halted, ended };

    /// Moves a queued run to running unless the harness is halted or the run was already ended.
    fn beginLocked(ctx: StartingCtx, state: *app_mod.State) !Begin {
        const db = try dbOf(state);
        const owner = ctx.owner;
        if (owner) |row| {
            std.debug.assert(row.storageMode == .@"linux-srt-v1");
            if (!try setStartingMarker(db, ctx.id, row.checkoutPath, row.branch, process_identity.awaiting_start_gate)) return .ended;
        } else {
            const path = if (ctx.fixture_checkout) |tree| tree.path else null;
            const branch = if (ctx.fixture_checkout) |tree| tree.branch else null;
            if (!try setStarting(db, ctx.id, path, branch)) return .ended;
        }
        var buffer: [8]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buffer);
        const halted = try getFlag(db, fba.allocator(), "halted");
        if (halted != null and std.mem.eql(u8, halted.?, "1")) return .halted;
        if (owner == null and !try markRunning(db, ctx.id, ctx.now_ms)) return .ended;
        return .started;
    }

    const EventCtx = struct { m: *Manager, event: types.NewEvent, now_ms: i64, id: []const u8 };

    fn appendIn(m: *Manager, db: sqlite.Db, event: types.NewEvent, now_ms: i64, id: []const u8) !void {
        if (takeInjected(&m.inject_append_failures)) return error.Busy;
        if (m.links.append_event) |append| return append(m.links.ctx, m.gpa, db, event, id, now_ms);
        if (!builtin.is_test) return error.NoEventAppender;
        try insertEventPlain(db, event, id, now_ms);
    }

    fn appendLocked(ctx: EventCtx, state: *app_mod.State) !void {
        try ctx.m.appendIn(try dbOf(state), ctx.event, ctx.now_ms, ctx.id);
    }

    /// Persists an event, then tells the listeners. A failed append is returned to the lane,
    /// which ends the run as a fault.
    pub fn publish(m: *Manager, event: types.NewEvent) !void {
        const id = ids.uuidV7(m.io);
        try m.app.withLock(EventCtx{ .m = m, .event = event, .now_ms = ids.nowMs(m.io), .id = &id }, appendLocked);
        if (m.links.on_event) |listener| listener(m.links.ctx, event);
    }

    /// Unregisters a run, except one that still owns a surviving agent process.
    fn removeLive(m: *Manager, id: []const u8) void {
        m.lock();
        defer m.unlock();
        if (m.live.get(id)) |live| {
            if (live.survivor != null) return;
        }
        _ = m.live.remove(id);
    }

    const FinalizeCtx = struct {
        m: *Manager,
        id: []const u8,
        agent: []const u8,
        state: RunState,
        reason: ?[]const u8,
        now_ms: i64,
    };

    pub const InterruptedRunCheck = struct {
        ctx: *const anyopaque,
        matches: *const fn (*const anyopaque, sqlite.Db) anyerror!bool,
    };

    const EndEventCtx = struct {
        fin: FinalizeCtx,
        body: []const u8,
        event_id: []const u8,
        interrupted: ?InterruptedRunCheck,
    };

    /// One transaction ends the run, appends its end event, revokes tokens and settles its wake. The UPDATE only
    /// changes a row that has no ended_at, so only that caller gets true. Any failure rolls the end
    /// back for retry.
    fn endWithEvent(ctx: EndEventCtx, state: *app_mod.State) !bool {
        return (try dbOf(state)).transaction(ctx, endWithEventTx);
    }

    fn endWithEventTx(ctx: EndEventCtx, db: sqlite.Db) !bool {
        const fin = ctx.fin;
        if (ctx.interrupted != null) fin.m.lock();
        defer if (ctx.interrupted != null) fin.m.unlock();
        if (ctx.interrupted) |check| {
            if (fin.m.live.contains(fin.id) or !try check.matches(check.ctx, db)) return false;
        }
        if (takeInjected(&fin.m.inject_end_failures)) return error.Busy;
        const stmt = try db.prepare("UPDATE runs SET state = ?, reason = ?, ended_at = ? WHERE id = ? AND ended_at IS NULL");
        defer stmt.finalize();
        try stmt.bindText(1, @tagName(fin.state));
        try bindOpt(stmt, 2, fin.reason);
        try stmt.bindInt(3, fin.now_ms);
        try stmt.bindText(4, fin.id);
        _ = try stmt.step();
        if (try rowsChanged(db) == 0) return false;
        try fin.m.appendIn(db, .{ .kind = .run, .run_id = fin.id, .agent = fin.agent, .body = ctx.body }, fin.now_ms, ctx.event_id);
        try mcp_tokens.revokeIn(db, fin.id);
        try @import("../heartbeat/repo.zig").settleRunWakes(db, fin.id, @tagName(fin.state), fin.reason, fin.now_ms);
        var scratch = std.heap.ArenaAllocator.init(fin.m.gpa);
        defer scratch.deinit();
        try interview_rounds.settle(db, scratch.allocator(), fin.m.io, fin.now_ms, fin.id, fin.state == .completed);
        return true;
    }

    fn releaseLocked(ctx: FinalizeCtx, state: *app_mod.State) void {
        const db = dbOf(state) catch |err| {
            std.log.warn("run {s}: not released: {t}", .{ ctx.id, err });
            return;
        };
        if (ctx.m.links.release_run) |release| release(ctx.m.links.ctx, db, ctx.id);
        if (ctx.m.links.expire_approvals) |expire| expire(ctx.m.links.ctx, db, ctx.id);
    }

    /// Ends the run once. Shutdown and the lane's own return can both end the same run; the first
    /// one wins and only it releases (finalize in manager.ts). The end and its event are one
    /// transaction. A failed write leaves the run registered and is returned, so the caller can
    /// retry.
    pub fn finalize(m: *Manager, id: []const u8, agent: []const u8, state: RunState, reason: ?[]const u8) !void {
        {
            m.lock();
            defer m.unlock();
            if (m.live.get(id)) |live| {
                if (live.input.guarded() and live.survivor != null) return error.AgentSurvived;
            }
        }
        _ = try m.finalizeChecked(id, agent, state, reason, null);
    }

    pub fn finalizeInterrupted(m: *Manager, id: []const u8, agent: []const u8, check: InterruptedRunCheck) !bool {
        return m.finalizeChecked(id, agent, .failed, "harness_restart", check);
    }

    fn finalizeChecked(m: *Manager, id: []const u8, agent: []const u8, state: RunState, reason: ?[]const u8, interrupted: ?InterruptedRunCheck) !bool {
        const fin: FinalizeCtx = .{ .m = m, .id = id, .agent = agent, .state = state, .reason = reason, .now_ms = ids.nowMs(m.io) };
        // The whole reason is stored, as in TS: `${state}: ${reason}` with no cap.
        const body = if (reason) |text|
            try std.fmt.allocPrint(m.gpa, "{t}: {s}", .{ state, text })
        else
            try m.gpa.dupe(u8, @tagName(state));
        defer m.gpa.free(body);
        const event_id = ids.uuidV7(m.io);
        const changed = try m.app.withLock(EndEventCtx{ .fin = fin, .body = body, .event_id = &event_id, .interrupted = interrupted }, endWithEvent);
        defer if (interrupted == null) m.removeLive(id);
        if (!changed) return false;
        defer m.app.withLock(fin, releaseLocked);
        if (m.links.on_event) |listener| listener(m.links.ctx, .{ .kind = .run, .run_id = id, .agent = agent, .body = body });
        return true;
    }

    /// Whether the run has an expired approval; null when the read keeps failing.
    fn readExpiredApproval(m: *Manager, id: []const u8) ?bool {
        var attempt: i64 = 1;
        while (attempt <= 3) : (attempt += 1) {
            if (m.app.withLock(EndCtx{ .m = m, .id = id }, expiredLocked)) |expired| return expired else |err| {
                std.log.warn("run {s}: approval check attempt {d} failed: {t}", .{ id, attempt, err });
                if (attempt < 3) m.io.sleep(.fromMilliseconds(20 * attempt), .awake) catch return null;
            }
        }
        m.loud("run {s}: approval check failed, failing the run closed", .{id});
        return null;
    }

    /// Error-level report of a failure that leaves data wrong or a run unowned. `Links.report_error`
    /// replaces the log line when the server wants to alert on it.
    fn loud(m: *Manager, comptime fmt: []const u8, args: anytype) void {
        var buffer: [512]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, fmt, args) catch buffer[0..];
        if (m.links.report_error) |report| return report(m.links.ctx, message);
        std.log.err("{s}", .{message});
    }

    /// Bounded retries with a short backoff for a transient failure such as Busy.
    fn finalizeRetrying(m: *Manager, id: []const u8, agent: []const u8, state: RunState, reason: ?[]const u8) bool {
        var attempt: i64 = 1;
        while (attempt <= finalize_attempts) : (attempt += 1) {
            if (m.finalize(id, agent, state, reason)) return true else |err| {
                std.log.warn("run {s}: finalize attempt {d} failed: {t}", .{ id, attempt, err });
                if (attempt < finalize_attempts) m.io.sleep(.fromMilliseconds(20 * attempt), .awake) catch return false;
            }
        }
        m.loud("run {s} could not be finalized as {t}: it stays registered as finalize_failed until shutdown", .{ id, state });
        return false;
    }

    /// Ends a run, or keeps its record flagged with the intended outcome when the write keeps
    /// failing. True when the run ended and its record can be freed.
    fn endOrOrphan(m: *Manager, live: *Live, state: RunState, reason: ?[]const u8) bool {
        if (m.finalizeRetrying(live.id, live.agent, state, reason)) return true;
        {
            m.lock();
            defer m.unlock();
            live.orphaned = true;
            live.pending_state = state;
            live.pending_reason = if (reason) |text| live.arena.allocator().dupe(u8, text) catch null else null;
        }
        m.pauseAfterOrphan();
        return false;
    }

    /// Registers a surviving agent process with its run, flagged orphaned, so the record stays
    /// until shutdown has killed and freed the process.
    fn keepSurvivor(m: *Manager, live: *Live, proc: *process_mod.Process, callback: ?*Listener, reason: ?[]const u8) void {
        if (callback) |listener| listener.quiesce();
        m.lock();
        defer m.unlock();
        live.survivor = proc;
        live.survivor_callback = callback;
        live.orphaned = true;
        live.pending_state = .failed;
        live.pending_reason = if (reason) |text| live.arena.allocator().dupe(u8, text) catch null else null;
    }

    fn clearPid(m: *Manager, live: *Live) void {
        m.lock();
        defer m.unlock();
        live.pid.store(0, .release);
    }

    fn pauseAfterOrphan(m: *Manager) void {
        if (m.orphan_reached) |event| event.set(m.io);
        if (m.orphan_gate) |gate| gate.waitUncancelable(m.io);
    }

    // Live runs.

    pub fn isHalted(m: *Manager) !bool {
        return m.app.withLock({}, haltedLocked);
    }

    fn haltedLocked(_: void, state: *app_mod.State) !bool {
        var buffer: [8]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buffer);
        const value = try getFlag(try dbOf(state), fba.allocator(), "halted");
        return value != null and std.mem.eql(u8, value.?, "1");
    }

    const KillCtx = struct { m: *Manager, id: []const u8 };

    fn expireLocked(ctx: KillCtx, state: *app_mod.State) void {
        const db = dbOf(state) catch |err| {
            std.log.warn("run {s}: approvals not expired on kill: {t}", .{ ctx.id, err });
            return;
        };
        if (ctx.m.links.expire_approvals) |expire| expire(ctx.m.links.ctx, db, ctx.id);
    }

    /// Aborts a live run. The reason sticks to the first kill. False when no such run is live.
    pub fn killRun(m: *Manager, id: []const u8, reason: []const u8) !bool {
        {
            m.lock();
            defer m.unlock();
            const run = m.live.get(id) orelse return false;
            if (run.kill_reason == null) run.kill_reason = try run.arena.allocator().dupe(u8, reason);
            abortRun(run);
        }
        m.app.withLock(KillCtx{ .m = m, .id = id }, expireLocked);
        return true;
    }

    pub fn signalGrantLoss(m: *Manager, id: []const u8) void {
        m.lock();
        defer m.unlock();
        const run = m.live.get(id) orelse return;
        if (run.kill_reason == null) run.kill_reason = "grant_changed";
        abortRun(run);
    }

    const FlagCtx = struct { value: []const u8 };

    fn haltFlagLocked(ctx: FlagCtx, state: *app_mod.State) !void {
        try setFlag(try dbOf(state), "halted", ctx.value);
    }

    pub fn setHalted(m: *Manager, halted: bool) !void {
        try m.app.withLock(FlagCtx{ .value = if (halted) "1" else "0" }, haltFlagLocked);
        if (!halted) return;
        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        for (try m.liveIds(arena.allocator())) |id| _ = try m.killRun(id, "halted");
    }

    fn liveIds(m: *Manager, a: Allocator) ![]const []const u8 {
        m.lock();
        defer m.unlock();
        var list: std.ArrayList([]const u8) = .empty;
        var it = m.live.keyIterator();
        while (it.next()) |key| try list.append(a, try a.dupe(u8, key.*));
        return list.toOwnedSlice(a);
    }

    /// Runs whose task is still working; a record kept for a failed finalize does not count.
    fn activeCount(m: *Manager) usize {
        m.lock();
        defer m.unlock();
        var n: usize = 0;
        var it = m.live.valueIterator();
        while (it.next()) |entry| {
            if (!entry.*.orphaned) n += 1;
        }
        return n;
    }

    pub fn liveCount(m: *Manager) usize {
        m.lock();
        defer m.unlock();
        return m.live.count();
    }

    /// Starts a run and returns its id; the lane runs on a task of the manager. Launch failures
    /// end the run as failed before this returns.
    pub fn startRun(m: *Manager, input: StartInput) ![ids.uuid_len]u8 {
        if (input.wake_id != null and !input.fresh_linux) return error.WakeRequiresFreshRun;
        const interview_scope = if (input.hiring()) scope: {
            if (!input.fresh_linux or input.wake_id != null or input.account_id != null or
                (input.interview != null and input.hiring_wake_id != null)) return error.InterviewUnavailable;
            const config = m.fresh_linux orelse return error.SandboxUnavailable;
            break :scope config.interview orelse return error.SandboxUnavailable;
        } else null;
        const policy_scope = if (input.policy_wake_id != null) scope: {
            if (!input.fresh_linux or input.wake_id != null or input.account_id != null or input.hiring()) return error.PolicyWakeUnavailable;
            const config = m.fresh_linux orelse return error.SandboxUnavailable;
            break :scope config.policy orelse return error.SandboxUnavailable;
        } else null;
        {
            m.lock();
            defer m.unlock();
            if (m.shutting_down.load(.acquire)) return error.ShuttingDown;
            m.starters += 1;
        }
        defer {
            m.lock();
            m.starters -= 1;
            m.unlock();
        }
        if (input.fresh_linux) {
            if (input.account_id) |id| {
                try m.app.withLock(AccountSelection{ .runtime = input.spec.id, .id = id }, validateRunAccountLocked);
            }
        }
        const id = ids.uuidV7(m.io);
        const live = try m.gpa.create(Live);
        live.* = .{ .arena = .init(m.gpa), .manager = m, .id = undefined, .agent = undefined, .input = undefined };
        var handed_off = false;
        errdefer if (!handed_off) disposeLive(live);
        const a = live.arena.allocator();
        live.id = try a.dupe(u8, &id);
        live.agent = try a.dupe(u8, input.spec.id);
        live.input = try cloneInput(a, input);

        const proposed = if (input.fresh_linux) m.proposeFresh(live) catch |err| {
            if (live.fresh != null and hasFreshCleanup(&live.fresh.?)) {
                m.lock();
                m.unresolved_preflight = live;
                m.unlock();
                handed_off = true;
            }
            return err;
        } else null;
        m.lock();
        const admitted_for_commit = !m.shutting_down.load(.acquire);
        if (admitted_for_commit) m.live.put(m.gpa, live.id, live) catch {
            m.unlock();
            return error.OutOfMemory;
        };
        m.unlock();
        if (!admitted_for_commit) return error.ShuttingDown;
        handed_off = true;
        const inserted = m.app.withLock(InsertCtx{
            .run = .{
                .id = live.id,
                .task_id = input.task_id,
                .member_id = input.member_id,
                .project_id = input.project_id,
                .org_id = input.org_id,
                .charged_to = input.charged_to,
                .agent_id = input.spec.id,
                .account_id = input.account_id,
                .model = input.model,
                .repo = input.repo,
                .prompt = input.prompt,
                .attempt = input.attempt,
                .batch_id = input.batch_id,
            },
            .now_ms = ids.nowMs(m.io),
            .arena = a,
            .proposed_owner = proposed,
            .wake_id = input.wake_id,
            .wake_scope = if (m.fresh_linux) |config| config.assignment else null,
            .interview = if (input.interview) |round| .{ .scope = interview_scope.?, .round = round } else null,
            .hiring_wake = if (input.hiring_wake_id) |wake| .{ .scope = interview_scope.?, .wake_id = wake } else null,
            .policy_wake = if (input.policy_wake_id) |wake| .{ .scope = policy_scope.?, .wake_id = wake } else null,
        }, insertLocked) catch |err| {
            m.removeLive(live.id);
            disposeLive(live);
            return err;
        };
        if (inserted.wake_skipped) {
            m.removeLive(live.id);
            disposeLive(live);
            return error.WakeUnavailable;
        }
        if (live.fresh) |*fresh| fresh.owner = inserted.owner.?;
        if (inserted.manual_prompt) |prompt| live.input.prompt = prompt;
        if (inserted.work) |work| {
            live.input.task_id = work.task_id;
            live.input.member_id = work.member_id;
            live.input.project_id = work.project_id;
            live.input.org_id = work.org_id;
        }
        if (inserted.interview) |work| {
            live.input.org_id = interview_scope.?.org_id;
            live.input.charged_to = work.requester;
            live.input.model = work.model;
        }
        if (inserted.hiring_wake) |review| {
            live.hiring_phase = review.work.phase;
            live.input.org_id = interview_scope.?.org_id;
            live.input.member_id = review.work.member_id;
            live.input.charged_to = review.work.member_id;
            live.input.model = review.work.model;
            live.input.prompt = review.prompt;
        }
        if (inserted.policy_wake) |policy| {
            live.policy_kind = policy.work.kind;
            live.input.org_id = policy_scope.?.org_id;
            live.input.member_id = policy.work.member_id;
            live.input.charged_to = policy.work.member_id;
            live.input.model = policy.work.model;
            live.input.prompt = policy.prompt;
        }

        if (m.admission_reached) |event| event.set(m.io);
        if (m.admission_gate) |gate| gate.waitUncancelable(m.io);
        if (m.shutting_down.load(.acquire)) {
            m.endUnstarted(live, "killed", "harness_shutdown", null);
            return error.ShuttingDown;
        }
        if (!input.fresh_linux) {
            const fixture_checkout = if (input.fixture_home) |home|
                worktree_mod.create(a, m.io, a, m.parent_env, live.input.repo, home, live.id) catch |err| {
                    if (err == error.InvalidRepo) {
                        m.endUnstarted(live, "failed", "not_a_git_repo", null);
                    } else {
                        m.failLaunch(live, err);
                        destroyLive(live);
                    }
                    return id;
                }
            else
                null;
            live.fixture_worktree = if (fixture_checkout) |tree| tree.path else null;
            const started = m.app.withLock(StartingCtx{
                .id = live.id,
                .now_ms = ids.nowMs(m.io),
                .fixture_checkout = fixture_checkout,
            }, beginLocked) catch |err| {
                m.endUnstarted(live, "failed", "internal_error", err);
                return id;
            };
            switch (started) {
                .started => {},
                .halted => {
                    m.endUnstarted(live, "killed", "halted", null);
                    return id;
                },
                .ended => {
                    // Shutdown ended the row between admission and now: nothing to start or finalize.
                    m.endUnstarted(live, "killed", "harness_shutdown", null);
                    return id;
                },
            }
        }
        m.tasks.concurrent(m.io, runTask, .{live}) catch |err| {
            m.endUnstarted(live, "failed", "internal_error", err);
            return id;
        };
        return id;
    }

    fn proposeFresh(m: *Manager, live: *Live) !checkout_owners.NewOwner {
        const config = m.fresh_linux orelse return error.SandboxUnavailable;
        const input = live.input;
        const interview = if (input.hiring()) config.interview orelse return error.SandboxUnavailable else null;
        const policy = if (input.policy_wake_id != null) config.policy orelse return error.SandboxUnavailable else null;
        const source = if (interview) |scope| scope.source else if (policy) |scope| scope.source else config.source;
        if (builtin.os.tag != .linux or std.c.geteuid() == 0 or input.extra_env.len != 0 or
            input.spec.mode_option == null or input.spec.argv.len == 0 or
            !std.mem.eql(u8, source, input.repo) or !std.mem.eql(u8, config.agent_id, input.spec.id) or
            !std.mem.eql(u8, config.agent_executable, input.spec.argv[0])) return error.SandboxUnavailable;
        const arena = live.arena.allocator();
        live.fresh = .{ .context = .{
            .canonical_home = config.home,
            .source_worktree = source,
            .source_git_dir = try std.fs.path.join(arena, &.{ source, ".git" }),
            .protected_roots = try arena.dupe([]const u8, &.{config.user_home}),
            .owner_id = live.id,
            .trusted_git = config.git,
            .interview_revision = if (interview) |scope| scope.revision else if (policy) |scope| scope.revision else null,
        } };
        const fresh = &live.fresh.?;
        const private_git = try privateChild(m.io, config.home, "private-git");
        defer private_git.close(m.io);
        const guard_root = try std.fs.path.join(arena, &.{ config.home, "private-git" });
        const guards = try privateChild(m.io, guard_root, ".launch-locks");
        defer guards.close(m.io);
        fresh.source_guard = try lockFresh(m.io, guards, "source.lock");
        fresh.owner_guard = try lockFresh(m.io, guards, live.id);
        return switch (try private_checkout.proposeLinuxOwnerWithSourceLockHeld(arena, m.gpa, m.io, fresh.context)) {
            .proposed => |proposal| found: {
                fresh.default_branch = proposal.default_branch;
                break :found proposal.owner;
            },
            .failed => |failure| gitFailure(fresh, failure, m.gpa, m.io),
        };
    }

    /// Ends a run whose lane never started and frees its record.
    fn endUnstarted(m: *Manager, live: *Live, state: []const u8, reason: []const u8, err: ?anyerror) void {
        if (err) |e| std.log.warn("run {s} did not start: {t}", .{ live.id, e });
        const end_state = std.meta.stringToEnum(RunState, state).?;
        _ = m.endOrOrphan(live, end_state, reason);
        destroyLive(live);
    }

    /// A launch that fails publishes the cause and ends the run as launch_failed (prepare in
    /// manager.ts).
    fn failLaunch(m: *Manager, live: *Live, err: anyerror) void {
        var buffer: [128]u8 = undefined;
        const body = std.fmt.bufPrint(&buffer, "launch failed: {t}", .{err}) catch "launch failed";
        m.publish(.{ .kind = .@"error", .run_id = live.id, .agent = live.agent, .task_id = live.input.task_id, .body = body }) catch |publish_err| {
            std.log.warn("run {s}: launch failure event lost: {t}", .{ live.id, publish_err });
        };
        if (live.fresh != null and hasFreshCleanup(&live.fresh.?)) {
            m.lock();
            defer m.unlock();
            live.orphaned = true;
            live.pending_state = .failed;
            live.pending_reason = "launch_failed";
            return;
        }
        _ = m.endOrOrphan(live, .failed, "launch_failed");
    }

    /// Stops every live run: abort and SIGTERM, then SIGKILL on the agent groups once `grace_ms`
    /// is over, then end whatever is still registered so nothing outlives the harness. Returns
    /// error.AgentSurvived, with the count in `survivors_after_shutdown`, when an agent group
    /// could not be ended after the bounded retries, and error.RunStillRegistered when a run
    /// without a surviving process could not be finalized: those runs stay registered, and calling
    /// `shutdown` again retries them. `deinit` must not follow a failed shutdown.
    pub fn shutdown(m: *Manager, grace_ms: i64) !void {
        m.lock();
        {
            defer m.unlock();
            m.shutting_down.store(true, .release);
            var it = m.live.valueIterator();
            while (it.next()) |entry| {
                const run = entry.*;
                if (run.kill_reason == null) run.kill_reason = "harness_shutdown";
                abortRun(run);
                const pid = run.pid.load(.acquire);
                if (pid != 0) {
                    _ = m.signal_count.fetchAdd(1, .monotonic);
                    process_mod.signalGroup(pid, .TERM);
                }
            }
        }
        m.waitStarters(5000);
        {
            m.lock();
            const pending = m.starters != 0;
            const unresolved = m.unresolved_preflight;
            m.unlock();
            if (pending) return error.RunStillStarting;
            if (unresolved) |live| {
                try reapFreshGit(&live.fresh.?, m.gpa, m.io);
                m.lock();
                m.unresolved_preflight = null;
                m.unlock();
                disposeLive(live);
            }
        }
        try m.waitLiveEmpty(grace_ms);
        m.signalAll(.KILL);
        try m.waitLiveEmpty(1000);

        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const Straggler = struct { id: []const u8, agent: []const u8, state: RunState, reason: ?[]const u8, orphan: ?*Live, survivor: ?*process_mod.Process };
        var stragglers: std.ArrayList(Straggler) = .empty;
        {
            m.lock();
            defer m.unlock();
            var it = m.live.valueIterator();
            while (it.next()) |entry| {
                const run = entry.*;
                if (run.fresh != null and !run.owner_done) continue;
                const reason = if (run.orphaned) run.pending_reason else run.kill_reason orelse "harness_shutdown";
                try stragglers.append(a, .{
                    .id = try a.dupe(u8, run.id),
                    .agent = try a.dupe(u8, run.agent),
                    .state = if (run.orphaned) run.pending_state else .killed,
                    .reason = if (reason) |text| try a.dupe(u8, text) else null,
                    .orphan = if (run.orphaned) run else null,
                    .survivor = run.survivor,
                });
            }
        }
        for (stragglers.items) |s| {
            if (s.survivor) |proc| {
                if (m.endSurvivor(proc, s.id)) {
                    const live = s.orphan.?;
                    m.lock();
                    live.survivor = null;
                    const callback = live.survivor_callback;
                    live.survivor_callback = null;
                    m.unlock();
                    if (callback) |listener| listener.deinit();
                } else {
                    // Still alive: the record stays registered with its pgid for the next shutdown.
                    continue;
                }
            }
            if (s.orphan) |live| {
                if (live.fresh) |*fresh| reapFreshGit(fresh, m.gpa, m.io) catch |err| {
                    m.loud("run {s}: private Git preparation unresolved: {t}", .{ s.id, err });
                    continue;
                };
            }
            const ended = m.finalizeRetrying(s.id, s.agent, s.state, s.reason);
            if (ended) {
                if (s.orphan) |live| shutdownTake(live);
            }
        }
        m.lock();
        var survivors: usize = 0;
        var registered: usize = 0;
        var left = m.live.valueIterator();
        while (left.next()) |entry| {
            if (entry.*.survivor != null) survivors += 1;
            // A record shutdown already ended is only waiting for its owner task to free it.
            if (!entry.*.shutdown_took) registered += 1;
        }
        m.survivors_after_shutdown = survivors;
        m.unlock();
        if (survivors > 0) {
            m.loud("shutdown left {d} agent process group(s) alive; their runs stay registered", .{survivors});
            return error.AgentSurvived;
        }
        if (registered > 0) {
            m.loud("shutdown could not end {d} run(s); they stay registered", .{registered});
            return error.RunStillRegistered;
        }
    }

    /// Kills and reaps a surviving agent group, retrying a failed attempt once more after a pause.
    /// True when the group is gone and the process was freed.
    fn endSurvivor(m: *Manager, proc: *process_mod.Process, id: []const u8) bool {
        var attempt: i64 = 1;
        while (attempt <= 2) : (attempt += 1) {
            if (proc.terminate(1000)) |_| {
                proc.destroy();
                return true;
            } else |err| {
                m.loud("run {s}: agent process group {d} still alive, attempt {d}: {t}", .{ id, proc.pgid, attempt, err });
                if (attempt < 2) m.io.sleep(.fromMilliseconds(50), .awake) catch return false;
            }
        }
        return false;
    }

    fn signalAll(m: *Manager, sig: std.posix.SIG) void {
        m.lock();
        defer m.unlock();
        var it = m.live.valueIterator();
        while (it.next()) |entry| {
            const pid = entry.*.pid.load(.acquire);
            if (pid != 0) {
                _ = m.signal_count.fetchAdd(1, .monotonic);
                process_mod.signalGroup(pid, sig);
            }
        }
    }

    fn waitStarters(m: *Manager, limit_ms: i64) void {
        var waited: i64 = 0;
        while (waited < limit_ms) : (waited += 5) {
            m.lock();
            const pending = m.starters;
            m.unlock();
            if (pending == 0) return;
            m.io.sleep(.fromMilliseconds(5), .awake) catch return;
        }
        m.loud("shutdown gave up waiting for starting runs after {d} ms", .{limit_ms});
    }

    fn waitLiveEmpty(m: *Manager, limit_ms: i64) !void {
        var waited: i64 = 0;
        while (m.activeCount() > 0 and waited < limit_ms) : (waited += 10) {
            try m.io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    /// Blocks until every started run's task has returned.
    pub fn waitIdle(m: *Manager) !void {
        try m.tasks.await(m.io);
    }
};

fn cloneInput(a: Allocator, input: StartInput) Allocator.Error!StartInput {
    var copy = input;
    copy.fixture_home = if (input.fixture_home) |s| try a.dupe(u8, s) else null;
    copy.wake_id = if (input.wake_id) |s| try a.dupe(u8, s) else null;
    copy.hiring_wake_id = if (input.hiring_wake_id) |s| try a.dupe(u8, s) else null;
    copy.policy_wake_id = if (input.policy_wake_id) |s| try a.dupe(u8, s) else null;
    copy.interview = if (input.interview) |round| .{ .candidate_id = try a.dupe(u8, round.candidate_id), .kind = round.kind } else null;
    copy.spec.id = try a.dupe(u8, input.spec.id);
    const argv = try a.alloc([]const u8, input.spec.argv.len);
    for (input.spec.argv, argv) |arg, *dst| dst.* = try a.dupe(u8, arg);
    copy.spec.argv = argv;
    const egress = try a.alloc([]const u8, input.spec.egress.len);
    for (input.spec.egress, egress) |domain, *dst| dst.* = try a.dupe(u8, domain);
    copy.spec.egress = egress;
    if (input.spec.mode_option) |mode| copy.spec.mode_option = .{
        .config_id = try a.dupe(u8, mode.config_id),
        .value = try a.dupe(u8, mode.value),
    };
    copy.repo = try a.dupe(u8, input.repo);
    copy.prompt = try a.dupe(u8, input.prompt);
    copy.model = if (input.model) |s| try a.dupe(u8, s) else null;
    copy.account_id = if (input.account_id) |s| try a.dupe(u8, s) else null;
    copy.task_id = if (input.task_id) |s| try a.dupe(u8, s) else null;
    copy.member_id = if (input.member_id) |s| try a.dupe(u8, s) else null;
    copy.project_id = if (input.project_id) |s| try a.dupe(u8, s) else null;
    copy.org_id = if (input.org_id) |s| try a.dupe(u8, s) else null;
    copy.charged_to = if (input.charged_to) |s| try a.dupe(u8, s) else null;
    copy.batch_id = if (input.batch_id) |s| try a.dupe(u8, s) else null;
    const extra = try a.alloc(launch_mod.Extra, input.extra_env.len);
    for (input.extra_env, extra) |item, *dst| dst.* = .{ .key = try a.dupe(u8, item.key), .value = try a.dupe(u8, item.value) };
    copy.extra_env = extra;
    return copy;
}

/// The owner task's last act on its record. A record whose end state is still unwritten stays
/// for shutdown: whichever of the two comes second frees it.
fn destroyLive(live: *Live) void {
    const m = live.manager;
    m.lock();
    const handed_over = live.orphaned and !live.shutdown_took;
    if (handed_over) live.owner_done = true;
    m.unlock();
    if (!handed_over) freeLive(live);
}

/// Shutdown's side of the same handover, after it ended the orphan's row.
fn shutdownTake(live: *Live) void {
    const m = live.manager;
    m.lock();
    const owner_gone = live.owner_done;
    if (!owner_gone) live.shutdown_took = true;
    m.unlock();
    if (owner_gone) freeLive(live);
}

fn freeLive(live: *Live) void {
    const m = live.manager;
    m.lock();
    _ = m.live.remove(live.id);
    m.unlock();
    disposeLive(live);
}

fn disposeLive(live: *Live) void {
    const m = live.manager;
    std.debug.assert(live.survivor_callback == null);
    if (live.fresh) |fresh| {
        std.debug.assert(!hasFreshCleanup(&fresh));
        const Artifact = struct { parent: ?Io.Dir, identity: ?launch_artifacts.Witness, kind: launch_artifacts.Kind };
        for ([_]Artifact{
            .{ .parent = fresh.scratch_parent, .identity = fresh.scratch_identity, .kind = .@"run-scratch" },
            .{ .parent = fresh.run_parent, .identity = fresh.run_identity, .kind = .runs },
        }) |artifact| {
            const parent = artifact.parent orelse continue;
            defer parent.close(m.io);
            const identity = artifact.identity orelse continue;
            const home = Io.Dir.openDirAbsolute(m.io, m.fresh_linux.?.home, .{ .follow_symlinks = false }) catch |err| {
                m.loud("run {s}: {s} cleanup could not open Harness home: {t}", .{ live.id, @tagName(artifact.kind), err });
                continue;
            };
            defer home.close(m.io);
            launch_artifacts.remove(m.io, home, parent, live.id, identity.value()) catch |err|
                m.loud("run {s}: {s} cleanup deferred: {t}", .{ live.id, @tagName(artifact.kind), err });
        }
        if (fresh.owner_guard) |guard| guard.close(m.io);
        if (fresh.source_guard) |guard| guard.close(m.io);
    }
    live.arena.deinit();
    m.gpa.destroy(live);
}

fn privateChild(io: Io, base: []const u8, name: []const u8) !Io.Dir {
    var parent = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer parent.close(io);
    parent.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    if ((try dir.stat(io)).permissions.toMode() & 0o022 != 0) return error.UntrustedRunDirectory;
    return dir;
}

fn lockFresh(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const lock_file = dir.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
        error.PathAlreadyExists => try dir.openFile(io, name, .{ .follow_symlinks = false }),
        else => return err,
    };
    errdefer lock_file.close(io);
    const info = try lock_file.stat(io);
    if (info.kind != .file or info.permissions.toMode() & 0o777 != 0o600) return error.UntrustedRunDirectory;
    if (!try lock_file.tryLock(io, .exclusive)) return error.SourceBusy;
    return lock_file;
}

fn gitFailure(fresh: *FreshRun, failure: raw_process.Failure, allocator: Allocator, io: Io) anyerror {
    fresh.git_failure = failure;
    reapFreshGit(fresh, allocator, io) catch |err| return err;
    return failure.cause;
}

fn hasFreshCleanup(fresh: *const FreshRun) bool {
    return fresh.git_failure != null or fresh.deferred_stage != null;
}

fn reapFreshGit(fresh: *FreshRun, allocator: Allocator, io: Io) !void {
    if (fresh.git_failure) |*failure| {
        if (failure.survivor != null) _ = failure.retryCleanup();
        if (failure.survivor != null or failure.cleanup_error != null) return error.PrivateGitCleanupUnconfirmed;
        fresh.git_failure = null;
    }
    if (fresh.deferred_stage) |*stage| {
        try private_checkout.retryPreparationCleanup(io, allocator, stage);
        fresh.deferred_stage = null;
    }
}

fn deferredGitFailure(fresh: *FreshRun, deferred: private_checkout.DeferredPreparationCleanup, allocator: Allocator, io: Io) anyerror {
    fresh.deferred_stage = deferred.stage;
    if (deferred.failure) |failure| return gitFailure(fresh, failure, allocator, io);
    reapFreshGit(fresh, allocator, io) catch |err| return err;
    return deferred.cause;
}

// The hooks of one run, called from the lane's tasks.

fn liveOf(ctx: *anyopaque) *Live {
    return @ptrCast(@alignCast(ctx));
}

fn hookEmit(ctx: *anyopaque, event: types.NewEvent) anyerror!void {
    const live = liveOf(ctx);
    var full = event;
    full.run_id = live.id;
    full.agent = live.agent;
    full.task_id = live.input.task_id;
    try live.manager.publish(full);
}

fn hookDecide(ctx: *anyopaque, ask: types.Ask) anyerror!types.Verdict {
    const live = liveOf(ctx);
    const m = live.manager;
    if (live.input.interview != null) {
        live.denied.store(true, .release);
        return .deny;
    }
    const decide = m.links.decide orelse {
        live.denied.store(true, .release);
        return .deny;
    };
    if (live.fresh != null and !m.app.withLock(live, permissionRunAllowedLocked)) {
        live.denied.store(true, .release);
        return .deny;
    }
    const decision: Decision = .{
        .run = live.guard_run,
        .options = .{
            .approval_timeout_ms = m.approval_timeout_ms orelse guard_check.default_approval_timeout_ms,
            .ctx = live,
            .record_pending = recordApprovalPending,
            .on_pending = emitApprovalPending,
            .admission = if (live.fresh != null) .{
                .mutex = &live.permission_mutex,
                .abort = &live.abort,
                .allowed = approvalAllowed,
            } else null,
        },
    };
    // A guard that cannot decide must not let the action through (decideAsk in decide.ts).
    const verdict = decide(m.links.ctx, decision, ask) catch |err| {
        if (err == error.Canceled and live.abort.isSet()) return .deny;
        live.denied.store(true, .release);
        m.publish(.{ .kind = .@"error", .run_id = live.id, .agent = live.agent, .task_id = live.input.task_id, .body = "guard failed" }) catch |publish_err| {
            std.log.warn("run {s}: guard failure event lost: {t}", .{ live.id, publish_err });
        };
        std.log.warn("run {s}: guard failed: {t}", .{ live.id, err });
        return .deny;
    };
    if (verdict == .deny) live.denied.store(true, .release);
    return verdict;
}

fn approvalPendingEvent(live: *Live, approval_id: []const u8, buffer: *[64]u8) types.NewEvent {
    return .{
        .kind = .approval,
        .run_id = live.id,
        .agent = live.agent,
        .task_id = live.input.task_id,
        .body = std.fmt.bufPrint(buffer, "pending {s}", .{approval_id}) catch unreachable,
    };
}

fn recordApprovalPending(ctx: ?*anyopaque, db: sqlite.Db, approval_id: []const u8) !void {
    const live = liveOf(ctx orelse return error.MissingRun);
    const m = live.manager;
    const id = ids.uuidV7(m.io);
    var buffer: [64]u8 = undefined;
    try m.appendIn(db, approvalPendingEvent(live, approval_id, &buffer), ids.nowMs(m.io), &id);
}

fn emitApprovalPending(ctx: ?*anyopaque, approval_id: []const u8) void {
    const live = liveOf(ctx orelse return);
    const listener = live.manager.links.on_event orelse return;
    var buffer: [64]u8 = undefined;
    listener(live.manager.links.ctx, approvalPendingEvent(live, approval_id, &buffer));
}

const QuotaCtx = struct { m: *Manager, agent: []const u8, quota: types.Quota };

fn quotaLocked(ctx: QuotaCtx, state: *app_mod.State) !void {
    const record = ctx.m.links.record_quota orelse return;
    try record(ctx.m.links.ctx, try Manager.dbOf(state), ctx.agent, ctx.quota);
}

fn hookQuota(ctx: *anyopaque, quota: types.Quota) anyerror!void {
    const live = liveOf(ctx);
    if (quota.used_percent >= 100) live.quota_full.store(true, .release);
    try live.manager.app.withLock(QuotaCtx{ .m = live.manager, .agent = live.agent, .quota = quota }, quotaLocked);
}

fn hookProgress(ctx: *anyopaque, tokens: i64) anyerror!void {
    const live = liveOf(ctx);
    const m = live.manager;
    if (m.links.on_progress) |listener| listener(m.links.ctx, live.id, tokens);
}

const PidCtx = struct { id: []const u8, pid: i64, identity: ?[]const u8 = null };

fn pidLocked(ctx: PidCtx, state: *app_mod.State) !void {
    try setPid(try Manager.dbOf(state), ctx.id, ctx.pid, ctx.identity);
}

fn hookSpawn(ctx: *anyopaque, pid: std.posix.pid_t) anyerror!void {
    const live = liveOf(ctx);
    live.pid.store(pid, .release);
    const m = live.manager;
    var scratch: std.heap.ArenaAllocator = .init(m.gpa);
    defer scratch.deinit();
    const identity = if (builtin.os.tag == .linux and live.input.fresh_linux)
        try process_identity.captureLinux(scratch.allocator(), m.io, pid)
    else
        null;
    try m.app.withLock(PidCtx{ .id = live.id, .pid = pid, .identity = identity }, pidLocked);
}

fn hookLog(ctx: *anyopaque, message: []const u8) void {
    std.log.warn("run {s}: {s}", .{ liveOf(ctx).id, message });
}

const UsageCtx = struct { live: *Live, outcome: *const types.Outcome };

fn usageLocked(ctx: UsageCtx, state: *app_mod.State) !void {
    const m = ctx.live.manager;
    const record = m.links.record_usage orelse return;
    try record(m.links.ctx, try Manager.dbOf(state), ctx.live.id, ctx.live.agent, ctx.outcome.session_id, ctx.outcome.usage);
}

const EndCtx = struct { m: *Manager, id: []const u8 };

fn expiredLocked(ctx: EndCtx, state: *app_mod.State) !bool {
    if (takeInjected(&ctx.m.inject_expired_failures)) return error.Busy;
    return hasExpiredApproval(try Manager.dbOf(state), ctx.id);
}

/// True while a test hook still owes a failure; each call uses one up.
fn takeInjected(counter: *std.atomic.Value(u32)) bool {
    if (counter.load(.acquire) == 0) return false;
    _ = counter.fetchSub(1, .acq_rel);
    return true;
}

fn killReasonOf(live: *Live) ?[]const u8 {
    const m = live.manager;
    m.lock();
    defer m.unlock();
    return live.kill_reason;
}

/// The task of one run: the lane, then usage, then the end state (execute in manager.ts).
fn hookTerminating(ctx: *anyopaque) void {
    const live = liveOf(ctx);
    live.manager.clearPid(live);
}

fn hookInitialize(ctx: *anyopaque) anyerror!void {
    const live = liveOf(ctx);
    const m = live.manager;
    if (live.abort.isSet()) return error.RunAborted;
    const ready = try m.app.withLock(live, acknowledgeLocked);
    if (!ready) return error.RunAborted;
    const fresh = &live.fresh.?;
    if (fresh.source_guard) |guard| guard.close(m.io);
    fresh.source_guard = null;
}

fn acknowledgeLocked(live: *Live, state: *app_mod.State) !bool {
    try validateGuardedRun(live, try Manager.dbOf(state));
    if (try Manager.haltedLocked({}, state)) return false;
    return markRunning(try Manager.dbOf(state), live.id, ids.nowMs(live.manager.io));
}

const MarkReady = struct { arena: Allocator, owner: checkout_owners.Owner, now_ms: i64 };

fn markFreshReadyLocked(ctx: MarkReady, state: *app_mod.State) !checkout_owners.Owner {
    return checkout_owners.markReady(try Manager.dbOf(state), ctx.arena, ctx.owner, ctx.now_ms);
}

const RunCallbacks = struct {
    listener: *Listener,
    token: [mcp_tokens.token_len]u8,
    mcp_url: []const u8,
    hook_url: []const u8,

    fn start(live: *Live, arena: Allocator, home: []const u8) !RunCallbacks {
        const m = live.manager;
        const token = try @import("../auth/sessions.zig").newToken(m.io);
        const candidate = live.input.interview;
        const hiring_wake = live.input.hiring_wake_id != null;
        const policy_review = live.policy_kind == .review;
        const scopes: []const mcp_tokens.Scope = if (candidate != null)
            &.{ .report, .guard_hook, .interview }
        else if (hiring_wake) switch (live.hiring_phase orelse return error.ReviewerUnavailable) {
            .followups, .scoring => &.{ .report, .guard_hook, .hiring_review },
            .deciding => &.{ .report, .guard_hook, .hiring_decide },
        } else if (policy_review) &.{ .report, .guard_hook, .policy_review } else &.{ .report, .guard_hook };
        const holder: mcp_tokens.Holder = if (candidate) |round| .{ .candidate = .{
            .candidate_id = round.candidate_id,
            .org_id = live.input.org_id orelse return error.InterviewUnavailable,
        } } else if (hiring_wake or policy_review) .{ .member = .{
            .member_id = live.input.member_id orelse return error.GuardedMemberUnavailable,
            .org_id = live.input.org_id orelse return error.GuardedMemberUnavailable,
        } } else .none;
        var database_token = try mcp_tokens.mintForLiveRun(m.app, live.id, scopes, holder, ids.nowMs(m.io), &live.abort);
        defer std.crypto.secureZero(u8, &database_token);
        const listener = try Listener.start(m.gpa, m.io, .{
            .app = m.app,
            .deps = .{},
            .hub = m.callback_hub,
            .home = home,
            .admission_abort = &live.abort,
        }, &token, &database_token);
        errdefer listener.deinit();
        const authority = try sandbox.runCallbackAuthority(arena, listener.port());
        return .{
            .listener = listener,
            .token = token,
            .mcp_url = try std.fmt.allocPrint(arena, "http://{s}/mcp", .{authority}),
            .hook_url = try std.fmt.allocPrint(arena, "http://{s}/api/guard/hook", .{authority}),
        };
    }

    fn stop(owned: *?RunCallbacks) bool {
        const callbacks = owned.* orelse return false;
        owned.* = null;
        return callbacks.listener.stop();
    }
};

fn prepareFresh(live: *Live, arena: Allocator, extras: *std.ArrayList(launch_mod.Extra), owned: *?RunCallbacks) !launch_mod.Launch {
    const m = live.manager;
    const fresh = &live.fresh.?;
    const config = m.fresh_linux.?;
    const pending = fresh.owner.?;
    switch (try private_checkout.prepareLinuxOwned(m.gpa, m.io, fresh.context, pending)) {
        .prepared => |preparation| if (preparation != .created) return error.UnexpectedReusableCheckout,
        .failed => |failure| return gitFailure(fresh, failure, m.gpa, m.io),
        .deferred_cleanup => |deferred| return deferredGitFailure(fresh, deferred, m.gpa, m.io),
    }
    const owner = try m.app.withLock(MarkReady{ .arena = arena, .owner = pending, .now_ms = ids.nowMs(m.io) }, markFreshReadyLocked);
    const ready = switch (try private_checkout.requireLinuxSandboxReady(arena, m.gpa, m.io, fresh.context, owner)) {
        .ready => |readiness| readiness,
        .failed => |failure| return gitFailure(fresh, failure, m.gpa, m.io),
    };
    if (live.abort.isSet()) return error.RunAborted;
    const started = try m.app.withLock(Manager.StartingCtx{ .id = live.id, .now_ms = ids.nowMs(m.io), .owner = owner }, Manager.beginLocked);
    if (started != .started) return error.RunAborted;
    fresh.run_parent = try privateChild(m.io, config.home, "runs");
    try fresh.run_parent.?.createDir(m.io, live.id, .fromMode(0o700));
    fresh.run_identity = try launch_artifacts.capture(m.io, fresh.run_parent.?, live.id);
    try launch_artifacts.remember(m.app, live.id, .runs, &fresh.run_identity.?);
    fresh.scratch_parent = try privateChild(m.io, config.home, "run-scratch");
    try fresh.scratch_parent.?.createDir(m.io, live.id, .fromMode(0o700));
    fresh.scratch_identity = try launch_artifacts.capture(m.io, fresh.scratch_parent.?, live.id);
    try launch_artifacts.remember(m.app, live.id, .@"run-scratch", &fresh.scratch_identity.?);
    const run_dir = try std.fs.path.join(arena, &.{ config.home, "runs", live.id });
    owned.* = try RunCallbacks.start(live, arena, config.home);
    const callbacks = &owned.*.?;
    try extras.appendSlice(m.gpa, &.{
        .{ .key = "HARNESS_RUN_TOKEN", .value = &callbacks.token },
        .{ .key = "HARNESS_HOOK_URL", .value = callbacks.hook_url },
        .{ .key = "HARNESS_HOOK_SRT_PROXY_MODE", .value = "1" },
        .{ .key = "GIT_CONFIG_NOSYSTEM", .value = "1" },
        .{ .key = "GIT_CONFIG_GLOBAL", .value = "/dev/null" },
        .{ .key = "GIT_TERMINAL_PROMPT", .value = "0" },
    });
    const candidate = if (live.input.isolated()) policy: {
        var assets = try launch_mod.candidateSandbox(arena, config.srt, live.input.spec.argv[0], config.mcp_stdio);
        const projects = try @import("../auth/codes.zig").run(m.app, arena, interviews.projectPaths);
        assets.protected_paths = try std.mem.concat(arena, []const u8, &.{ &.{ config.source, config.user_home }, projects });
        const other = if (live.input.hiring()) config.policy else config.interview;
        if (other) |scope| assets.protected_paths = try std.mem.concat(arena, []const u8, &.{ assets.protected_paths, &.{scope.source} });
        break :policy assets;
    } else null;
    return launch_mod.buildLinuxSandboxed(m.gpa, m.io, &.{config.srt}, live.input.spec, .{
        .run_dir = run_dir,
        .worktree = owner.checkoutPath,
        .git_common_dir = owner.sourceGitDir,
        .git_worktree_dir = owner.privateGitDir,
        .branch = owner.branch,
        .private_checkout_ready = ready,
        .user_home = config.user_home,
        .harness_home = config.home,
        .agent_id = live.agent,
        .agent_egress = live.input.spec.egress,
        .run_callback_port = callbacks.listener.port(),
        .read_only_worktree = live.input.guarded(),
        .scratch_has_marker = fresh.scratch_identity.?.uses_marker,
        .candidate = candidate,
    }, m.parent_env, extras.items);
}

fn validateGuardedRun(live: *Live, db: sqlite.Db) !void {
    const input = live.input;
    if (!input.guarded()) return;
    if (live.abort.isSet()) return error.RunAborted;
    var scratch: std.heap.ArenaAllocator = .init(live.manager.gpa);
    defer scratch.deinit();
    if (input.interview) |round| {
        const scope = live.manager.fresh_linux.?.interview orelse return error.InterviewUnavailable;
        _ = try interviews.validate(db, scratch.allocator(), scope, round, live.agent, live.id, ids.nowMs(live.manager.io));
        return;
    }
    if (input.hiring_wake_id) |wake| {
        const scope = live.manager.fresh_linux.?.interview orelse return error.ReviewerUnavailable;
        const work = try reviewers.validate(db, scratch.allocator(), scope, wake, live.agent, live.id, ids.nowMs(live.manager.io));
        if (work.phase != (live.hiring_phase orelse return error.ReviewerUnavailable) or
            !Manager.matchesAttribution(input.member_id, work.member_id) or !Manager.matchesAttribution(input.org_id, scope.org_id))
            return error.ReviewerUnavailable;
        return;
    }
    if (input.policy_wake_id) |wake| {
        const scope = live.manager.fresh_linux.?.policy orelse return error.PolicyWakeUnavailable;
        const work = try policy_wakes.validate(db, scratch.allocator(), scope, wake, live.agent, live.id, ids.nowMs(live.manager.io));
        if (work.kind != (live.policy_kind orelse return error.PolicyWakeUnavailable) or
            !Manager.matchesAttribution(input.member_id, work.member_id) or !Manager.matchesAttribution(input.org_id, scope.org_id))
            return error.PolicyWakeUnavailable;
        return;
    }
    const wake_id = input.wake_id orelse return;
    const scope = if (live.manager.fresh_linux) |config| config.assignment else null;
    const work = try admission.started(db, scratch.allocator(), wake_id, live.id, input.repo, live.agent, ids.nowMs(live.manager.io), scope);
    if (!std.mem.eql(u8, input.task_id.?, work.task_id) or !std.mem.eql(u8, input.member_id.?, work.member_id) or
        !std.mem.eql(u8, input.project_id.?, work.project_id) or !std.mem.eql(u8, input.org_id.?, work.org_id)) return error.WakeUnavailable;
}

fn validatePermissionRun(live: *Live, db: sqlite.Db) !void {
    if (live.abort.isSet()) return error.RunAborted;
    if (live.fresh != null and !try codes.exists(
        db,
        "SELECT 1 FROM runs WHERE id = ? AND ended_at IS NULL AND state IN ('queued', 'starting', 'running') " ++
            "AND NOT EXISTS (SELECT 1 FROM instance_flags WHERE key = 'halted' AND value = '1')",
        &.{.{ .text = live.id }},
    )) return error.RunAborted;
    try validateGuardedRun(live, db);
}

fn approvalAllowed(ctx: ?*anyopaque, db: sqlite.Db) bool {
    validatePermissionRun(liveOf(ctx orelse return false), db) catch return false;
    return true;
}

fn permissionRunAllowedLocked(live: *Live, state: *app_mod.State) bool {
    return approvalAllowed(live, Manager.dbOf(state) catch return false);
}

fn abortRun(live: *Live) void {
    const io = live.manager.io;
    live.permission_mutex.lockUncancelable(io);
    defer live.permission_mutex.unlock(io);
    live.abort.set(io);
}

const WakeSpawn = struct { live: *Live, options: std.process.SpawnOptions };

fn spawnWakeLocked(ctx: WakeSpawn, state: *app_mod.State) !std.process.Child {
    try validateGuardedRun(ctx.live, try Manager.dbOf(state));
    return std.process.spawn(ctx.live.manager.io, ctx.options);
}

fn spawnWake(ctx: *anyopaque, options: std.process.SpawnOptions) anyerror!std.process.Child {
    const live = liveOf(ctx);
    return live.manager.app.withLock(WakeSpawn{ .live = live, .options = options }, spawnWakeLocked);
}

const WakeWrite = struct { live: *Live, process: *process_mod.Process, bytes: []const u8 };

fn writeWakeLocked(db: sqlite.Db, ctx: WakeWrite) anyerror!usize {
    const io = ctx.live.manager.io;
    ctx.live.permission_mutex.lockUncancelable(io);
    defer ctx.live.permission_mutex.unlock(io);
    try validatePermissionRun(ctx.live, db);
    return ctx.process.writeLinePart(ctx.bytes);
}

fn hookWakeWrite(ctx: *anyopaque, process: *process_mod.Process, bytes: []const u8) anyerror!usize {
    const live = liveOf(ctx);
    return codes.runTx(live.manager.app, WakeWrite{ .live = live, .process = process, .bytes = bytes }, writeWakeLocked);
}

fn wakeRunAdmission(live: *Live) ?acp.Admission {
    if (live.input.guarded()) return .{ .spawn = .{ .ctx = live, .spawn = spawnWake }, .write = hookWakeWrite };
    if (live.fresh != null) return .{ .write = hookWakeWrite };
    return null;
}

fn runTask(live: *Live) void {
    const m = live.manager;
    defer destroyLive(live);
    // Shutdown or a kill that arrived before the agent started: do not start it at all.
    if (live.abort.isSet()) {
        const kill = killReasonOf(live) orelse "killed";
        return finishRun(m, live, .{ .state = .killed, .reason = kill });
    }
    var extras: std.ArrayList(launch_mod.Extra) = .empty;
    defer extras.deinit(m.gpa);
    extras.appendSlice(m.gpa, &launch_mod.run_env) catch |err| return m.failLaunch(live, err);
    extras.append(m.gpa, .{ .key = "HARNESS_RUN_ID", .value = live.id }) catch |err| return m.failLaunch(live, err);
    extras.appendSlice(m.gpa, live.input.extra_env) catch |err| return m.failLaunch(live, err);
    var preparation: std.heap.ArenaAllocator = .init(m.gpa);
    defer preparation.deinit();
    var owned: ?RunCallbacks = null;
    defer _ = RunCallbacks.stop(&owned);
    const fresh = live.fresh != null;
    const built = if (fresh)
        prepareFresh(live, preparation.allocator(), &extras, &owned)
    else
        launch_mod.build(m.gpa, live.input.spec, live.fixture_worktree orelse live.input.repo, m.parent_env, extras.items);
    var launch = built catch |err| {
        if (RunCallbacks.stop(&owned)) return m.failLaunch(live, error.CallbackAdmissionFailed);
        if (err == error.RunAborted) return finishRun(m, live, .{ .state = .killed, .reason = killReasonOf(live) orelse "halted" });
        return m.failLaunch(live, err);
    };
    defer launch.deinit();
    if (live.fresh) |prepared| {
        if (!live.input.isolated()) {
            const config = m.fresh_linux.?;
            if (prepared.default_branch) |branch| live.guard_run = .{
                .id = live.id,
                .prompt = live.input.prompt,
                .scope = .{
                    .root = launch.cwd,
                    .home = config.user_home,
                    .harness_home = config.home,
                    .default_branch = branch,
                },
            };
        }
    }
    if (fresh and live.abort.isSet()) {
        if (RunCallbacks.stop(&owned)) return m.failLaunch(live, error.CallbackAdmissionFailed);
        return finishRun(m, live, .{ .state = .killed, .reason = killReasonOf(live) orelse "killed" });
    }
    var mcp_env: [2]types.RunConfig.Mcp.EnvVariable = undefined;
    const mcp: ?types.RunConfig.Mcp = if (owned) |*callbacks| server: {
        mcp_env = .{
            .{ .name = "HARNESS_MCP_URL", .value = callbacks.mcp_url },
            .{ .name = "HARNESS_MCP_TOKEN", .value = &callbacks.token },
        };
        break :server .{ .stdio = .{ .command = m.fresh_linux.?.mcp_stdio, .env = &mcp_env } };
    } else null;

    // The smoke runs name a tee file through the agent's env, as with acp-tee.ts.
    var tee_path: ?[]const u8 = null;
    for (live.input.extra_env) |item| {
        if (std.mem.eql(u8, item.key, "ACP_TEE_LOG")) tee_path = item.value;
    }
    const hooks: types.Hooks = .{
        .ctx = live,
        .emit = hookEmit,
        .decide = hookDecide,
        .on_quota = hookQuota,
        .on_progress = hookProgress,
        .on_spawn = hookSpawn,
        .on_initialize = if (fresh) hookInitialize else null,
        .on_terminating = if (fresh) hookTerminating else null,
        .log_error = hookLog,
    };
    const cfg: types.RunConfig = .{
        .run_id = live.id,
        .task_id = live.input.task_id,
        .cwd = launch.cwd,
        .prompt = live.input.prompt,
        .model = live.input.model,
        .spec = live.input.spec,
        .argv = launch.argv,
        .env = &launch.env,
        .gated_start = fresh,
        .mcp = mcp,
        .idle_timeout_ms = m.idle_timeout_ms,
        .tee_path = tee_path,
        .inject_terminate_failures = live.input.inject_terminate_failures,
        .decide_timeout_ms = if (m.approval_timeout_ms) |ms| ms + approval_slack_ms else 15 * 60_000,
    };
    finishLane(live, &owned, acp.executeWithAdmission(m.gpa, m.io, cfg, &hooks, &live.abort, wakeRunAdmission(live)));
}

fn finishLane(live: *Live, owned: *?RunCallbacks, lane_result: anyerror!types.Outcome) void {
    const m = live.manager;
    const survived = if (lane_result) |executed| executed.survivor != null else |_| false;
    const callback_failed = if (survived) false else RunCallbacks.stop(owned);
    // The lane reaped the agent: from here a signal to its pgid could hit an unrelated group.
    // A group that could not be ended keeps its pgid published so shutdown can retry the kill.
    if (!survived) m.clearPid(live);
    if (lane_result) |executed| {
        var outcome = executed;
        defer outcome.deinit();
        if (outcome.survivor) |proc| {
            const callback = if (owned.*) |callbacks| callbacks.listener else null;
            owned.* = null;
            m.keepSurvivor(live, proc, callback, outcome.error_text);
            if (live.input.guarded()) {
                mcp_tokens.revoke(m.app, live.id) catch |err| m.loud("run {s}: surviving run token revocation failed: {t}", .{ live.id, err });
                return;
            }
            if (live.fresh != null) return finishRun(m, live, .{ .state = .failed, .reason = outcome.error_text });
        }
        if (callback_failed and killReasonOf(live) == null) {
            return finishRun(m, live, .{ .state = .failed, .reason = "callback_admission_failed" });
        }
        // TS records usage inside the try of execute(): a throw there fails the run with the
        // message (manager.ts, `recordUsage(...)` then the catch that sets state failed).
        var usage_reason: [96]u8 = undefined;
        var usage_failure: ?[]const u8 = null;
        m.app.withLock(UsageCtx{ .live = live, .outcome = &outcome }, usageLocked) catch |err| {
            m.loud("run {s}: usage not recorded: {t}", .{ live.id, err });
            usage_failure = std.fmt.bufPrint(&usage_reason, "{t}", .{err}) catch "usage_failed";
        };
        if (usage_failure) |text| {
            const end: End = if (killReasonOf(live)) |kill|
                .{ .state = .killed, .reason = kill }
            else
                .{ .state = .failed, .reason = text };
            return finishRun(m, live, end);
        }
        const expired = m.readExpiredApproval(live.id) orelse {
            // Without the answer a timed-out approval could be missed, so the run cannot complete.
            const end: End = if (killReasonOf(live)) |kill|
                .{ .state = .killed, .reason = kill }
            else
                .{ .state = .failed, .reason = "internal_error" };
            return finishRun(m, live, end);
        };
        const end = endState(killReasonOf(live), expired, live.denied.load(.acquire), live.quota_full.load(.acquire), &outcome);
        finishRun(m, live, end);
    } else |err| {
        // The lane threw before it had an outcome; a kill that raced it still counts as a kill.
        var reason_buffer: [128]u8 = undefined;
        const reason = std.fmt.bufPrint(&reason_buffer, "{t}", .{err}) catch "internal_error";
        const end: End = if (killReasonOf(live)) |kill|
            .{ .state = .killed, .reason = kill }
        else
            .{ .state = .failed, .reason = if (callback_failed) "callback_admission_failed" else reason };
        finishRun(m, live, end);
    }
}

fn finishRun(m: *Manager, live: *Live, end: End) void {
    _ = m.endOrOrphan(live, end.state, end.reason);
}

test "fresh admission rolls the queued run back with the owner reservation" {
    const gpa = std.testing.allocator;
    var test_arena: std.heap.ArenaAllocator = .init(gpa);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const db = try sqlite.Db.open(gpa, ":memory:");
    defer db.close();
    const migrate = @import("../db/migrate.zig");
    _ = try migrate.run(db, &migrate.embedded);
    var state: app_mod.State = .{ .db = db.handle };
    const first = "11111111-1111-7111-8111-111111111111";
    const second = "22222222-2222-7222-8222-222222222222";
    var ctx: Manager.InsertCtx = .{
        .run = .{ .id = first, .agent_id = "codex", .repo = "/source", .prompt = "fixture" },
        .now_ms = 1,
        .arena = arena,
        .proposed_owner = .{
            .ownerId = first,
            .canonicalSourceRepo = "/source",
            .sourceGitDir = "/source/.git",
            .checkoutPath = "/worktree/fresh",
            .privateGitDir = "/private/fresh",
            .objectFormat = .sha1,
            .baseOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            .storageMode = .@"linux-srt-v1",
        },
    };
    const owner = (try Manager.insertLocked(ctx, &state)).owner.?;
    try std.testing.expectEqualStrings(first, owner.ownerId);
    try std.testing.expectEqual(RunState.queued, (try getRun(db, arena, first)).?.state);
    try std.testing.expectEqualStrings(first, (try checkout_owners.forRun(db, arena, first)).?.ownerId);
    ctx.run.id = second;
    ctx.proposed_owner.?.ownerId = second;
    try std.testing.expectError(error.Conflict, Manager.insertLocked(ctx, &state));
    try std.testing.expect((try getRun(db, arena, second)) == null);
    try std.testing.expect((try checkout_owners.forRun(db, arena, second)) == null);
}

const WakeFixture = @import("../auth/fixture.zig").Fixture;

test "grant loss prevents queued callback token mint while preserving the first kill reason" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const fixture = try WakeFixture.create(gpa, testing.io);
    defer fixture.destroy();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var manager = Manager.init(&fixture.app, .{}, &env);
    defer manager.deinit();

    const input: StartInput = .{ .spec = .{ .id = "codex", .argv = &.{} }, .repo = "/source", .prompt = "fixture" };
    var live: Live = .{ .arena = .init(gpa), .manager = &manager, .id = "revoked", .agent = input.spec.id, .input = input };
    defer live.arena.deinit();
    var earlier: Live = .{ .arena = .init(gpa), .manager = &manager, .id = "earlier", .agent = input.spec.id, .input = input, .kill_reason = "operator_kill" };
    defer earlier.arena.deinit();
    try manager.live.put(gpa, live.id, &live);
    defer manager.removeLive(live.id);
    try manager.live.put(gpa, earlier.id, &earlier);
    defer manager.removeLive(earlier.id);
    _ = try mcp_tokens.mint(&fixture.app, live.id, &.{.report}, .none, 1);
    _ = try mcp_tokens.mint(&fixture.app, "unaffected", &.{.report}, .none, 1);

    const GrantLoss = struct {
        fn apply(m: *Manager, state: *app_mod.State) !void {
            try mcp_tokens.revokeIn(try Manager.dbOf(state), "revoked");
            m.signalGrantLoss("revoked");
            m.signalGrantLoss("earlier");
        }
    };
    try fixture.app.withLock(&manager, GrantLoss.apply);
    try testing.expect(live.abort.isSet());
    try testing.expectEqualStrings("grant_changed", killReasonOf(&live).?);
    try testing.expect(earlier.abort.isSet());
    try testing.expectEqualStrings("operator_kill", killReasonOf(&earlier).?);
    try testing.expectEqual(@as(usize, 2), manager.liveCount());
    try testing.expectError(error.RunAborted, RunCallbacks.start(&live, live.arena.allocator(), "/"));
    try testing.expectEqual(@as(i64, 0), try countFixtureRows(fixture.db, "SELECT COUNT(*) FROM run_tokens WHERE run_id = 'revoked'"));
    try testing.expectEqual(@as(i64, 1), try countFixtureRows(fixture.db, "SELECT COUNT(*) FROM run_tokens WHERE run_id = 'unaffected'"));
}

test "fresh admission validates the explicit account before checkout preflight" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const fixture = try WakeFixture.create(gpa, testing.io);
    defer fixture.destroy();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var manager = Manager.init(&fixture.app, .{}, &env);
    defer manager.deinit();

    var input: StartInput = .{
        .fresh_linux = true,
        .spec = .{ .id = "codex", .argv = &.{} },
        .repo = "/source",
        .prompt = "fixture",
    };
    try testing.expectError(error.SandboxUnavailable, manager.startRun(input));
    input.account_id = "default:codex";
    try testing.expectError(error.AccountUnknown, manager.startRun(input));
    try testing.expectEqual(@as(usize, 0), manager.liveCount());
    try testing.expectEqual(@as(i64, 0), try countFixtureRows(fixture.db, "SELECT COUNT(*) FROM runs"));
}

fn expectWake(db: sqlite.Db, status: []const u8, run_id: ?[]const u8, started_at: ?i64, ended_at: ?i64) !void {
    const stmt = try db.prepare("SELECT status, run_id, started_at, ended_at FROM wakeups WHERE id = 'wake'");
    defer stmt.finalize();
    try std.testing.expect(try stmt.step());
    try std.testing.expectEqualStrings(status, (try stmt.text(0)).?);
    if (run_id) |id| {
        try std.testing.expectEqualStrings(id, (try stmt.text(1)).?);
    } else try std.testing.expect(stmt.isNull(1));
    try std.testing.expectEqual(started_at, optInt(stmt, 2));
    try std.testing.expectEqual(ended_at, optInt(stmt, 3));
}

fn countFixtureRows(db: sqlite.Db, sql: [:0]const u8) !i64 {
    const stmt = try db.prepare(sql);
    defer stmt.finalize();
    try std.testing.expect(try stmt.step());
    return stmt.int(0);
}

fn expectRevokedAcp(live: *Live, env: *const std.process.Environ.Map, comptime pause_method: []const u8) !void {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const cwd = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const script =
        \\IFS= read -r line || exit 1
        \\printf '%s\n' "$line" >> received
        \\if [ "$1" != initialize ]; then
        \\  printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        \\  IFS= read -r line || exit 1
        \\  printf '%s\n' "$line" >> received
        \\fi
        \\: > ready
        \\while [ ! -e release ]; do /bin/sleep 0.01; done
        \\if [ "$1" = initialize ]; then
        \\  printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        \\else
        \\  printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"fixture"}}'
        \\fi
        \\if [ "$1" = permission ]; then
        \\  IFS= read -r line || exit 1
        \\  printf '%s\n' "$line" >> received
        \\  printf '%s\n' '{"jsonrpc":"2.0","id":9,"method":"session/request_permission","params":{"options":[{"optionId":"allow","kind":"allow_once"}],"toolCall":{"title":"fixture"}}}'
        \\fi
        \\while IFS= read -r line; do printf '%s\n' "$line" >> received; done
    ;
    const argv = &.{ "/bin/sh", "-c", script, "fixture", pause_method };
    const Lane = struct {
        fn started(_: *anyopaque, _: std.posix.pid_t) anyerror!void {}

        fn decide(ctx: *anyopaque, _: types.Ask) anyerror!types.Verdict {
            try liveOf(ctx).manager.app.withLock({}, revoke);
            return .allow;
        }

        fn drive(outcome: *anyerror!types.Outcome, target: *Live, cfg: types.RunConfig) void {
            const hooks: types.Hooks = .{
                .ctx = target,
                .emit = hookEmit,
                .decide = decide,
                .on_quota = hookQuota,
                .on_progress = hookProgress,
                .on_spawn = started,
                .on_initialize = hookInitialize,
                .log_error = hookLog,
            };
            outcome.* = acp.executeWithAdmission(gpa, io, cfg, &hooks, &target.abort, wakeRunAdmission(target));
        }

        fn revoke(_: void, state: *app_mod.State) !void {
            try (try Manager.dbOf(state)).exec("UPDATE grants SET permission = 'read' WHERE id = 'grant'");
        }
    };
    var outcome: anyerror!types.Outcome = error.TestRunPending;
    defer if (outcome) |*value| value.deinit() else |_| {};
    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, Lane.drive, .{ &outcome, live, .{
        .run_id = live.id,
        .cwd = cwd,
        .prompt = "wake prompt must stay private",
        .model = null,
        .spec = .{ .id = live.agent, .argv = argv },
        .argv = argv,
        .env = env,
        .gated_start = true,
        .idle_timeout_ms = 3000,
    } });
    const deadline = Io.Clock.awake.now(io);
    while (true) {
        if (temp.dir.statFile(io, "ready", .{})) |_| break else |err| if (err != error.FileNotFound) return err;
        try testing.expect(deadline.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    const at_permission = std.mem.eql(u8, pause_method, "permission");
    if (!at_permission) try live.manager.app.withLock({}, Lane.revoke);
    try temp.dir.writeFile(io, .{ .sub_path = "release", .data = "" });
    try tasks.await(io);
    const result = try outcome;
    try testing.expectEqualStrings(if (at_permission) "adapter fault: WakeUnavailable" else "WakeUnavailable", result.error_text.?);
    try testing.expect(result.survivor == null);
    const received = try temp.dir.readFileAlloc(io, "received", gpa, .limited(4096));
    defer gpa.free(received);
    try testing.expect(std.mem.indexOf(u8, received, "\"method\":\"initialize\"") != null);
    try testing.expectEqual(!std.mem.eql(u8, pause_method, "initialize"), std.mem.indexOf(u8, received, "\"method\":\"session/new\"") != null);
    try testing.expectEqual(at_permission, std.mem.indexOf(u8, received, "session/prompt") != null);
    try testing.expectEqual(at_permission, std.mem.indexOf(u8, received, "wake prompt must stay private") != null);
    try testing.expect(std.mem.indexOf(u8, received, "\"optionId\":\"allow\"") == null);
}

fn expectRevokedPartialWrite(live: *Live, env: *const std.process.Environ.Map, db: sqlite.Db) !void {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const cwd = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cwd);
    const child = try process_mod.Process.spawn(gpa, io, .{
        .argv = &.{ "/bin/sleep", "10" },
        .cwd = cwd,
        .env = env,
        .max_line = 4096,
    });
    defer child.destroy();
    const flags = try child.setNonblockingInput();
    defer child.setInputFlags(flags) catch unreachable;
    const frame = try gpa.alloc(u8, 2 * 1024 * 1024);
    defer gpa.free(frame);
    @memset(frame, 'x');
    var written: usize = 0;
    while (written < frame.len) {
        const count = try hookWakeWrite(live, child, frame[written..]);
        if (count == 0) break;
        written += count;
    }
    try testing.expect(written > 0 and written < frame.len);
    try db.exec("UPDATE grants SET permission = 'read' WHERE id = 'grant'");
    try testing.expectError(error.WakeUnavailable, hookWakeWrite(live, child, frame[written..]));
}

test "wake run commits attribution, queued row and checkout reservation together" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    const fx = try WakeFixture.create(gpa, io);
    defer fx.destroy();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var m = Manager.init(&fx.app, .{}, &env);
    defer m.deinit();
    try testing.expectError(error.WakeRequiresFreshRun, m.startRun(.{ .wake_id = "wake", .spec = undefined, .repo = "/source", .prompt = "fixture" }));
    try fx.db.exec(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('owner', 'owner', 'Owner', 1), ('grantee', 'grantee', 'Grantee', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('member', 'grantee', 'agent', 'codex', 'member', 'Member', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, repo, created_at) VALUES ('project', 'owner', 'P', 'Project', '/source', 1);
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
        \\VALUES ('grant', 'project', 'grantee', 'write', 'human', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, created_by, created_at, updated_at)
        \\VALUES ('task', 'owner', 'project', 1, 'Task', 'todo', 1, 'member', 'human', 1, 1);
        \\INSERT INTO wakeups (id, member_id, reason, task_id, status, created_at, not_before, detail)
        \\VALUES ('wake', 'member', 'assignment', 'task', 'pending', 1, 10, '{"existing":true}');
    );

    const id = "11111111-1111-7111-8111-111111111111";
    var ctx: Manager.InsertCtx = .{
        .run = .{ .id = id, .agent_id = "codex", .repo = "/source", .prompt = "fixture" },
        .now_ms = 9,
        .arena = arena.allocator(),
        .wake_id = "wake",
        .proposed_owner = .{
            .ownerId = id,
            .canonicalSourceRepo = "/source",
            .sourceGitDir = "/source/.git",
            .checkoutPath = "/worktree/fresh",
            .privateGitDir = "/private/fresh",
            .objectFormat = .sha1,
            .baseOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            .storageMode = .@"linux-srt-v1",
        },
    };
    try testing.expectError(error.WakeUnavailable, fx.app.withLock(ctx, Manager.insertLocked));
    ctx.now_ms = 10;
    ctx.run.org_id = "owner";
    try testing.expectError(error.WakeUnavailable, fx.app.withLock(ctx, Manager.insertLocked));
    ctx.run.org_id = null;
    try fx.db.exec("CREATE TRIGGER reject_owner BEFORE INSERT ON private_git_attempts BEGIN SELECT RAISE(ABORT, 'fixture reservation failure'); END");
    try testing.expectError(error.Constraint, fx.app.withLock(ctx, Manager.insertLocked));
    try fx.db.exec("DROP TRIGGER reject_owner");
    try fx.db.exec("CREATE TRIGGER reject_link BEFORE UPDATE ON wakeups WHEN NEW.status = 'started' BEGIN SELECT RAISE(IGNORE); END");
    try testing.expectError(error.WakeUnavailable, fx.app.withLock(ctx, Manager.insertLocked));
    try fx.db.exec("DROP TRIGGER reject_link");
    try expectWake(fx.db, "pending", null, null, null);
    try testing.expect((try getRun(fx.db, ctx.arena, id)) == null);
    try testing.expect((try checkout_owners.get(fx.db, ctx.arena, id)) == null);
    try testing.expect((try checkout_owners.forRun(fx.db, ctx.arena, id)) == null);

    const inserted = try fx.app.withLock(ctx, Manager.insertLocked);
    try testing.expectEqualStrings(id, inserted.owner.?.ownerId);
    try testing.expectEqualStrings(id, (try checkout_owners.forRun(fx.db, ctx.arena, id)).?.ownerId);
    try expectWake(fx.db, "started", id, 10, null);
    const row = (try getRun(fx.db, ctx.arena, id)).?;
    try testing.expectEqual(RunState.queued, row.state);
    try testing.expectEqualStrings("task", row.task_id.?);
    try testing.expectEqualStrings("member", row.member_id.?);
    try testing.expectEqualStrings("wake", row.batch_id.?);
    try testing.expectEqual(@as(i64, 1), try countFixtureRows(fx.db, "SELECT count(*) FROM runs WHERE org_id = 'grantee' AND project_id = 'project'"));
    try testing.expectError(error.WakeUnavailable, fx.app.withLock(ctx, Manager.insertLocked));

    var live: Live = .{
        .arena = undefined,
        .manager = &m,
        .id = id,
        .agent = "codex",
        .input = .{ .wake_id = "wake", .spec = undefined, .repo = "/source", .prompt = "fixture", .task_id = "task", .member_id = "member", .project_id = "project", .org_id = "grantee" },
        .fresh = .{ .context = undefined },
    };
    try expectRevokedAcp(&live, &env, "initialize");
    try testing.expectEqual(RunState.queued, (try getRun(fx.db, ctx.arena, id)).?.state);
    try testing.expectError(error.WakeUnavailable, spawnWake(&live, .{ .argv = &.{"/bin/false"} }));
    try fx.db.exec("UPDATE grants SET permission = 'write' WHERE id = 'grant'");
    try expectRevokedAcp(&live, &env, "session/new");
    try testing.expectEqual(RunState.running, (try getRun(fx.db, ctx.arena, id)).?.state);
    try fx.db.exec("UPDATE grants SET permission = 'write' WHERE id = 'grant'");
    try expectRevokedAcp(&live, &env, "permission");
    try fx.db.exec("UPDATE grants SET permission = 'write' WHERE id = 'grant'");
    try expectRevokedPartialWrite(&live, &env, fx.db);

    const token = try mcp_tokens.mint(&fx.app, id, &.{.report}, .none, 12);
    try fx.db.exec("CREATE TRIGGER reject_settle BEFORE UPDATE ON wakeups WHEN NEW.status = 'done' BEGIN SELECT RAISE(ABORT, 'fixture settlement failure'); END");
    try testing.expectError(error.Constraint, m.finalize(id, "codex", .completed, null));
    try expectWake(fx.db, "started", id, 10, null);
    try testing.expectEqual(RunState.running, (try getRun(fx.db, ctx.arena, id)).?.state);
    try testing.expect((try mcp_tokens.verify(&fx.app, ctx.arena, &token)) != null);
    try testing.expectEqual(@as(i64, 0), try countFixtureRows(fx.db, "SELECT count(*) FROM events WHERE kind = 'run'"));

    try fx.db.exec("DROP TRIGGER reject_settle");
    try m.finalize(id, "codex", .completed, null);
    const ended = (try getRun(fx.db, ctx.arena, id)).?;
    try testing.expectEqual(RunState.completed, ended.state);
    try testing.expect(ended.ended_at != null);
    try expectWake(fx.db, "done", id, 10, ended.ended_at);
    try testing.expect((try mcp_tokens.verify(&fx.app, ctx.arena, &token)) == null);
    try m.finalize(id, "codex", .failed, "duplicate");
    try expectWake(fx.db, "done", id, 10, ended.ended_at);
    try testing.expectEqual(@as(i64, 1), try countFixtureRows(fx.db, "SELECT count(*) FROM events WHERE kind = 'run'"));
    try testing.expectEqual(@as(i64, 1), try countFixtureRows(fx.db, "SELECT count(*) FROM wakeups WHERE json_extract(detail, '$.existing') AND json_extract(detail, '$.state') = 'completed'"));
}

test "manual wake claim attributes a terminal task and checks live grant access" {
    const testing = std.testing;
    const fx = try WakeFixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try fx.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('owner', 'owner', 'Owner', 1), ('home', 'home', 'Home', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('worker', 'home', 'agent', 'codex', 'worker', 'Worker', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, repo, created_at) VALUES ('project', 'owner', 'P', 'Project', '/source', 1);
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
        \\VALUES ('grant', 'project', 'home', 'read', 'human', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
        \\VALUES ('task', 'owner', 'project', 7, 'Work', 'cancelled', 1, 'human', 1, 1);
        \\INSERT INTO wakeups (id, member_id, reason, task_id, status, created_at)
        \\VALUES ('denied', 'worker', 'run_now', 'task', 'pending', 1),
        \\       ('wake', 'worker', 'run_now', 'task', 'pending', 2);
    );
    const id = "11111111-1111-7111-8111-111111111111";
    var ctx: Manager.InsertCtx = .{
        .run = .{ .id = id, .agent_id = "codex", .repo = "/source", .prompt = "unused" },
        .now_ms = 10,
        .arena = arena.allocator(),
        .wake_id = "denied",
        .proposed_owner = .{
            .ownerId = id,
            .canonicalSourceRepo = "/source",
            .sourceGitDir = "/source/.git",
            .checkoutPath = "/worktree/fresh",
            .privateGitDir = "/private/fresh",
            .objectFormat = .sha1,
            .baseOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            .storageMode = .@"linux-srt-v1",
        },
    };
    try testing.expectError(error.WakeUnavailable, fx.app.withLock(ctx, Manager.insertLocked));
    ctx.wake_scope = .{ .member_id = "worker", .project_id = "project" };
    try testing.expect((try fx.app.withLock(ctx, Manager.insertLocked)).wake_skipped);
    try testing.expect((try getRun(fx.db, ctx.arena, id)) == null);
    try testing.expect((try checkout_owners.forRun(fx.db, ctx.arena, id)) == null);
    try testing.expect(try codes.exists(
        fx.db,
        "SELECT 1 FROM wakeups WHERE id = 'denied' AND status = 'skipped' AND json_extract(detail, '$.reason') = 'no_access'",
        &.{},
    ));

    try fx.run("UPDATE grants SET permission = 'write'");
    ctx.wake_id = "wake";
    const inserted = try fx.app.withLock(ctx, Manager.insertLocked);
    try expectWake(fx.db, "started", id, 10, null);
    try testing.expectEqualStrings("task", inserted.work.?.task_id);
    const prompt = inserted.manual_prompt.?;
    try testing.expect(std.mem.startsWith(u8, prompt, "Manual wake (run_now) for P-7: Work\nTask ID: task\nStatus: cancelled\n"));
    try testing.expectEqualStrings(prompt, (try getRun(fx.db, ctx.arena, id)).?.prompt);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var m = Manager.init(&fx.app, .{}, &env);
    defer m.deinit();
    m.fresh_linux = .{
        .home = "/fixture",
        .source = "/source",
        .user_home = "/user",
        .agent_id = "codex",
        .agent_executable = "/fixture/agent",
        .srt = "/fixture/srt",
        .git = undefined,
        .mcp_stdio = "/fixture/mcp",
        .assignment = ctx.wake_scope,
    };
    var live: Live = .{
        .arena = undefined,
        .manager = &m,
        .id = id,
        .agent = "codex",
        .input = .{ .wake_id = "wake", .spec = undefined, .repo = "/source", .prompt = prompt, .task_id = "task", .member_id = "worker", .project_id = "project", .org_id = "home" },
    };
    try validateGuardedRun(&live, fx.db);
    try fx.run("DELETE FROM grants WHERE id = 'grant'");
    try testing.expectError(error.WakeNoAccess, spawnWake(&live, .{ .argv = &.{"/bin/false"} }));
    try testing.expect(!approvalAllowed(&live, fx.db));
}

test "fresh run listener stays owned across shutdown before and after the ACP survivor handoff" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const Lane = struct {
        reached: Io.Event = .unset,
        release: Io.Event = .unset,
        pid: std.posix.pid_t = 0,

        fn from(live: *Live) *@This() {
            return @ptrCast(@alignCast(live.manager.links.ctx.?));
        }

        fn started(ctx: *anyopaque, pid: std.posix.pid_t) !void {
            try hookSpawn(ctx, pid);
            from(liveOf(ctx)).pid = pid;
            return error.FixtureStop;
        }

        fn terminating(ctx: *anyopaque) void {
            hookTerminating(ctx);
            const lane = from(liveOf(ctx));
            lane.reached.set(io);
            lane.release.waitUncancelable(io);
        }

        fn ignore(_: ?*anyopaque, _: []const u8) void {}

        fn execute(live: *Live, callbacks: RunCallbacks, env: *const std.process.Environ.Map) void {
            defer destroyLive(live);
            var owned: ?RunCallbacks = callbacks;
            defer _ = RunCallbacks.stop(&owned);
            const m = live.manager;
            const spec: types.Spec = .{ .id = "codex", .argv = &.{ "/bin/sleep", "30" } };
            finishLane(live, &owned, acp.execute(m.gpa, m.io, .{
                .run_id = live.id,
                .cwd = "/",
                .prompt = "fixture",
                .model = null,
                .spec = spec,
                .argv = spec.argv,
                .env = env,
                .idle_timeout_ms = 1000,
                .inject_terminate_failures = 3,
            }, &.{
                .ctx = live,
                .emit = hookEmit,
                .decide = hookDecide,
                .on_quota = hookQuota,
                .on_progress = hookProgress,
                .on_spawn = started,
                .on_terminating = terminating,
                .log_error = hookLog,
            }, &live.abort));
        }
    };
    const fixture = try @import("../auth/fixture.zig").Fixture.create(gpa, io);
    defer fixture.destroy();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var lane: Lane = .{};
    var manager = Manager.init(&fixture.app, .{ .ctx = &lane, .report_error = Lane.ignore }, &env);
    defer manager.deinit();
    const id = "surviving-callback-fixture";
    try insertRun(fixture.db, .{ .id = id, .agent_id = "codex", .repo = "/fixture", .prompt = "fixture" }, 1);
    try fixture.db.exec(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('member', 'org', 'agent', 'codex', 'member', 'Member', 'member', 1);
        \\INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at)
        \\VALUES ('wake', 'member', 'assignment', 'started', 'surviving-callback-fixture', 1, 2);
    );
    const live = try gpa.create(Live);
    live.* = .{
        .arena = .init(gpa),
        .manager = &manager,
        .id = id,
        .agent = "codex",
        .input = .{ .fresh_linux = true, .wake_id = "wake", .spec = undefined, .repo = "/fixture", .prompt = "fixture" },
        .fresh = .{ .context = undefined },
    };
    var handed_off = false;
    defer if (!handed_off) freeLive(live);
    const callbacks = try RunCallbacks.start(live, live.arena.allocator(), "/fixture");
    defer if (!handed_off) callbacks.listener.deinit();
    try manager.live.put(gpa, id, live);
    try manager.tasks.concurrent(io, Lane.execute, .{ live, callbacks, &env });
    handed_off = true;
    defer {
        lane.release.set(io);
        manager.waitIdle() catch {};
        manager.shutdown(0) catch manager.shutdown(0) catch {};
    }

    const deadline = Io.Clock.awake.now(io);
    while (!lane.reached.isSet()) {
        try testing.expect(deadline.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 1000);
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    const address = callbacks.listener.bound.socket.address;
    try testing.expectError(error.RunStillRegistered, manager.shutdown(0));
    try testing.expectEqual(@as(usize, 1), manager.liveCount());
    try testing.expectError(error.AddressInUse, address.listen(io, .{}));
    try testing.expect(process_mod.groupExists(lane.pid));

    lane.release.set(io);
    try manager.waitIdle();
    try testing.expectError(error.AgentSurvived, manager.shutdown(0));
    try testing.expectEqual(@as(usize, 1), manager.survivors_after_shutdown);
    try testing.expectError(error.AddressInUse, address.listen(io, .{}));
    try testing.expect(!callbacks.listener.serving.load(.acquire));
    try testing.expect((try mcp_tokens.verify(&fixture.app, live.arena.allocator(), &callbacks.token)) == null);
    try testing.expectEqual(@as(i64, 0), try countFixtureRows(fixture.db, "SELECT count(*) FROM run_tokens"));
    try testing.expectError(error.AgentSurvived, manager.finalize(id, "codex", .failed, "fixture"));
    try testing.expectEqual(@as(i64, 1), try countFixtureRows(fixture.db, "SELECT count(*) FROM runs WHERE ended_at IS NULL"));
    try expectWake(fixture.db, "started", id, 2, null);
    try manager.shutdown(0);
    try testing.expectEqual(@as(usize, 0), manager.liveCount());
    try testing.expect(!process_mod.groupExists(lane.pid));
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
    const ended_at = try countFixtureRows(fixture.db, "SELECT ended_at FROM runs WHERE state = 'failed'");
    try expectWake(fixture.db, "failed", id, 2, ended_at);
}
