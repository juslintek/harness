const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const routes = @import("../http/routes.zig");
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const types = @import("../runtimes/types.zig");
const sqlite = @import("../db/sqlite.zig");
const logs = @import("api.zig");
const repo = @import("repo.zig");
const text = @import("text.zig");

const Allocator = std.mem.Allocator;
const Query = struct { q: []const u8, kind: ?[]const u8, member: ?[]const u8, before: ?i64, before_rowid: ?i64 };
const Request = struct { arena: Allocator, slug: []const u8, user_id: []const u8, raw: []const u8 };
const Hit = struct {
    rowid: i64,
    id: []const u8,
    runId: []const u8,
    kind: []const u8,
    ts: i64,
    snippet: text.JsonText,
    memberHandle: []const u8,
    taskId: ?[]const u8,
    projectId: ?[]const u8,
    taskNumber: ?i64,
};

fn present(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    return if (raw.len == 0) null else raw;
}

fn validKind(value: []const u8) bool {
    if (std.meta.stringToEnum(types.EventKind, value) != null) return true;
    const kinds = [_][]const u8{
        "account.linked",   "account.unlinked", "account.added",  "account.enabled",
        "account.disabled", "account.removed",  "account.tested", "account.remove_failed",
    };
    for (kinds) |kind| if (std.mem.eql(u8, value, kind)) return true;
    return false;
}

fn cursor(value: ?[]const u8) !?i64 {
    const raw = value orelse return null;
    const number = parity.jsNumber(raw);
    if (raw.len == 0 or !std.math.isFinite(number) or @abs(number) > 9007199254740991 or @trunc(number) != number)
        return error.InvalidBefore;
    return @intFromFloat(number);
}

fn parse(arena: Allocator, raw: []const u8) !Query {
    const kind = present(try query.first(arena, raw, "kind"));
    if (kind) |value| if (!validKind(value)) return error.InvalidKind;
    return .{
        .q = (try query.first(arena, raw, "q")) orelse "",
        .kind = kind,
        .member = present(try query.first(arena, raw, "member")),
        .before = try cursor(try query.first(arena, raw, "before")),
        .before_rowid = try cursor(try query.first(arena, raw, "beforeRowid")),
    };
}

fn projects(db: sqlite.Db, args: Request, org_id: []const u8) ![]const u8 {
    const rows = try codes.prepared(db, "SELECT DISTINCT project_id FROM runs WHERE org_id = ? AND project_id IS NOT NULL", &.{.{ .text = org_id }});
    defer rows.finalize();
    var ids: std.ArrayList([]const u8) = .empty;
    while (try rows.step()) {
        const id = (try rows.textAlloc(args.arena, 0)) orelse return error.CorruptRow;
        if (try access.projectAccess(db, args.arena, .{ .user = args.user_id }, id) != .none)
            try ids.append(args.arena, id);
    }
    return std.json.Stringify.valueAlloc(args.arena, ids.items, .{});
}

fn intParam(value: ?i64) codes.Param {
    return if (value) |n| .{ .int = n } else .none;
}

fn scopedRowids(db: sqlite.Db, args: Request, org_id: []const u8, admin: bool, q: Query) ![]const i64 {
    const admin_param: codes.Param = .{ .int = @intFromBool(admin) };
    const kind = codes.Param.opt(q.kind);
    const member = codes.Param.opt(q.member);
    const before = intParam(q.before);
    return repo.matchScopedRowids(args.arena, db, q.q, 5000, .{
        .sql =
        \\SELECT e.rowid FROM events e JOIN runs r ON r.id = e.run_id
        \\WHERE r.org_id = ? AND ((r.project_id IS NULL AND ?) OR r.project_id IN (SELECT value FROM json_each(?)))
        \\  AND (? OR e.kind <> 'message') AND (? IS NULL OR e.kind = ?) AND (? IS NULL OR r.member_id = ?)
        \\  AND (? IS NULL OR e.ts < ? OR (e.ts = ? AND e.rowid < ?))
        ,
        .params = &.{
            .{ .text = org_id }, admin_param, .{ .text = try projects(db, args, org_id) }, admin_param,
            kind,                kind,        member,                                      member,
            before,              before,      before,                                      intParam(q.before_rowid),
        },
    });
}

fn hits(db: sqlite.Db, arena: Allocator, rowids: []const i64, q: []const u8) ![]const Hit {
    if (rowids.len == 0) return &.{};
    const encoded = try std.json.Stringify.valueAlloc(arena, rowids, .{});
    const stmt = try codes.prepared(db,
        \\SELECT e.rowid, e.id, r.id, e.kind, e.ts, e.command, COALESCE(m.handle, '(removed)'),
        \\       COALESCE(e.task_id, r.task_id), t.project_id, t.number
        \\FROM events e JOIN runs r ON r.id = e.run_id
        \\LEFT JOIN members m ON m.id = r.member_id
        \\LEFT JOIN tasks t ON t.id = COALESCE(e.task_id, r.task_id)
        \\WHERE e.rowid IN (SELECT value FROM json_each(?))
        \\ORDER BY e.ts DESC, e.rowid DESC LIMIT 50
    , &.{.{ .text = encoded }});
    defer stmt.finalize();
    var result: std.ArrayList(Hit) = .empty;
    while (try stmt.step()) {
        const rowid = stmt.int(0);
        const body = try logs.readBody(arena, db, rowid);
        const command = try stmt.text(5);
        try result.append(arena, .{
            .rowid = rowid,
            .id = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
            .runId = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
            .kind = (try stmt.textAlloc(arena, 3)) orelse return error.CorruptRow,
            .ts = stmt.int(4),
            .snippet = .{ .units = try logs.snippetFor(arena, body, command, q) },
            .memberHandle = (try stmt.textAlloc(arena, 6)) orelse return error.CorruptRow,
            .taskId = try stmt.textAlloc(arena, 7),
            .projectId = try stmt.textAlloc(arena, 8),
            .taskNumber = if (stmt.isNull(9)) null else stmt.int(9),
        });
    }
    return result.items;
}

fn search(db: sqlite.Db, args: Request) ![]const Hit {
    const org = try orgs.orgBySlug(db, args.arena, args.slug) orelse return error.NotFound;
    const role = try access.orgAccess(db, args.arena, args.user_id, org.id) orelse return error.NotFound;
    if (!role.atLeast(.member)) return error.Forbidden;
    const q = try parse(args.arena, args.raw);
    const rowids = try scopedRowids(db, args, org.id, role.atLeast(.admin), q);
    return hits(db, args.arena, rowids, q.q);
}

pub fn handle(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const arena = call.res.arena;
    const result = codes.run(call.services.app, Request{
        .arena = arena,
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .user_id = actor.user_id,
        .raw = call.req.url.query,
    }, search) catch |err| switch (err) {
        error.NotFound => return headers.sendNotFoundJson(call.res),
        error.Forbidden => return headers.sendError(call.res, 403, "forbidden"),
        error.InvalidKind => return headers.sendError(call.res, 400, "invalid kind"),
        error.InvalidBefore => return headers.sendError(call.res, 400, "invalid before"),
        else => return err,
    };
    try headers.sendJson(call.res, result);
}
