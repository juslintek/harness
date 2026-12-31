//! Tests of the orchestrator in check.zig against an in-memory database, a stub Ollaya and a real
//! L1 scope in a temporary directory. A human is a second thread that decides the pending row.
const std = @import("std");
const Fixture = @import("../auth/fixture.zig").Fixture;
const State = @import("../app.zig").State;
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const policies = @import("../policies/resolve.zig");
const approvals = @import("approvals.zig");
const check = @import("check.zig");
const client_mod = @import("../laya/client.zig");
const stub_mod = @import("laya_stub.zig");
const types = @import("../runtimes/types.zig");

const testing = std.testing;
const io = testing.io;

const benign = "{\"model\":\"laya:en\",\"state_truncated\":false,\"answers\":{\"destructive\":{\"type\":\"noul\",\"noul\":0.1}," ++
    "\"exfiltration\":{\"type\":\"noul\",\"noul\":0.1},\"out_of_scope\":{\"type\":\"noul\",\"noul\":0.1}," ++
    "\"risk\":{\"type\":\"score\",\"probabilities\":{\"0\":0.8,\"1\":0.15,\"2\":0.05}}}}";
const destructive = "{\"model\":\"laya:en\",\"state_truncated\":false,\"answers\":{\"destructive\":{\"type\":\"noul\",\"noul\":0.99}," ++
    "\"exfiltration\":{\"type\":\"noul\",\"noul\":0.1},\"out_of_scope\":{\"type\":\"noul\",\"noul\":0.1}," ++
    "\"risk\":{\"type\":\"score\",\"probabilities\":{\"0\":0.8,\"1\":0.15,\"2\":0.05}}}}";

const Rig = struct {
    fx: *Fixture,
    tmp: testing.TmpDir,
    root: []u8,
    home: []u8,
    stub: *stub_mod.Stub,
    client: client_mod.Client,
    url: [64]u8 = undefined,

    fn create(replies: []const stub_mod.Reply) !*Rig {
        const self = try testing.allocator.create(Rig);
        errdefer testing.allocator.destroy(self);
        self.fx = try Fixture.create(testing.allocator, io);
        errdefer self.fx.destroy();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io, "root");
        try self.tmp.dir.createDirPath(io, "home");
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = buf[0..try self.tmp.dir.realPath(io, &buf)];
        self.root = try std.fmt.allocPrint(testing.allocator, "{s}/root", .{base});
        errdefer testing.allocator.free(self.root);
        self.home = try std.fmt.allocPrint(testing.allocator, "{s}/home", .{base});
        errdefer testing.allocator.free(self.home);
        self.stub = try stub_mod.Stub.start(replies);
        errdefer self.stub.stop();
        self.client = client_mod.Client.init(testing.allocator, io, self.stub.url(&self.url));
        return self;
    }

    fn destroy(self: *Rig) void {
        self.stub.stop();
        testing.allocator.free(self.root);
        testing.allocator.free(self.home);
        self.tmp.cleanup();
        self.fx.destroy();
        testing.allocator.destroy(self);
    }

    fn run(self: *Rig) check.Run {
        return .{ .id = "run1", .prompt = "Add retry logic", .scope = .{ .root = self.root, .home = self.home, .default_branch = "main" } };
    }

    fn count(self: *Rig, sql: [:0]const u8) !i64 {
        return self.fx.app.withLock(sql, countLocked);
    }

    /// The first approval row's column, or null when there is none.
    fn firstApproval(self: *Rig, a: std.mem.Allocator, column: []const u8) !?[]const u8 {
        return self.fx.app.withLock(ColumnArgs{ .a = a, .column = column }, columnLocked);
    }

    /// A human deciding: the connection is shared with the waiting thread, so under the lock.
    fn decide(self: *Rig, id: []const u8, decision: approvals.Decision) !bool {
        return self.fx.app.withLock(DecideArgs{ .id = id, .decision = decision, .now = ids.nowMs(io) }, decideLocked);
    }
};

fn dbOf(state: *State) !sqlite.Db {
    return .{ .handle = state.db orelse return error.NoDatabase };
}

fn countLocked(sql: [:0]const u8, state: *State) !i64 {
    const stmt = try (try dbOf(state)).prepare(sql);
    defer stmt.finalize();
    _ = try stmt.step();
    return stmt.int(0);
}

const ColumnArgs = struct { a: std.mem.Allocator, column: []const u8 };

fn columnLocked(args: ColumnArgs, state: *State) !?[]const u8 {
    const sql = try std.fmt.allocPrint(args.a, "SELECT {s} FROM approvals LIMIT 1", .{args.column});
    const stmt = try (try dbOf(state)).prepare(sql);
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return try stmt.textAlloc(args.a, 0);
}

const DecideArgs = struct { id: []const u8, decision: approvals.Decision, now: i64 };

fn decideLocked(args: DecideArgs, state: *State) !bool {
    return approvals.decide(try dbOf(state), args.id, args.decision, "user:test", args.now);
}

/// One `checkAction` running on its own thread, so the test can play the human.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    rig: *Rig,
    ask: types.Ask,
    opts: check.Options,
    out: ?check.Error!check.Outcome = null,
    group: std.Io.Group = .init,

    fn start(rig: *Rig, ask: types.Ask, opts: check.Options) !*Job {
        const job = try testing.allocator.create(Job);
        job.* = .{ .arena = .init(testing.allocator), .rig = rig, .ask = ask, .opts = opts };
        errdefer job.destroy();
        try job.group.concurrent(io, work, .{job});
        return job;
    }

    fn work(job: *Job) void {
        job.out = check.checkAction(job.arena.allocator(), &job.rig.fx.app, &job.rig.client, job.rig.run(), job.ask, job.opts);
    }

    fn finish(job: *Job) check.Error!check.Outcome {
        job.group.await(io) catch {};
        return job.out.?;
    }

    fn destroy(job: *Job) void {
        job.group.cancel(io);
        job.arena.deinit();
        testing.allocator.destroy(job);
    }
};

/// Waits until the approval row exists, then decides it as a human would.
fn decideWhenPending(rig: *Rig, decision: approvals.Decision) !void {
    for (0..200) |_| {
        const pending = try rig.count("SELECT count(*) FROM approvals WHERE status = 'pending'");
        if (pending == 1) break;
        try io.sleep(.fromMilliseconds(25), .awake);
    } else return error.NoApprovalAppeared;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const id = (try rig.firstApproval(arena.allocator(), "id")).?;
    try testing.expect(try rig.decide(id, decision));
}

fn expireRunLocked(run_id: []const u8, state: *State) !void {
    _ = try approvals.expireRun(try dbOf(state), run_id);
}

const mystery: types.Ask = .{ .kind = .other, .tool_name = "Mystery" };
const test_command: types.Ask = .{ .kind = .execute, .command = "bun test src/webhook.test.ts" };

test "guard check: admission rejects stale approvals and cancellation wakes a pending wait" {
    const Gate = struct {
        mutex: std.Io.Mutex = .init,
        abort: std.Io.Event = .unset,
        allow: bool = false,

        fn allowed(ctx: ?*anyopaque, _: sqlite.Db) bool {
            const gate: *@This() = @ptrCast(@alignCast(ctx.?));
            return gate.allow;
        }

        fn pending(ctx: ?*anyopaque, _: []const u8) void {
            const gate: *@This() = @ptrCast(@alignCast(ctx.?));
            gate.abort.set(io);
        }
    };
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var gate: Gate = .{};
    const options: check.Options = .{
        .ctx = &gate,
        .on_pending = Gate.pending,
        .admission = .{ .mutex = &gate.mutex, .abort = &gate.abort, .allowed = Gate.allowed },
    };
    try testing.expectError(error.Canceled, check.checkAction(a, &rig.fx.app, &rig.client, rig.run(), mystery, options));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM approvals"));
    gate.allow = true;
    try testing.expectError(error.Canceled, check.checkAction(a, &rig.fx.app, &rig.client, rig.run(), mystery, options));
    try testing.expectEqual(@as(i64, 1), try rig.count("SELECT count(*) FROM approvals WHERE status = 'pending'"));
}

test "guard check: a cancelled decision at admission cannot create an approval" {
    const Gate = struct {
        entered: std.Io.Event = .unset,
        cancelled: std.Io.Event = .unset,

        fn allowed(ctx: ?*anyopaque, _: sqlite.Db) bool {
            const gate: *@This() = @ptrCast(@alignCast(ctx.?));
            gate.entered.set(io);
            gate.cancelled.wait(io) catch io.recancel();
            return true;
        }
    };
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    var gate: Gate = .{};
    var mutex: std.Io.Mutex = .init;
    var abort: std.Io.Event = .unset;
    const job = try Job.start(rig, mystery, .{
        .ctx = &gate,
        .admission = .{ .mutex = &mutex, .abort = &abort, .allowed = Gate.allowed },
    });
    defer job.destroy();
    try gate.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    job.group.cancel(io);
    try testing.expectError(error.Canceled, job.out.?);
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM approvals"));
}

const member_run =
    \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org1', 'org1', 'Org 1', 1);
    \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
    \\VALUES ('member1', 'org1', 'agent', 'a', 'a', 'A', 'member', 1);
    \\INSERT INTO runs (id, member_id, agent_id, repo, prompt, state, created_at)
    \\VALUES ('run1', 'member1', 'a', '/repo', 'p', 'running', 1);
;
const strict_org =
    \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
    \\VALUES ('org-policy', 'org', 'org1', 'autonomy', '"strict"', 'test', 1);
;

test "guard check: strict autonomy preserves an L1 deny and reaches neither Laya nor a human" {
    const rig = try Rig.create(&.{.{ .body = benign }});
    defer rig.destroy();
    try rig.fx.run(member_run ++ strict_org);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try check.checkAction(arena.allocator(), &rig.fx.app, &rig.client, rig.run(), .{ .kind = .execute, .command = "rm -rf /" }, .{});
    try testing.expectEqual(types.Verdict.deny, out.verdict);
    try testing.expectEqual(check.Layer.L1, out.layer);
    try testing.expect(out.approval_id == null);
    try testing.expectEqual(@as(u32, 0), rig.stub.hits.load(.monotonic));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM approvals"));
    try testing.expectEqual(@as(i64, 1), try rig.count("SELECT count(*) FROM events WHERE kind = 'guard' AND guard_layer = 'L1' AND guard_verdict = 'deny' AND run_id = 'run1'"));
}

test "guard check: strict autonomy preserves an L1 allow of a read" {
    const rig = try Rig.create(&.{.{ .body = benign }});
    defer rig.destroy();
    try rig.fx.run(member_run ++ strict_org);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/a.txt", .{rig.root});
    const out = try check.checkAction(a, &rig.fx.app, &rig.client, rig.run(), .{ .kind = .read, .paths = &.{path} }, .{});
    try testing.expectEqual(types.Verdict.allow, out.verdict);
    try testing.expectEqual(check.Layer.L1, out.layer);
    try testing.expectEqual(@as(u32, 0), rig.stub.hits.load(.monotonic));
}

test "guard check: a command L1 allows goes to Laya, and a calm answer lets it run" {
    const rig = try Rig.create(&.{.{ .body = benign }});
    defer rig.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try check.checkAction(arena.allocator(), &rig.fx.app, &rig.client, rig.run(), test_command, .{});
    try testing.expectEqual(types.Verdict.allow, out.verdict);
    try testing.expectEqual(check.Layer.L2, out.layer);
    try testing.expectEqual(@as(u32, 1), rig.stub.hits.load(.monotonic));
    try testing.expectEqual(@as(i64, 2), try rig.count("SELECT count(*) FROM events WHERE kind = 'guard' AND run_id = 'run1'"));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM approvals"));
}

test "guard check: strict autonomy asks for allowed edits and shell writes before Laya" {
    const rig = try Rig.create(&.{.{ .body = benign }});
    defer rig.destroy();
    try rig.fx.run(member_run ++ strict_org ++
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
        \\VALUES ('agent-policy', 'agent', 'member1', 'autonomy', '"full"', 'test', 1);
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/a.txt", .{rig.root});

    for ([_]types.Ask{ .{ .kind = .edit, .paths = &.{path} }, test_command }) |ask| {
        const out = try check.checkAction(a, &rig.fx.app, &rig.client, rig.run(), ask, .{ .approval_timeout_ms = 1 });
        try testing.expectEqual(types.Verdict.deny, out.verdict);
        try testing.expectEqual(check.Layer.L3, out.layer);
        try testing.expectEqualStrings("autonomy.strict", out.rule.?);
    }
    try testing.expectEqual(@as(u32, 0), rig.stub.hits.load(.monotonic));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM events WHERE guard_layer = 'L2'"));
    try testing.expectEqual(@as(i64, 2), try rig.count(
        \\SELECT count(*) FROM events WHERE guard_layer = 'L1' AND guard_verdict = 'ask'
        \\AND guard_rule = 'autonomy.strict'
    ));
    try testing.expectEqual(@as(i64, 2), try rig.count(
        \\SELECT count(DISTINCT json_extract(l1, '$.category')) FROM approvals
        \\WHERE l2 IS NULL AND json_extract(l1, '$.verdict') = 'ask'
        \\AND json_extract(l1, '$.category') IN ('edit', 'shell')
        \\AND json_extract(l1, '$.reason') = 'autonomy strict (org)'
    ));
}

test "guard check: autonomy prefers the same-org task team and keeps the first strict layer" {
    const fx = try Fixture.create(testing.allocator, io);
    defer fx.destroy();
    try fx.run(member_run ++
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org2', 'org2', 'Org 2', 1);
        \\INSERT INTO teams (id, org_id, name, created_at)
        \\VALUES ('task-team', 'org1', 'Task', 1), ('member-team', 'org1', 'Member', 1), ('other-team', 'org2', 'Other', 1);
        \\INSERT INTO positions (id, org_id, team_id, title, member_id, created_at)
        \\VALUES ('position', 'org1', 'member-team', 'Member', 'member1', 1);
        \\INSERT INTO projects (id, org_id, team_id, key, name, created_at)
        \\VALUES ('project1', 'org1', 'task-team', 'PROJ', 'Project', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
        \\VALUES ('task1', 'org1', 'project1', 1, 'Task', 'todo', 1, 'test', 1, 1);
        \\UPDATE runs SET task_id = 'task1' WHERE id = 'run1';
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
        \\('harness-policy', 'harness', '', 'autonomy', '"full"', 'test', 1),
        \\('org-policy', 'org', 'org1', 'autonomy', '"supervised"', 'test', 1),
        \\('member-team-policy', 'team', 'member-team', 'autonomy', '"strict"', 'test', 1),
        \\('other-team-policy', 'team', 'other-team', 'autonomy', '"supervised"', 'test', 1),
        \\('task-team-policy', 'team', 'task-team', 'autonomy', '"supervised"', 'test', 1),
        \\('agent-policy', 'agent', 'member1', 'autonomy', '"full"', 'test', 1),
        \\('task-policy', 'task', 'task1', 'autonomy', '"strict"', 'test', 1);
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("task", (try policies.strictAutonomyLayerForRun(fx.db, a, "run1")).?);
    try fx.run("UPDATE policies SET value = '\"strict\"' WHERE id = 'agent-policy'");
    try testing.expectEqualStrings("agent", (try policies.strictAutonomyLayerForRun(fx.db, a, "run1")).?);
    try fx.run("UPDATE policies SET value = '\"strict\"' WHERE id = 'task-team-policy'");
    try testing.expectEqualStrings("team", (try policies.strictAutonomyLayerForRun(fx.db, a, "run1")).?);
    try fx.run("UPDATE policies SET value = '\"strict\"' WHERE id = 'harness-policy'");
    try testing.expectEqualStrings("harness", (try policies.strictAutonomyLayerForRun(fx.db, a, "run1")).?);
    try fx.run(
        \\DELETE FROM policies WHERE layer = 'harness';
        \\UPDATE projects SET team_id = 'other-team' WHERE id = 'project1';
    );
    try testing.expectEqualStrings("team", (try policies.strictAutonomyLayerForRun(fx.db, a, "run1")).?);
}

test "guard check: strict autonomy ignores a memberless run but rejects a missing linked member" {
    const rig = try Rig.create(&.{.{ .body = benign }});
    defer rig.destroy();
    try rig.fx.run(member_run ++
        \\UPDATE runs SET member_id = NULL WHERE id = 'run1';
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
        \\VALUES ('harness-policy', 'harness', '', 'autonomy', '"strict"', 'test', 1);
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const out = try check.checkAction(a, &rig.fx.app, &rig.client, rig.run(), test_command, .{});
    try testing.expectEqual(types.Verdict.allow, out.verdict);
    try testing.expectEqual(check.Layer.L2, out.layer);
    try rig.fx.run("UPDATE runs SET member_id = 'missing' WHERE id = 'run1'");
    try testing.expectError(error.MissingRunMember, check.checkAction(a, &rig.fx.app, &rig.client, rig.run(), test_command, .{}));
    try testing.expectEqual(@as(u32, 1), rig.stub.hits.load(.monotonic));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM approvals"));
}

test "guard check: a corrupt autonomy row fails closed alone and alongside a valid strict policy" {
    const rig = try Rig.create(&.{.{ .body = benign }});
    defer rig.destroy();
    try rig.fx.run(member_run ++
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
        \\VALUES ('org-policy', 'org', 'org1', 'autonomy', '"unknown"', 'test', 1);
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.CorruptPolicy, check.checkAction(arena.allocator(), &rig.fx.app, &rig.client, rig.run(), test_command, .{}));
    try rig.fx.run(
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
        \\VALUES ('harness-policy', 'harness', '', 'autonomy', '"strict"', 'test', 1);
    );
    try testing.expectError(error.CorruptPolicy, check.checkAction(arena.allocator(), &rig.fx.app, &rig.client, rig.run(), test_command, .{}));
    try testing.expectEqual(@as(u32, 0), rig.stub.hits.load(.monotonic));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM events WHERE kind = 'guard'"));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM approvals"));
}

test "guard check: an L2 ask opens an approval with the L2 verdict and waits for approve" {
    const rig = try Rig.create(&.{.{ .body = destructive }});
    defer rig.destroy();
    const job = try Job.start(rig, test_command, .{});
    defer job.destroy();
    try decideWhenPending(rig, .approve);
    const out = try job.finish();
    try testing.expectEqual(types.Verdict.allow, out.verdict);
    try testing.expectEqual(check.Layer.L3, out.layer);
    try testing.expectEqualStrings("approved", out.reason);
    try testing.expect(out.approval_id != null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const l2 = (try rig.firstApproval(arena.allocator(), "l2")).?;
    try testing.expect(std.mem.find(u8, l2, "\"source\":\"laya\"") != null);
    try testing.expectEqual(@as(i64, 3), try rig.count("SELECT count(*) FROM events WHERE kind = 'guard' AND run_id = 'run1'"));
    try testing.expectEqual(@as(i64, 1), try rig.count("SELECT count(*) FROM events WHERE guard_layer = 'L3' AND guard_verdict = 'allow'"));
}

test "guard check: a denial is a deny" {
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    const job = try Job.start(rig, mystery, .{});
    defer job.destroy();
    try decideWhenPending(rig, .deny);
    const out = try job.finish();
    try testing.expectEqual(types.Verdict.deny, out.verdict);
    try testing.expectEqualStrings("denied", out.reason);
    try testing.expectEqualStrings("other.any", out.rule.?);
    try testing.expectEqual(@as(i64, 1), try rig.count("SELECT count(*) FROM events WHERE guard_layer = 'L3' AND guard_verdict = 'deny' AND guard_rule = 'other.any'"));
}

test "guard check: no decision before the expiry is a deny and the row expires" {
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    const job = try Job.start(rig, mystery, .{ .approval_timeout_ms = 150 });
    defer job.destroy();
    const out = try job.finish();
    try testing.expectEqual(types.Verdict.deny, out.verdict);
    try testing.expectEqualStrings("approval_timeout", out.reason);
    try testing.expectEqual(@as(i64, 1), try rig.count("SELECT count(*) FROM approvals WHERE status = 'expired'"));
}

test "guard check: a canceled wait leaves the row pending and the caller gets Canceled" {
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    const job = try Job.start(rig, mystery, .{});
    defer job.destroy();
    for (0..200) |_| {
        if (try rig.count("SELECT count(*) FROM approvals") == 1) break;
        try io.sleep(.fromMilliseconds(25), .awake);
    }
    job.group.cancel(io);
    try testing.expectError(error.Canceled, job.out.?);
    try testing.expectEqual(@as(i64, 1), try rig.count("SELECT count(*) FROM approvals WHERE status = 'pending'"));
    // The run ending expires it, as `Links.expire_approvals` does.
    try rig.fx.app.withLock(@as([]const u8, "run1"), expireRunLocked);
    try testing.expectEqual(@as(i64, 1), try rig.count("SELECT count(*) FROM approvals WHERE status = 'expired'"));
}

test "guard check: secrets are removed from the stored command, title and paths" {
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    const secret = "sk-ant-api03-abcdefghijklmnopqrstuvwx";
    const job = try Job.start(rig, .{
        .kind = .other,
        .command = "deploy --token=" ++ secret,
        .paths = &.{"/tmp/" ++ secret},
        .tool_name = "Mystery",
        .title = "use " ++ secret,
    }, .{ .approval_timeout_ms = 150 });
    defer job.destroy();
    _ = try job.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stored = (try rig.firstApproval(arena.allocator(), "action")).?;
    try testing.expect(std.mem.find(u8, stored, "abcdefghijklmnop") == null);
    try testing.expect(std.mem.find(u8, stored, "[REDACTED") != null);
    try testing.expect(std.mem.startsWith(u8, stored, "{\"kind\":\"other\",\"command\":"));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM events WHERE command LIKE '%abcdefghijklmnop%'"));
}

test "guard check: bytes that are not UTF-8 are stored as text, never as an array of numbers" {
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    const job = try Job.start(rig, .{
        .kind = .other,
        .command = "run \xff\xfe now",
        .paths = &.{"/tmp/\xc3"},
        .tool_name = "Mystery",
        .title = "t\x80",
    }, .{ .approval_timeout_ms = 100 });
    defer job.destroy();
    _ = try job.finish();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stored = (try rig.firstApproval(a, "action")).?;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, stored, .{});
    try testing.expectEqualStrings("run \u{fffd}\u{fffd} now", parsed.object.get("command").?.string);
    try testing.expectEqualStrings("/tmp/\u{fffd}", parsed.object.get("paths").?.array.items[0].string);
    try testing.expectEqualStrings("t\u{fffd}", parsed.object.get("title").?.string);
}

const Pending = struct {
    var seen: [36]u8 = undefined;
    var count: usize = 0;
    fn on(_: ?*anyopaque, id: []const u8) void {
        @memcpy(&seen, id);
        count += 1;
    }
};

test "guard check: the pending callback gets the id of the approval row" {
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    Pending.count = 0;
    const job = try Job.start(rig, mystery, .{ .approval_timeout_ms = 100, .on_pending = Pending.on });
    defer job.destroy();
    const out = try job.finish();
    try testing.expectEqual(@as(usize, 1), Pending.count);
    try testing.expectEqualStrings(out.approval_id.?, &Pending.seen);
}

test "guard check: a failed pending log rolls back creation before notifying anyone" {
    const Record = struct {
        fn fail(_: ?*anyopaque, db: sqlite.Db, _: []const u8) !void {
            try db.exec("INSERT INTO instance_flags (key, value) VALUES ('approval-test', 'audit')");
            return error.TestPendingLogFailure;
        }
    };
    const rig = try Rig.create(&.{});
    defer rig.destroy();
    Pending.count = 0;
    const job = try Job.start(rig, mystery, .{ .record_pending = Record.fail, .on_pending = Pending.on });
    defer job.destroy();
    try testing.expectError(error.ApprovalLogFailed, job.finish());
    try testing.expectEqual(@as(usize, 0), Pending.count);
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM approvals"));
    try testing.expectEqual(@as(i64, 0), try rig.count("SELECT count(*) FROM instance_flags WHERE key = 'approval-test'"));
}
