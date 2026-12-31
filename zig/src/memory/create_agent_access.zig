const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const json = @import("../json.zig");
const tokens = @import("../mcp/tokens.zig");
const orgs = @import("../orgs/repo.zig");
const access = @import("create_access.zig");
const repo = @import("repo.zig");
const vault = @import("vault.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const root = "/memories";

pub const ResolveError = orgs.Error || error{
    TokenInvalid,
    ScopeMissing,
    TokenNoMember,
    AgentMissing,
    OrgMismatch,
    InvalidPath,
    FolderPath,
    Forbidden,
};

pub fn refusal(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.TokenInvalid => "run token is no longer valid",
        error.ScopeMissing => "token lacks memory scope",
        error.TokenNoMember => "token has no member",
        error.AgentMissing => "this token's member no longer exists",
        error.OrgMismatch => "token does not match the member's org",
        error.InvalidPath => "invalid path",
        error.FolderPath => "that path is a folder, not a note",
        error.Forbidden => "you are not allowed to do that here",
        else => null,
    };
}

fn currentMember(db: sqlite.Db, arena: Allocator, identity: tokens.Identity) ResolveError!orgs.MemberRow {
    if (!identity.hasScope("memory")) return error.ScopeMissing;
    const member_id = identity.member_id orelse return error.TokenNoMember;
    const org_id = identity.org_id orelse return error.TokenNoMember;
    const hash = identity.verified_hash orelse return error.TokenInvalid;
    if (identity.candidate_id != null) return error.TokenInvalid;
    const stmt = try codes.prepared(db,
        \\SELECT scopes FROM run_tokens
        \\WHERE hash = ? AND run_id = ? AND org_id = ? AND member_id = ? AND candidate_id IS NULL
    , &.{ .{ .text = &hash }, .{ .text = identity.run_id }, .{ .text = org_id }, .{ .text = member_id } });
    defer stmt.finalize();
    if (!try stmt.step()) return error.TokenInvalid;
    const scopes_text = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow;
    const scopes = std.json.parseFromSliceLeaky([]json.Str, arena, scopes_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptRow,
    };
    for (scopes) |scope| {
        if (eql(u8, scope.text, "memory")) break;
    } else return error.ScopeMissing;

    const member = try orgs.memberById(db, arena, member_id) orelse return error.AgentMissing;
    if (member.kind != .agent) return error.AgentMissing;
    if (!eql(u8, member.orgId, org_id)) return error.OrgMismatch;
    return member;
}

fn projectId(db: sqlite.Db, arena: Allocator, org_id: []const u8, key: []const u8) ResolveError![]const u8 {
    if (key.len == 0 or eql(u8, key, ".") or eql(u8, key, "..")) return error.InvalidPath;
    const stmt = try codes.prepared(db, "SELECT id FROM projects WHERE org_id = ? AND key = ?", &.{ .{ .text = org_id }, .{ .text = key } });
    defer stmt.finalize();
    if (!try stmt.step()) return error.InvalidPath;
    return (try stmt.textAlloc(arena, 0)) orelse error.CorruptRow;
}

pub fn resolve(db: sqlite.Db, arena: Allocator, identity: tokens.Identity, virtual_path: []const u8) ResolveError!access.Target {
    const member = try currentMember(db, arena, identity);
    if (eql(u8, virtual_path, root)) return error.FolderPath;
    if (!std.mem.startsWith(u8, virtual_path, root ++ "/") or std.mem.findAny(u8, virtual_path, "\\\x00") != null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, virtual_path[root.len + 1 ..], '/');
    const scope = std.meta.stringToEnum(repo.Scope, parts.next().?) orelse return error.InvalidPath;
    const project_id = if (scope == .project)
        try projectId(db, arena, member.orgId, parts.next() orelse return error.FolderPath)
    else
        null;
    if (parts.index == null or vault.validRelative(parts.rest(), .directory)) return error.FolderPath;
    const rel = parts.rest();
    if (!vault.validRelative(rel, .file)) return error.InvalidPath;
    if (scope == .global or !member.role.atLeast(.member)) return error.Forbidden;
    const disk = switch (scope) {
        .org => try std.fmt.allocPrint(arena, "orgs/{s}/org/{s}", .{ member.orgId, rel }),
        .agent => try std.fmt.allocPrint(arena, "orgs/{s}/agents/{s}/{s}", .{ member.orgId, member.id, rel }),
        .project => try std.fmt.allocPrint(arena, "orgs/{s}/projects/{s}/{s}", .{ member.orgId, project_id.?, rel }),
        .global => unreachable,
    };
    switch (vault.locate(disk) orelse return error.InvalidPath) {
        .org => |id| if (scope != .org or !eql(u8, id, member.orgId)) return error.InvalidPath,
        .agent => |owner| if (scope != .agent or !eql(u8, owner.org, member.orgId) or !eql(u8, owner.member, member.id)) return error.InvalidPath,
        .project => |owner| if (scope != .project or !eql(u8, owner.org, member.orgId) or !eql(u8, owner.project, project_id.?)) return error.InvalidPath,
        .global => return error.InvalidPath,
    }
    return .{
        .disk = disk,
        .scope = scope,
        .org_id = member.orgId,
        .project_id = project_id,
        .member_id = if (scope == .agent) member.id else null,
        .writer_handle = member.handle,
        .writer_member_id = member.id,
        .writer_org_id = member.orgId,
    };
}

const testing = std.testing;
const token_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const other_hash = "1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const identity_fixture: tokens.Identity = .{
    .run_id = "run-1",
    .scopes = &.{"memory"},
    .member_id = "member-1",
    .org_id = "org-1",
    .candidate_id = null,
    .verified_hash = token_hash.*,
};

fn fixtureDb() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec(@embedFile("migration_010"));
    try db.exec(@embedFile("migration_004"));
    try db.exec(
        \\ALTER TABLE run_tokens ADD COLUMN member_id TEXT;
        \\ALTER TABLE run_tokens ADD COLUMN org_id TEXT;
        \\ALTER TABLE run_tokens ADD COLUMN candidate_id TEXT;
        \\INSERT INTO orgs VALUES ('org-1', 'one', 'One', 0), ('org-2', 'two', 'Two', 0);
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, paused, created_at)
        \\VALUES ('member-1', 'org-1', 'agent', 'model-agent', 'agent-one', 'Agent', 'member', 1, 0);
        \\INSERT INTO projects (id, org_id, key, name, created_at)
        \\VALUES ('project-1', 'org-1', 'one-project', 'One Project', 0),
        \\       ('project-2', 'org-2', 'two-project', 'Two Project', 0);
        \\INSERT INTO grants VALUES ('mirror', 'project-2', 'org-1', 'write', 'user-1', 0);
        \\INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id)
        \\VALUES ('
    ++ token_hash ++ "', 'run-1', '[\"memory\"]', 0, 'member-1', 'org-1'),\n('" ++
        other_hash ++ "', 'run-1', '[\"memory\"]', 0, 'member-1', 'org-1')");
    return db;
}

test "agent create access accepts scoped notes for a paused member and rejects noncanonical targets" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target = try resolve(db, a, identity_fixture, "/memories/agent/sub/note.md");
    try testing.expectEqual(.agent, target.scope);
    try testing.expectEqualStrings("orgs/org-1/agents/member-1/sub/note.md", target.disk);
    try testing.expectEqualStrings("member-1", target.member_id.?);
    try testing.expectEqualStrings("agent-one", target.writer_handle);
    try testing.expectEqualStrings("member-1", target.writer_member_id);
    try testing.expectEqualStrings("org-1", target.writer_org_id);
    const org = try resolve(db, a, identity_fixture, "/memories/org/note.md");
    try testing.expectEqualStrings("orgs/org-1/org/note.md", org.disk);
    try testing.expectEqual(null, org.member_id);
    const project = try resolve(db, a, identity_fixture, "/memories/project/one-project/note.md");
    try testing.expectEqualStrings("orgs/org-1/projects/project-1/note.md", project.disk);
    try testing.expectEqualStrings("project-1", project.project_id.?);
    try testing.expectEqual(null, project.member_id);
    for ([_][]const u8{ "/memories", "/memories/agent", "/memories/project/one-project", "/memories/org/folder" }) |path| {
        try testing.expectError(error.FolderPath, resolve(db, a, identity_fixture, path));
    }
    for ([_][]const u8{
        "/memories/project/two-project/note.md", "/memories/project/project-1/note.md", "/memories/note.md",
        "/memories/agent/../org/note.md",        "/memories/agent/folder//note.md",     "/memories/org/note.md/",
    }) |path| try testing.expectError(error.InvalidPath, resolve(db, a, identity_fixture, path));
    try testing.expectError(error.Forbidden, resolve(db, a, identity_fixture, "/memories/global/note.md"));
    try db.exec("UPDATE projects SET org_id = 'org-2' WHERE id = 'project-1'");
    try testing.expectError(error.InvalidPath, resolve(db, a, identity_fixture, "/memories/project/one-project/note.md"));
}

test "agent create access checks the exact token and current member at every resolution" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "/memories/org/note.md";
    var identity = identity_fixture;
    identity.run_id = "another-run";
    try testing.expectError(error.TokenInvalid, resolve(db, a, identity, path));
    identity = identity_fixture;
    identity.verified_hash = null;
    try testing.expectError(error.TokenInvalid, resolve(db, a, identity, path));
    identity = identity_fixture;
    identity.member_id = null;
    try testing.expectError(error.TokenNoMember, resolve(db, a, identity, path));
    try db.exec("UPDATE run_tokens SET scopes = '[\"chat\"]' WHERE hash = '" ++ token_hash ++ "'");
    try testing.expectError(error.ScopeMissing, resolve(db, a, identity_fixture, path));
    try db.exec("DELETE FROM run_tokens WHERE hash = '" ++ token_hash ++ "'");
    try testing.expectError(error.TokenInvalid, resolve(db, a, identity_fixture, path));
    identity = identity_fixture;
    identity.verified_hash = other_hash.*;
    try db.exec("UPDATE members SET role = 'viewer' WHERE id = 'member-1'");
    try testing.expectError(error.Forbidden, resolve(db, a, identity, path));
    try db.exec("UPDATE members SET org_id = 'org-2' WHERE id = 'member-1'");
    try testing.expectError(error.OrgMismatch, resolve(db, a, identity, path));
    try db.exec("DELETE FROM members WHERE id = 'member-1'");
    try testing.expectError(error.AgentMissing, resolve(db, a, identity, path));
}
