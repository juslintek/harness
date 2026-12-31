const std = @import("std");
const codes = @import("../auth/codes.zig");
const policy = @import("../http/policy.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const sqlite = @import("../db/sqlite.zig");
const orgs = @import("../orgs/repo.zig");
const repo = @import("repo.zig");
const vault = @import("vault.zig");

const Allocator = std.mem.Allocator;
const CreateScope = enum { global, org, project };
pub const ParseError = error{ InvalidBody, OutOfMemory };
pub const ResolveError = orgs.Error || error{ ForbiddenRole, InvalidPath, Forbidden };

pub const Input = struct {
    scope: CreateScope,
    project_id: ?[]const u8 = null,
    rel: []const u8,
    body: []const u8,
    note_type: ?repo.NoteType = null,
    tags: []const []const u8 = &.{},
};

pub const Target = struct {
    disk: []const u8,
    scope: repo.Scope,
    org_id: ?[]const u8,
    project_id: ?[]const u8 = null,
    member_id: ?[]const u8 = null,
    writer_handle: []const u8,
    writer_member_id: []const u8,
    writer_org_id: []const u8,
};

fn string(value: std.json.Value) ParseError![]const u8 {
    return if (value == .string) value.string else error.InvalidBody;
}

fn enumValue(comptime T: type, value: std.json.Value) ParseError!T {
    return std.meta.stringToEnum(T, try string(value)) orelse error.InvalidBody;
}

pub fn parseTags(arena: Allocator, value: std.json.Value) ParseError![]const []const u8 {
    if (value != .array or value.array.items.len > 20) return error.InvalidBody;
    const tags = try arena.alloc([]const u8, value.array.items.len);
    for (tags, value.array.items) |*tag, item| {
        tag.* = try string(item);
        const len = parity.codePoints(tag.*) catch return error.InvalidBody;
        if (len == 0 or len > 50) return error.InvalidBody;
    }
    return tags;
}

pub fn parse(arena: Allocator, body: []const u8) ParseError!Input {
    const normalized = try parity.normalizeJsonSurrogates(arena, body);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBody,
    };
    if (value != .object) return error.InvalidBody;
    const fields = value.object;
    const rel = try string(fields.get("rel") orelse return error.InvalidBody);
    if ((parity.codePoints(rel) catch return error.InvalidBody) > 200) return error.InvalidBody;
    return .{
        .scope = try enumValue(CreateScope, fields.get("scope") orelse return error.InvalidBody),
        .project_id = if (fields.get("projectId")) |project| try string(project) else null,
        .rel = rel,
        .body = try string(fields.get("body") orelse return error.InvalidBody),
        .note_type = if (fields.get("type")) |typ| try enumValue(repo.NoteType, typ) else null,
        .tags = if (fields.get("tags")) |tags| try parseTags(arena, tags) else &.{},
    };
}

pub fn authorize(db: sqlite.Db, arena: Allocator, org_slug: []const u8, actor: policy.Actor) ResolveError!orgs.MemberRow {
    const org = try orgs.orgBySlug(db, arena, org_slug) orelse return error.NotFound;
    const member = try orgs.memberForUser(db, arena, org.id, actor.user_id) orelse return error.NotFound;
    if (!member.role.atLeast(.member)) return error.ForbiddenRole;
    return member;
}

pub fn resolve(db: sqlite.Db, arena: Allocator, org_slug: []const u8, actor: policy.Actor, input: Input) ResolveError!Target {
    const member = try authorize(db, arena, org_slug, actor);
    if (!vault.validRelative(input.rel, .file)) return error.InvalidPath;
    const disk = switch (input.scope) {
        .global => try std.fmt.allocPrint(arena, "global/{s}", .{input.rel}),
        .org => try std.fmt.allocPrint(arena, "orgs/{s}/org/{s}", .{ member.orgId, input.rel }),
        .project => try std.fmt.allocPrint(arena, "orgs/{s}/projects/{s}/{s}", .{ member.orgId, input.project_id orelse "null", input.rel }),
    };
    const loc = vault.locate(disk) orelse return error.InvalidPath;
    const eq = std.mem.eql;
    switch (loc) {
        .global => if (!actor.instance_admin or !try codes.exists(db, "SELECT 1 FROM users WHERE id = ? AND instance_admin = 1", &.{.{ .text = actor.user_id }})) return error.Forbidden,
        .org => |id| if (input.scope != .org or !eq(u8, id, member.orgId)) return error.InvalidPath,
        .project => |project| {
            if (input.scope != .project or !eq(u8, project.org, member.orgId)) return error.InvalidPath;
            const project_id = input.project_id orelse return error.Forbidden;
            if (!eq(u8, project.project, project_id)) return error.InvalidPath;
            if (!try repo.ownsProject(db, member.orgId, project_id)) return error.Forbidden;
        },
        .agent => return error.InvalidPath,
    }
    return .{
        .disk = disk,
        .scope = switch (input.scope) {
            .global => .global,
            .org => .org,
            .project => .project,
        },
        .org_id = if (input.scope == .global) null else member.orgId,
        .project_id = if (input.scope == .project) input.project_id else null,
        .writer_handle = member.handle,
        .writer_member_id = member.id,
        .writer_org_id = member.orgId,
    };
}

const testing = std.testing;

fn repeat(comptime part: []const u8, comptime count: usize) [part.len * count]u8 {
    var result: [part.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(result[i * part.len ..][0..part.len], part);
    return result;
}

fn fixtureDb() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec(@embedFile("migration_009"));
    try db.exec(@embedFile("migration_010"));
    try db.exec(
        \\INSERT INTO users VALUES ('writer', 'writer@fixture.test', 'Writer', 1, 0);
        \\INSERT INTO orgs VALUES ('local-org', 'local', 'Local', 0), ('foreign-org', 'foreign', 'Foreign', 0);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('local-member', 'local-org', 'human', 'writer', 'writer-handle', 'Writer', 'member', 0),
        \\       ('foreign-member', 'foreign-org', 'human', 'writer', 'other-handle', 'Writer', 'owner', 0);
        \\INSERT INTO projects (id, org_id, key, name, created_at)
        \\VALUES ('P_Local', 'local-org', 'local-project', 'Local project', 0),
        \\       ('P_Foreign', 'foreign-org', 'foreign-project', 'Foreign project', 0);
        \\INSERT INTO grants VALUES ('mirror', 'P_Foreign', 'local-org', 'write', 'writer', 0);
    );
    return db;
}

test "vault create access parses Bun object shape and counts Unicode tag code points" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unicode_tag = repeat("🪶", 50);
    const input = try parse(a,
        \\{"scope":"org","scope":"project","projectId":"P_Local","rel":"sub/readme.md","body":"# Title",
        \\"type":"howto","tags":["
    ++ unicode_tag ++ "\"],\"ignored\":true}");
    try testing.expectEqual(.project, input.scope);
    try testing.expectEqualStrings("P_Local", input.project_id.?);
    try testing.expectEqualStrings("sub/readme.md", input.rel);
    try testing.expectEqualStrings("# Title", input.body);
    try testing.expectEqual(.howto, input.note_type.?);
    try testing.expectEqualStrings(&unicode_tag, input.tags[0]);
    const minimal = try parse(a, "{\"scope\":\"global\",\"rel\":\"\",\"body\":\"\"}");
    try testing.expectEqual(null, minimal.note_type);
    try testing.expectEqual(null, minimal.project_id);
    try testing.expectEqual(0, minimal.tags.len);
}

test "vault create access rejects wrong types, null optionals and out-of-range values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const common = "{\"scope\":\"global\",\"rel\":\"note.md\",\"body\":\"\",";
    const invalid = [_][]const u8{
        "[]",
        "{\"scope\":\"agent\",\"rel\":\"note.md\",\"body\":\"\"}",
        "{\"scope\":1,\"rel\":\"note.md\",\"body\":\"\"}",
        "{\"scope\":\"global\",\"rel\":\"note.md\"}",
        "{\"scope\":\"global\",\"rel\":\"note.md\",\"body\":[1]}",
        "{\"scope\":\"global\",\"rel\":\"" ++ repeat("a", 201) ++ "\",\"body\":\"\"}",
        common ++ "\"type\":1}",
        common ++ "\"type\":null}",
        common ++ "\"projectId\":null}",
        common ++ "\"tags\":null}",
        common ++ "\"tags\":[\"\"]}",
        common ++ "\"tags\":[\"🪶" ++ repeat("🪶", 50) ++ "\"]}",
        common ++ "\"tags\":[" ++ repeat("\"one\",", 20) ++ "\"last\"]}",
    };
    for (invalid) |body| try testing.expectError(error.InvalidBody, parse(arena.allocator(), body));
}

test "vault create access authorizes only canonical destinations owned by the active org" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actor: policy.Actor = .{ .user_id = "writer" };
    var input: Input = .{ .scope = .project, .project_id = "P_Local", .rel = "sub/readme.md", .body = "" };
    const target = try resolve(db, a, "local", actor, input);
    try testing.expectEqual(.project, target.scope);
    try testing.expectEqualStrings("orgs/local-org/projects/P_Local/sub/readme.md", target.disk);
    try testing.expectEqualStrings("local-org", target.org_id.?);
    try testing.expectEqualStrings("P_Local", target.project_id.?);
    try testing.expectEqual(null, target.member_id);
    try testing.expectEqualStrings("writer-handle", target.writer_handle);
    try testing.expectEqualStrings("local-member", target.writer_member_id);
    try testing.expectEqualStrings("local-org", target.writer_org_id);
    try db.exec("UPDATE projects SET org_id = 'foreign-org' WHERE id = 'P_Local'");
    try testing.expectError(error.Forbidden, resolve(db, a, "local", actor, input));
    input.project_id = "P_Foreign";
    try testing.expectError(error.Forbidden, resolve(db, a, "local", actor, input));
    input.project_id = "unknown";
    try testing.expectError(error.Forbidden, resolve(db, a, "local", actor, input));
    input.project_id = null;
    try testing.expectError(error.Forbidden, resolve(db, a, "local", actor, input));
    input.project_id = "P_Local/subdir";
    try testing.expectError(error.InvalidPath, resolve(db, a, "local", actor, input));
    input.scope = .org;
    const org_target = try resolve(db, a, "local", actor, input);
    try testing.expectEqualStrings("orgs/local-org/org/sub/readme.md", org_target.disk);
    try testing.expectEqual(null, org_target.project_id);
    for ([_][]const u8{ "../note.md", "/note.md", "folder//note.md", "file.md/note.md", ".folder/note.md", "folder\\note.md", "folder\x00/note.md", "Upper.md" }) |rel| {
        input.rel = rel;
        try testing.expectError(error.InvalidPath, resolve(db, a, "local", actor, input));
    }
}

test "vault create access requires current membership and instance admin for global writes" {
    const db = try fixtureDb();
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var actor: policy.Actor = .{ .user_id = "writer" };
    const global: Input = .{ .scope = .global, .rel = "readme.md", .body = "" };
    try testing.expectError(error.Forbidden, resolve(db, a, "foreign", actor, global));
    actor.instance_admin = true;
    try testing.expectError(error.NotFound, resolve(db, a, "missing", actor, global));
    const target = try resolve(db, a, "local", actor, global);
    try testing.expectEqualStrings("global/readme.md", target.disk);
    try testing.expectEqual(null, target.org_id);
    try testing.expectEqualStrings("local-org", target.writer_org_id);
    try db.exec("UPDATE users SET instance_admin = 0 WHERE id = 'writer'");
    try testing.expectError(error.Forbidden, resolve(db, a, "local", actor, global));
    try db.exec("UPDATE users SET instance_admin = 1 WHERE id = 'writer'");
    try db.exec("UPDATE members SET handle = 'current-handle' WHERE id = 'local-member'");
    try testing.expectEqualStrings("current-handle", (try resolve(db, a, "local", actor, global)).writer_handle);
    try db.exec("UPDATE members SET role = 'viewer' WHERE id = 'local-member'");
    try testing.expectError(error.ForbiddenRole, resolve(db, a, "local", actor, global));
    try db.exec("DELETE FROM members WHERE id = 'local-member'");
    try testing.expectError(error.NotFound, resolve(db, a, "local", actor, global));
}
