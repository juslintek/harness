const std = @import("std");
const codes = @import("../auth/codes.zig");
const ids = @import("../ids.zig");
const manager = @import("../runtimes/manager.zig");
const types = @import("../runtimes/types.zig");
const sqlite = @import("../db/sqlite.zig");
const admission = @import("admission.zig");

pub const Config = struct {
    scope: manager.WakeAssignment,
    source: []const u8,
    spec: types.Spec,
};

const Candidate = struct { id: []const u8, prompt: []const u8, model: ?[]const u8 };
const Query = struct { arena: std.mem.Allocator, config: Config, now: i64 };
const Selection = struct { candidate: ?Candidate, denied: []const []const u8 };
const Retirement = struct { query: Query, denied: []const []const u8 };

fn next(app: *@import("../app.zig").App, args: Query) !?Candidate {
    const selection = try codes.run(app, args, scan);
    if (selection.denied.len != 0) {
        try codes.runTx(app, Retirement{ .query = args, .denied = selection.denied }, retireDenied);
    }
    return selection.candidate;
}

fn scan(db: sqlite.Db, args: Query) anyerror!Selection {
    var denied: std.ArrayList([]const u8) = .empty;
    const candidate = try selectNext(db, args, &denied);
    return .{ .candidate = candidate, .denied = denied.items };
}

fn retireDenied(db: sqlite.Db, args: Retirement) !void {
    const query = args.query;
    for (args.denied) |id| {
        _ = admission.pending(db, query.arena, id, query.config.source, query.config.spec.id, query.now, query.config.scope) catch |err| switch (err) {
            error.WakeUnavailable => continue,
            error.WakeNoAccess => {
                try admission.skipPendingManual(db, id, query.now);
                continue;
            },
            else => return err,
        };
    }
}

fn selectNext(db: sqlite.Db, args: Query, denied: *std.ArrayList([]const u8)) !?Candidate {
    const config = args.config;
    const stmt = try codes.prepared(db,
        \\SELECT w.id, t.number, t.title, t.description, m.model
        \\FROM wakeups w JOIN tasks t ON t.id = w.task_id
        \\JOIN members m ON m.id = w.member_id
        \\WHERE w.status = 'pending' AND w.run_id IS NULL AND w.member_id = ?1
        \\  AND ((w.reason = 'assignment' AND w.assignment_current = 1) OR w.reason = 'run_now')
        \\  AND t.project_id = ?2 AND (w.not_before IS NULL OR w.not_before <= ?3)
        \\  AND NOT EXISTS (SELECT 1 FROM runs r WHERE r.repo = ?4 AND r.ended_at IS NULL)
        \\  AND NOT EXISTS (
        \\    SELECT 1 FROM wakeups x JOIN tasks other ON other.id = x.task_id
        \\    WHERE x.status = 'started' AND other.project_id = ?2
        \\  )
        \\ORDER BY w.created_at, w.id
    , &.{ .{ .text = config.scope.member_id }, .{ .text = config.scope.project_id }, .{ .int = args.now }, .{ .text = config.source } });
    defer stmt.finalize();
    while (try stmt.step()) {
        const id = try stmt.textAlloc(args.arena, 0) orelse return error.InvalidTaskWake;
        const work = admission.pending(db, args.arena, id, config.source, config.spec.id, args.now, config.scope) catch |err| switch (err) {
            error.WakeUnavailable => continue,
            error.WakeNoAccess => {
                try denied.append(args.arena, id);
                continue;
            },
            else => return err,
        };
        const prompt = if (work.manual) "" else try std.fmt.allocPrint(
            args.arena,
            "Assignment #{d} {s}\n\n{s}\n\nReview the read-only checkout and report the result.",
            .{ stmt.int(1), (try stmt.text(2)).?, (try stmt.text(3)).? },
        );
        return .{
            .id = id,
            .prompt = prompt,
            .model = try stmt.textAlloc(args.arena, 4),
        };
    }
    return null;
}

pub fn run(runs: *manager.Manager, config: Config) void {
    while (true) {
        runs.io.sleep(.fromMilliseconds(500), .awake) catch return;
        if (runs.liveCount() != 0) continue;
        launch(runs, config) catch |err| switch (err) {
            error.Canceled, error.ShuttingDown => return,
            error.WakeUnavailable, error.SourceBusy => {},
            else => std.log.warn("task wake could not launch: {t}", .{err}),
        };
    }
}

fn launch(runs: *manager.Manager, config: Config) !void {
    var scratch: std.heap.ArenaAllocator = .init(runs.gpa);
    defer scratch.deinit();
    const pending = try next(runs.app, .{ .arena = scratch.allocator(), .config = config, .now = ids.nowMs(runs.io) });
    const candidate = pending orelse return;
    _ = try runs.startRun(.{
        .wake_id = candidate.id,
        .fresh_linux = true,
        .spec = config.spec,
        .repo = config.source,
        .prompt = candidate.prompt,
        .model = candidate.model,
        .member_id = config.scope.member_id,
        .project_id = config.scope.project_id,
    });
}

test "manual wake selection respects the scoped task and retires revoked access" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('owner', 'owner', 'Owner', 1), ('home', 'home', 'Home', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('worker', 'home', 'agent', 'codex', 'worker', 'Worker', 'member', 1),
        \\       ('assignee', 'owner', 'agent', 'codex', 'assignee', 'Assignee', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, repo, created_at) VALUES ('project', 'owner', 'P', 'Project', '/source', 1);
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
        \\VALUES ('grant', 'project', 'home', 'write', 'human', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, created_by, created_at, updated_at)
        \\VALUES ('task', 'owner', 'project', 1, 'Work', 'done', 1, 'assignee', 'human', 1, 1);
        \\INSERT INTO wakeups (id, member_id, reason, task_id, status, created_at)
        \\VALUES ('unbound', 'worker', 'run_now', NULL, 'pending', 1),
        \\       ('assignment', 'worker', 'assignment', 'task', 'pending', 2),
        \\       ('manual', 'worker', 'run_now', 'task', 'pending', 3);
    );
    var query: Query = .{ .arena = arena, .config = .{
        .scope = .{ .member_id = "worker", .project_id = "outside" },
        .source = "/source",
        .spec = .{ .id = "codex", .argv = &.{} },
    }, .now = 4 };
    try testing.expect((try next(&fixture.app, query)) == null);
    query.config.scope.project_id = "project";
    try testing.expectEqualStrings("manual", (try next(&fixture.app, query)).?.id);
    try fixture.run("UPDATE grants SET permission = 'read'");
    const denied = try codes.run(&fixture.app, query, scan);
    try testing.expect(denied.candidate == null);
    try testing.expectEqual(@as(usize, 1), denied.denied.len);
    try fixture.run("UPDATE grants SET permission = 'write'");
    try codes.runTx(&fixture.app, Retirement{ .query = query, .denied = denied.denied }, retireDenied);
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM wakeups WHERE id = 'manual' AND status = 'pending' AND ended_at IS NULL", &.{}));
    try testing.expectEqualStrings("manual", (try next(&fixture.app, query)).?.id);
    try fixture.run("UPDATE grants SET permission = 'read'");
    try testing.expect((try next(&fixture.app, query)) == null);
    try testing.expect(try codes.exists(fixture.db,
        \\SELECT 1 FROM wakeups WHERE id = 'manual' AND status = 'skipped' AND run_id IS NULL
        \\  AND ended_at = 4 AND json_extract(detail, '$.reason') = 'no_access'
    , &.{}));
    try fixture.run("UPDATE grants SET permission = 'write'");
    try testing.expect((try next(&fixture.app, query)) == null);
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM wakeups WHERE id = 'unbound' AND status = 'pending'", &.{}));
}

test "wake dispatch idle scan needs no write transaction" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    try fixture.run("PRAGMA query_only = ON");
    try testing.expectError(error.Exec, fixture.db.begin());
    try testing.expect((try next(&fixture.app, .{
        .arena = scratch.allocator(),
        .config = .{
            .scope = .{ .member_id = "worker", .project_id = "project" },
            .source = "/source",
            .spec = .{ .id = "codex", .argv = &.{} },
        },
        .now = 4,
    })) == null);
    try testing.expect(!fixture.db.inTransaction());
}
