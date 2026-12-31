const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const Call = @import("../http/routes.zig").Call;
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");

const Link = struct {
    id: []const u8,
    orgId: []const u8,
    channelId: []const u8,
    kind: []const u8,
    externalId: []const u8,
    createdAt: i64,
};

const LinkQuery = struct {
    arena: std.mem.Allocator,
    slug: []const u8,
    user_id: []const u8,
};

fn readLinks(db: sqlite.Db, args: LinkQuery) ![]Link {
    const arena = args.arena;
    const org = try orgs.orgBySlug(db, arena, args.slug) orelse return error.NotFound;
    const role = try access.orgAccess(db, arena, args.user_id, org.id) orelse return error.NotFound;
    if (!role.atLeast(.admin)) return error.NotFound;

    const stmt = try codes.prepared(db,
        \\SELECT id, channel_id, kind, external_id, created_at
        \\FROM bridges WHERE org_id = ? ORDER BY created_at
    , &.{.{ .text = org.id }});
    defer stmt.finalize();

    var rows: std.ArrayList(Link) = .empty;
    while (try stmt.step()) try rows.append(arena, .{
        .id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
        .orgId = org.id,
        .channelId = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
        .kind = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
        .externalId = (try stmt.textAlloc(arena, 3)) orelse return error.CorruptRow,
        .createdAt = stmt.int(4),
    });
    return rows.items;
}

pub fn links(call: *Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const arena = call.res.arena;
    const slug = try query.first(arena, call.req.url.query, "org") orelse return error.NotFound;
    if (slug.len == 0) return error.NotFound;
    const rows = try codes.run(call.services.app, LinkQuery{
        .arena = arena,
        .slug = slug,
        .user_id = actor.user_id,
    }, readLinks);
    try headers.sendJson(call.res, rows);
}
