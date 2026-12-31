const std = @import("std");
const explain = @import("explain.zig");
const codes = @import("../auth/codes.zig");
const orgs = @import("../orgs/repo.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;

fn policyValue(db: sqlite.Db, arena: Allocator, layer: []const u8, target: []const u8) !?i64 {
    const stmt = try codes.prepared(db, "SELECT value FROM policies WHERE layer = ? AND target_id = ? AND key = 'heartbeat.maxRunsPerHour'", &.{ .{ .text = layer }, .{ .text = target } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const json = try stmt.textAlloc(arena, 0) orelse return error.CorruptPolicy;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.CorruptPolicy;
    const cap = switch (value) {
        .integer => |n| n,
        else => return error.CorruptPolicy,
    };
    if (cap < 1 or cap > 200) return error.CorruptPolicy;
    return cap;
}

pub fn teamOfMember(db: sqlite.Db, arena: Allocator, member_id: []const u8, org_id: []const u8) !?[]const u8 {
    const params = [_]codes.Param{ .{ .text = member_id }, .{ .text = org_id } };
    const position = try codes.prepared(db,
        \\SELECT p.team_id FROM positions p JOIN teams t ON t.id = p.team_id AND t.org_id = ?2
        \\WHERE p.member_id = ?1 AND p.org_id = ?2 ORDER BY p.created_at, p.id LIMIT 1
    , &params);
    defer position.finalize();
    if (try position.step()) return try position.textAlloc(arena, 0);

    const membership = try codes.prepared(db,
        \\SELECT m.team_id FROM team_members m JOIN teams t ON t.id = m.team_id AND t.org_id = ?2
        \\WHERE m.member_id = ?1 ORDER BY m.team_id LIMIT 1
    , &params);
    defer membership.finalize();
    return if (try membership.step()) try membership.textAlloc(arena, 0) else null;
}

pub fn teamOfTask(db: sqlite.Db, arena: Allocator, task_id: []const u8, org_id: []const u8) !?[]const u8 {
    const stmt = try codes.prepared(db,
        \\SELECT p.team_id FROM tasks t JOIN projects p ON p.id = t.project_id AND p.org_id = ?2
        \\JOIN teams team ON team.id = p.team_id AND team.org_id = ?2
        \\WHERE t.id = ?1 AND t.org_id = ?2
    , &.{ .{ .text = task_id }, .{ .text = org_id } });
    defer stmt.finalize();
    return if (try stmt.step()) try stmt.textAlloc(arena, 0) else null;
}

pub const AutonomyError = codes.Error || Allocator.Error || error{ CorruptPolicy, MissingRunMember };

pub fn strictAutonomyLayerForRun(db: sqlite.Db, arena: Allocator, run_id: []const u8) AutonomyError!?[]const u8 {
    const stmt = try codes.prepared(db,
        \\SELECT r.member_id, r.task_id, m.org_id
        \\FROM runs r LEFT JOIN members m ON m.id = r.member_id
        \\WHERE r.id = ?
    , &.{.{ .text = run_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;

    const member_id = try stmt.textAlloc(arena, 0) orelse return null;
    const task_id = try stmt.textAlloc(arena, 1);
    const org_id = try stmt.textAlloc(arena, 2) orelse return error.MissingRunMember;
    const task_team = if (task_id) |id| try teamOfTask(db, arena, id, org_id) else null;
    const team_id = task_team orelse try teamOfMember(db, arena, member_id, org_id);
    const policy = try explain.autonomy(db, arena, .{
        .org_id = org_id,
        .team_id = team_id,
        .member_id = member_id,
        .task_id = task_id,
    });
    return if (std.mem.eql(u8, policy.value.string, "strict")) policy.layer else null;
}

pub fn maxRunsPerHour(db: sqlite.Db, arena: Allocator, member_id: []const u8) !i64 {
    const member = try orgs.memberById(db, arena, member_id) orelse return error.NotFound;
    var cap: i64 = 20;
    if (try policyValue(db, arena, "harness", "")) |value| cap = value;
    if (try policyValue(db, arena, "org", member.orgId)) |value| cap = value;
    if (try teamOfMember(db, arena, member_id, member.orgId)) |team_id| {
        if (try policyValue(db, arena, "team", team_id)) |value| cap = value;
    }
    if (try policyValue(db, arena, "agent", member_id)) |value| cap = value;
    return cap;
}

test "heartbeat policy cap uses the last configured harness org team and agent row" {
    const fixture_mod = @import("../auth/fixture.zig");
    const testing = std.testing;
    const fixture = try fixture_mod.Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('owner', 'owner', 'Owner', 1), ('grantee', 'grantee', 'Grantee', 1);
        \\INSERT INTO teams (id, org_id, name, created_at) VALUES ('z_team', 'grantee', 'Z', 1), ('a_team', 'grantee', 'A', 1), ('fallback_team', 'grantee', 'Fallback', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES ('agent-a', 'grantee', 'agent', 'a', 'a', 'A', 'member', 1), ('agent-b', 'grantee', 'agent', 'b', 'b', 'B', 'member', 1);
        \\INSERT INTO positions (id, org_id, team_id, title, member_id, created_at) VALUES ('position-z', 'grantee', 'z_team', 'Z', 'agent-a', 1), ('position-a', 'grantee', 'a_team', 'A', 'agent-a', 2);
        \\INSERT INTO team_members (team_id, member_id) VALUES ('fallback_team', 'agent-a'), ('z_team', 'agent-b'), ('a_team', 'agent-b');
        \\INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
        \\('task-cap', 'task', 'task-a', 'heartbeat.maxRunsPerHour', '1', 'owner', 1),
        \\('harness-cap', 'harness', '', 'heartbeat.maxRunsPerHour', '11', 'owner', 1),
        \\('org-cap', 'org', 'grantee', 'heartbeat.maxRunsPerHour', '13', 'owner', 1),
        \\('z-team-cap', 'team', 'z_team', 'heartbeat.maxRunsPerHour', '18', 'owner', 1),
        \\('a-team-cap', 'team', 'a_team', 'heartbeat.maxRunsPerHour', '15', 'owner', 1),
        \\('fallback-cap', 'team', 'fallback_team', 'heartbeat.maxRunsPerHour', '19', 'owner', 1),
        \\('agent-cap', 'agent', 'agent-a', 'heartbeat.maxRunsPerHour', '17', 'owner', 1);
    );

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try fixture.run("DELETE FROM policies WHERE layer <> 'task'");
    try testing.expectEqual(@as(i64, 20), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES ('harness-cap', 'harness', '', 'heartbeat.maxRunsPerHour', '11', 'owner', 1), ('org-cap', 'org', 'grantee', 'heartbeat.maxRunsPerHour', '13', 'owner', 1), ('z-team-cap', 'team', 'z_team', 'heartbeat.maxRunsPerHour', '18', 'owner', 1), ('a-team-cap', 'team', 'a_team', 'heartbeat.maxRunsPerHour', '15', 'owner', 1), ('fallback-cap', 'team', 'fallback_team', 'heartbeat.maxRunsPerHour', '19', 'owner', 1), ('agent-cap', 'agent', 'agent-a', 'heartbeat.maxRunsPerHour', '17', 'owner', 1)");
    try testing.expectEqual(@as(i64, 17), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("DELETE FROM policies WHERE id = 'agent-cap'");
    try testing.expectEqual(@as(i64, 18), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("DELETE FROM policies WHERE layer = 'team'");
    try testing.expectEqual(@as(i64, 13), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("DELETE FROM policies WHERE layer = 'org'");
    try testing.expectEqual(@as(i64, 11), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("DELETE FROM policies WHERE layer = 'harness'");
    try testing.expectEqual(@as(i64, 20), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES ('z-team-cap', 'team', 'z_team', 'heartbeat.maxRunsPerHour', '18', 'owner', 1), ('a-team-cap', 'team', 'a_team', 'heartbeat.maxRunsPerHour', '15', 'owner', 1), ('fallback-cap', 'team', 'fallback_team', 'heartbeat.maxRunsPerHour', '19', 'owner', 1)");
    try testing.expectEqual(@as(i64, 18), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("DELETE FROM positions WHERE id = 'position-z'");
    try testing.expectEqual(@as(i64, 15), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try fixture.run("DELETE FROM positions WHERE id = 'position-a'");
    try testing.expectEqual(@as(i64, 19), try maxRunsPerHour(fixture.db, a, "agent-a"));
    try testing.expectEqual(@as(i64, 15), try maxRunsPerHour(fixture.db, a, "agent-b"));
}
