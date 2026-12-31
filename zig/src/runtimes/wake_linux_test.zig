const std = @import("std");
const builtin = @import("builtin");
const Fixture = @import("../auth/fixture.zig").Fixture;
const codes = @import("../auth/codes.zig");
const manager = @import("manager.zig");

test "wake Linux SRT admits, executes and settles one assignment end to end" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const raw = std.testing.environ.getPosix("HARNESS_WAKE_SRT_FIXTURE") orelse return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const config = try std.json.parseFromSliceLeaky(manager.FreshLinux, arena, raw, .{});
    const fixture = try Fixture.create(gpa, io);
    defer fixture.destroy();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('worker', 'org', 'agent', 'codex', 'worker', 'Worker', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project', 'org', 'P', 'Project', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, created_by, created_at, updated_at)
        \\VALUES ('task', 'org', 'project', 1, 'Work', 'todo', 1, 'worker', 'worker', 1, 1);
        \\INSERT INTO wakeups (id, member_id, reason, task_id, status, created_at)
        \\VALUES ('wake', 'worker', 'assignment', 'task', 'pending', 1);
    );
    const project = try codes.prepared(fixture.db, "UPDATE projects SET repo = ? WHERE id = 'project'", &.{.{ .text = config.source }});
    defer project.finalize();
    _ = try project.step();

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", config.user_home);
    try env.put("PATH", "/usr/bin");
    var runs = manager.Manager.init(&fixture.app, .{}, &env);
    defer runs.deinit();
    errdefer runs.shutdown(3000) catch {};
    runs.fresh_linux = config;
    const id = try runs.startRun(.{
        .wake_id = "wake",
        .fresh_linux = true,
        .spec = .{
            .id = config.agent_id,
            .argv = &.{config.agent_executable},
            .mode_option = .{ .config_id = "mode", .value = "workspace-write" },
        },
        .repo = config.source,
        .prompt = "read-only wake fixture",
    });
    try runs.waitIdle();
    try std.testing.expectEqual(@as(usize, 0), runs.liveCount());
    const run = (try manager.getRun(fixture.db, arena, &id)) orelse return error.MissingRun;
    if (run.reason) |reason| std.debug.print("wake fixture end reason: {s}\n", .{reason});
    try std.testing.expectEqual(.completed, run.state);
    try std.testing.expectEqualStrings("worker", run.member_id orelse return error.MissingMember);
    try std.testing.expect(try codes.exists(
        fixture.db,
        "SELECT 1 FROM runs WHERE id = ? AND pid > 0 AND pid_identity LIKE 'linux:%'",
        &.{.{ .text = &id }},
    ));
    try std.testing.expect(try codes.exists(
        fixture.db,
        "SELECT 1 FROM wakeups WHERE id = 'wake' AND run_id = ? AND status = 'done' AND started_at IS NOT NULL AND ended_at IS NOT NULL",
        &.{.{ .text = &id }},
    ));
    try std.testing.expect(!try codes.exists(
        fixture.db,
        "SELECT 1 FROM run_tokens WHERE run_id = ?",
        &.{.{ .text = &id }},
    ));
}
