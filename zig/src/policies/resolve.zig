const std = @import("std");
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

fn teamOfMember(db: sqlite.Db, arena: Allocator, member_id: []const u8) !?[]const u8 {
    const position = try codes.prepared(db, "SELECT team_id FROM positions WHERE member_id = ? AND team_id IS NOT NULL ORDER BY created_at, id LIMIT 1", &.{.{ .text = member_id }});
    defer position.finalize();
    if (try position.step()) return try position.textAlloc(arena, 0);

    const membership = try codes.prepared(db, "SELECT team_id FROM team_members WHERE member_id = ? ORDER BY team_id LIMIT 1", &.{.{ .text = member_id }});
    defer membership.finalize();
    if (try membership.step()) return try membership.textAlloc(arena, 0);
    return null;
}

pub fn maxRunsPerHour(db: sqlite.Db, arena: Allocator, member_id: []const u8) !i64 {
    const member = try orgs.memberById(db, arena, member_id) orelse return error.NotFound;
    var cap: i64 = 20;
    if (try policyValue(db, arena, "harness", "")) |value| cap = value;
    if (try policyValue(db, arena, "org", member.orgId)) |value| cap = value;
    if (try teamOfMember(db, arena, member_id)) |team_id| {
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
