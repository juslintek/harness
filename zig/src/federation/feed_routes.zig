const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const capture = @import("feed_capture.zig");
const peer_auth = @import("peer_auth.zig");

const page_limit = 500;
const max_safe_integer = 9_007_199_254_740_991;

const Data = struct {
    bytes: []const u8,

    fn read(stmt: sqlite.Stmt, arena: std.mem.Allocator) !?Data {
        const bytes = try stmt.textAlloc(arena, 7) orelse return null;
        const normalized = try parity.normalizeJsonSurrogates(arena, bytes);
        if (!try std.json.validate(arena, normalized)) return error.InvalidStoredFeedJson;
        return .{ .bytes = bytes };
    }

    pub fn jsonStringify(value: Data, jw: anytype) !void {
        try jw.beginWriteRaw();
        try jw.writer.writeAll(value.bytes);
        jw.endWriteRaw();
    }
};

const Change = struct {
    seq: i64,
    projectId: []const u8,
    table: []const u8,
    rowId: []const u8,
    op: enum { put, del },
    hlc: []const u8,
    origin: []const u8,
    data: ?Data,
};

const Page = struct {
    changes: []const Change,
    next: i64,
};

const FeedRequest = struct {
    capture_context: capture.Context,
    peer_id: []const u8,
    since: i64,
    limit: i64,
};

fn readPage(db: sqlite.Db, args: FeedRequest) !?Page {
    if (!try codes.exists(db, "SELECT 1 FROM peers WHERE id = ? AND revoked_at IS NULL", &.{.{ .text = args.peer_id }})) return null;
    try capture.flush(db, args.capture_context);

    const stmt = try codes.prepared(db,
        \\WITH scoped AS (
        \\  SELECT c.*, ROW_NUMBER() OVER (
        \\    PARTITION BY c.project_id, c.table_name, c.row_id ORDER BY c.seq DESC) AS newest
        \\  FROM fed_changes c
        \\  WHERE c.seq > ?1
        \\    AND (c.table_name <> 'messages' OR c.op = 'del' OR EXISTS (
        \\      SELECT 1 FROM messages m JOIN channels ch ON ch.id = m.channel_id
        \\      WHERE m.id = c.row_id AND ch.project_id = c.project_id))
        \\    AND NOT (c.table_name = 'notes' AND EXISTS (
        \\      SELECT 1 FROM fed_dirty d WHERE d.table_name = 'notes' AND d.row_id = c.row_id))
        \\    AND (
        \\    EXISTS (SELECT 1 FROM projects p JOIN grants g ON g.project_id = p.id JOIN orgs o ON o.id = g.org_id
        \\            WHERE p.id = c.project_id AND p.home_instance IS NULL AND o.home_instance = ?2)
        \\    OR EXISTS (SELECT 1 FROM projects p WHERE p.id = c.project_id AND p.home_instance = ?2)))
        \\SELECT seq, project_id, table_name, row_id, op, hlc, origin_instance, data
        \\FROM scoped WHERE newest = 1 ORDER BY seq LIMIT ?3
    , &.{ .{ .int = args.since }, .{ .text = args.peer_id }, .{ .int = args.limit } });
    defer stmt.finalize();

    const arena = args.capture_context.arena;
    var rows: std.ArrayList(Change) = .empty;
    var next = args.since;
    while (try stmt.step()) {
        next = stmt.int(0);
        const op = (try stmt.text(4)) orelse return error.CorruptRow;
        try rows.append(arena, .{
            .seq = next,
            .projectId = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
            .table = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
            .rowId = (try stmt.textAlloc(arena, 3)) orelse return error.CorruptRow,
            .op = std.meta.stringToEnum(@FieldType(Change, "op"), op) orelse return error.CorruptRow,
            .hlc = (try stmt.textAlloc(arena, 5)) orelse return error.CorruptRow,
            .origin = (try stmt.textAlloc(arena, 6)) orelse return error.CorruptRow,
            .data = try Data.read(stmt, arena),
        });
    }
    return Page{ .changes = rows.items, .next = next };
}

fn parseInteger(raw: []const u8, min: f64, max: f64) ?i64 {
    const number = parity.coerceNumber(raw) orelse return null;
    if (number < min or number > max or number != @trunc(number)) return null;
    return @intFromFloat(number);
}

pub fn changes(call: *Call) !void {
    const peer_id = try peer_auth.authenticate(call) orelse return headers.sendError(call.res, 401, "unauthorized");
    if (!std.mem.eql(u8, call.req.url.path, "/federation/changes")) return headers.sendHonoNotFound(call.res);

    const raw = call.req.url.query;
    const arena = call.res.arena;
    const since_text = try query.first(arena, raw, "since");
    const limit_text = try query.first(arena, raw, "limit");
    const since = if (since_text) |value| parseInteger(value, 0, max_safe_integer) orelse return error.InvalidQuery else 0;
    const limit = if (limit_text) |value| parseInteger(value, 1, page_limit) orelse return error.InvalidQuery else page_limit;

    const app = call.services.app;
    const page = try codes.runTx(app, FeedRequest{
        .capture_context = .{
            .arena = arena,
            .io = app.io,
            .home = call.services.home,
            .instance_id = &call.services.health.instance_id,
            .now = ids.nowMs(app.io),
        },
        .peer_id = peer_id,
        .since = since,
        .limit = limit,
    }, readPage) orelse return headers.sendError(call.res, 401, "unauthorized");
    try headers.sendJson(call.res, page);
}
