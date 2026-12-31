const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const access = @import("../orgs/access.zig");
const grants = @import("../orgs/grant_effects.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");

const ShareBody = struct {
    projectId: json.Str,
    peerId: json.Str,
    permission: json.Enum(orgs.Permission),
};

const Mutation = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    now: i64,
    user_id: []const u8,
    project_id: []const u8,
    peer_id: []const u8,
    permission: ?orgs.Permission,
};

fn findStub(db: sqlite.Db, args: Mutation, slug: []const u8) !?[]const u8 {
    const stmt = try codes.prepared(db, "SELECT id FROM orgs WHERE slug = ? AND home_instance = ?", &.{ .{ .text = slug }, .{ .text = args.peer_id } });
    defer stmt.finalize();
    return if (try stmt.step()) try stmt.textAlloc(args.arena, 0) else null;
}

fn activePeerName(db: sqlite.Db, args: Mutation) ![]const u8 {
    const stmt = try codes.prepared(db, "SELECT name FROM peers WHERE id = ? AND revoked_at IS NULL", &.{.{ .text = args.peer_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return error.UnknownPeer;
    return (try stmt.textAlloc(args.arena, 0)) orelse error.CorruptRow;
}

fn ensureStub(db: sqlite.Db, args: Mutation, slug: []const u8, name: []const u8) ![]const u8 {
    if (try findStub(db, args, slug)) |id| return id;
    const id = try args.arena.dupe(u8, &ids.uuidV7(args.io));
    try codes.execute(db, "INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES (?, ?, ?, ?, ?)", &.{
        .{ .text = id }, .{ .text = slug }, .{ .text = name }, .{ .int = args.now }, .{ .text = args.peer_id },
    });
    return id;
}

fn seedProject(db: sqlite.Db, project_id: []const u8) !void {
    try codes.execute(db,
        \\INSERT OR REPLACE INTO fed_dirty (table_name, row_id, op, project_id)
        \\SELECT 'orgs', org_id, 'put', NULL FROM fed_scope WHERE project_id = ?1
        \\UNION ALL SELECT 'members', m.id, 'put', NULL FROM members m
        \\  WHERE m.org_id IN (SELECT org_id FROM fed_scope WHERE project_id = ?1) AND m.id IN (
        \\    SELECT assignee_id FROM tasks WHERE project_id = ?1
        \\    UNION SELECT holder_id FROM tasks WHERE project_id = ?1
        \\    UNION SELECT c.author_id FROM comments c JOIN tasks t ON t.id = c.task_id WHERE t.project_id = ?1
        \\    UNION SELECT x.author_id FROM messages x JOIN channels ch ON ch.id = x.channel_id
        \\      WHERE ch.project_id = ?1 AND ch.kind = 'project')
        \\UNION ALL SELECT 'projects', id, 'put', id FROM projects WHERE id = ?1
        \\UNION ALL SELECT 'grants', id, 'put', project_id FROM grants WHERE project_id = ?1
        \\UNION ALL SELECT 'tasks', id, 'put', project_id FROM tasks WHERE project_id = ?1
        \\UNION ALL SELECT 'task_deps', d.task_id || ':' || d.depends_on, 'put', t.project_id
        \\  FROM task_deps d JOIN tasks t ON t.id = d.task_id WHERE t.project_id = ?1
        \\UNION ALL SELECT 'comments', c.id, 'put', t.project_id
        \\  FROM comments c JOIN tasks t ON t.id = c.task_id WHERE t.project_id = ?1
        \\UNION ALL SELECT 'channels', id, 'put', project_id FROM channels WHERE project_id = ?1 AND kind = 'project'
        \\UNION ALL SELECT 'messages', x.id, 'put', ch.project_id
        \\  FROM messages x JOIN channels ch ON ch.id = x.channel_id WHERE ch.project_id = ?1 AND ch.kind = 'project'
        \\UNION ALL SELECT 'notes', id, 'put', project_id FROM notes WHERE project_id = ?1 AND scope = 'project'
    , &.{.{ .text = project_id }});
}

fn revokePeer(db: sqlite.Db, args: Mutation, owner_org_id: []const u8) !grants.Effects {
    var org_ids: std.ArrayList([]const u8) = .empty;
    {
        const stmt = try codes.prepared(db,
            \\DELETE FROM grants WHERE project_id = ?
            \\AND org_id IN (SELECT id FROM orgs WHERE home_instance = ?)
            \\RETURNING org_id
        , &.{ .{ .text = args.project_id }, .{ .text = args.peer_id } });
        defer stmt.finalize();
        while (try stmt.step()) {
            const org_id = (try stmt.textAlloc(args.arena, 0)) orelse return error.CorruptRow;
            try org_ids.append(args.arena, org_id);
        }
    }
    if (org_ids.items.len == 0) return error.NotFound;

    var run_ids: std.ArrayList([]const u8) = .empty;
    var task_ids: std.ArrayList([]const u8) = .empty;
    for (org_ids.items) |org_id| {
        if (std.mem.eql(u8, org_id, owner_org_id)) continue;
        const effects = try grants.restrict(db, args.arena, args.project_id, org_id, args.now);
        try run_ids.appendSlice(args.arena, effects.run_ids);
        try task_ids.appendSlice(args.arena, effects.task_ids);
    }
    return .{ .run_ids = run_ids.items, .task_ids = task_ids.items };
}

fn apply(db: sqlite.Db, args: Mutation) !grants.Effects {
    const acting = try access.projectMember(db, args.arena, args.user_id, args.project_id) orelse return error.NotFound;
    if (acting.access != .admin) return error.Forbidden;
    const permission = args.permission orelse return revokePeer(db, args, acting.member.orgId);

    const tail = args.peer_id[args.peer_id.len -| 12..];
    var slug_buf: [17]u8 = undefined;
    @memcpy(slug_buf[0..5], "peer-");
    _ = std.ascii.lowerString(slug_buf[5..][0..tail.len], tail);
    const slug = slug_buf[0 .. 5 + tail.len];

    const name = try activePeerName(db, args);
    if (!try codes.exists(db, "SELECT 1 FROM projects WHERE id = ? AND home_instance IS NULL", &.{.{ .text = args.project_id }})) return error.RemoteProject;
    const org_id = try ensureStub(db, args, slug, name);
    try orgs.grantProject(db, args.io, args.project_id, org_id, permission, acting.member.id);
    const effects = if (permission == .read and !std.mem.eql(u8, org_id, acting.member.orgId))
        try grants.restrict(db, args.arena, args.project_id, org_id, args.now)
    else
        grants.Effects{};
    try seedProject(db, args.project_id);
    return effects;
}

fn finish(call: *Call, user_id: []const u8, now: i64, project_id: []const u8, peer_id: []const u8, permission: ?orgs.Permission) !void {
    const services = call.services;
    const arena = call.res.arena;
    const effects = grants.commit(services, Mutation{
        .arena = arena,
        .io = services.app.io,
        .now = now,
        .user_id = user_id,
        .project_id = project_id,
        .peer_id = peer_id,
        .permission = permission,
    }, apply) catch |err| switch (err) {
        error.UnknownPeer => return headers.sendError(call.res, 400, "unknown peer"),
        error.RemoteProject => return headers.sendError(call.res, 400, "only the home instance shares a project"),
        else => return err,
    };
    grants.publish(call, project_id, effects);
    call.res.status = if (permission != null) 201 else 200;
    try headers.sendJson(call.res, .{ .ok = true });
}

fn validId(value: []const u8) bool {
    return value.len != 0 and (parity.codePoints(value) catch return false) <= 100;
}

pub fn share(call: *Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    if (!std.mem.eql(u8, call.req.url.path, "/api/federation/shares")) return headers.sendHonoNotFound(call.res);
    const now = ids.nowMs(call.services.app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const body = try headers.parseBody(ShareBody, call.req);
    if (!validId(body.projectId.text) or !validId(body.peerId.text)) return error.InvalidBody;
    try finish(call, actor.user_id, now, body.projectId.text, body.peerId.text, body.permission.tag);
}

pub fn unshare(call: *Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    if (std.mem.endsWith(u8, call.req.url.path, "/")) return headers.sendHonoNotFound(call.res);
    const now = ids.nowMs(call.services.app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const arena = call.res.arena;
    const project_id = try middleware.percentDecode(arena, call.req.param("projectId") orelse return error.NotFound);
    const peer_id = try middleware.percentDecode(arena, call.req.param("peerId") orelse return error.NotFound);
    try finish(call, actor.user_id, now, project_id, peer_id, null);
}
