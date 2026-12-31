const std = @import("std");
const State = @import("../app.zig").State;
const c = @import("../db/c.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const middleware = @import("middleware.zig");

const own_members = "SELECT id FROM members WHERE user_id = ?";

const Grant = struct {
    id: []const u8,
    clientName: []const u8,
    orgId: []const u8,
    orgName: []const u8,
    scopes: []const []const u8,
    createdAt: i64,
};

const ClientQuery = struct { arena: std.mem.Allocator, id: []const u8 };
const ListQuery = struct { arena: std.mem.Allocator, user_id: []const u8, now: i64 };
const RevokeQuery = struct { id: []const u8, user_id: []const u8, now: i64 };

fn clientName(query: ClientQuery, state: *State) !?[]const u8 {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const stmt = try db.prepare("SELECT name FROM oauth_clients WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, query.id);
    if (!try stmt.step()) return null;
    return (try stmt.textAlloc(query.arena, 0)) orelse error.CorruptRow;
}

fn readGrants(query: ListQuery, state: *State) ![]Grant {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const stmt = try db.prepare(
        "SELECT t.family, c.name, t.org_id, o.name, t.scopes, MIN(t.created_at) AS created_at " ++
            "FROM oauth_tokens t JOIN oauth_clients c ON c.id = t.client_id JOIN orgs o ON o.id = t.org_id " ++
            "WHERE t.member_id IN (" ++ own_members ++ ") GROUP BY t.family " ++
            "HAVING SUM(t.revoked_at IS NULL AND t.expires_at > ?) > 0 ORDER BY created_at DESC",
    );
    defer stmt.finalize();
    try stmt.bindText(1, query.user_id);
    try stmt.bindInt(2, query.now);

    const arena = query.arena;
    var grants: std.ArrayList(Grant) = .empty;
    while (try stmt.step()) {
        const scope_text = (try stmt.textAlloc(arena, 4)) orelse return error.CorruptRow;
        var scope_iter = std.mem.splitScalar(u8, scope_text, ' ');
        var scopes: std.ArrayList([]const u8) = .empty;
        while (scope_iter.next()) |scope| try scopes.append(arena, scope);
        try grants.append(arena, .{
            .id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
            .clientName = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
            .orgId = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
            .orgName = (try stmt.textAlloc(arena, 3)) orelse return error.CorruptRow,
            .scopes = scopes.items,
            .createdAt = stmt.int(5),
        });
    }
    return grants.items;
}

fn revokeGrant(query: RevokeQuery, state: *State) !bool {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const stmt = try db.prepare(
        "UPDATE oauth_tokens SET revoked_at = ? WHERE family = ? AND revoked_at IS NULL " ++
            "AND member_id IN (" ++ own_members ++ ")",
    );
    defer stmt.finalize();
    try stmt.bindInt(1, query.now);
    try stmt.bindText(2, query.id);
    try stmt.bindText(3, query.user_id);
    _ = try stmt.step();
    return c.sqlite3_changes(db.handle) > 0;
}

fn decodedId(call: *Call) !?[]const u8 {
    const raw = call.req.param("id") orelse return null;
    return try middleware.percentDecode(call.res.arena, raw);
}

pub fn client(call: *Call) anyerror!void {
    if (call.actor == null) return headers.sendError(call.res, 401, "unauthorized");
    const id = (try decodedId(call)) orelse return headers.sendError(call.res, 404, "not_found");
    const name = (try call.services.app.withLock(ClientQuery{ .arena = call.res.arena, .id = id }, clientName)) orelse
        return headers.sendError(call.res, 404, "not_found");
    try headers.sendJson(call.res, .{ .name = name });
}

pub fn list(call: *Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const grants = try app.withLock(ListQuery{
        .arena = call.res.arena,
        .user_id = actor.user_id,
        .now = ids.nowMs(app.io),
    }, readGrants);
    try headers.sendJson(call.res, grants);
}

pub fn revoke(call: *Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const id = (try decodedId(call)) orelse return headers.sendError(call.res, 404, "not_found");
    const app = call.services.app;
    if (!try app.withLock(RevokeQuery{ .id = id, .user_id = actor.user_id, .now = ids.nowMs(app.io) }, revokeGrant))
        return headers.sendError(call.res, 404, "not_found");
    try headers.sendJson(call.res, .{ .ok = true });
}
