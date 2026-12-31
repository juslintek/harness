const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const routes = @import("../http/routes.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const vault = @import("vault.zig");

const Allocator = std.mem.Allocator;

const Options = struct {
    limit: u8 = 50,
    agents_only: bool = false,
};

const View = struct {
    id: []const u8,
    noteId: []const u8,
    path: []const u8,
    op: []const u8,
    actor: []const u8,
    runId: ?[]const u8,
    at: i64,
    beforeHash: ?[]const u8,
    afterHash: ?[]const u8,
    before: ?[]const u8,
    after: ?[]const u8,
    canRevert: bool,
};

fn parseOptions(arena: Allocator, raw: []const u8) !Options {
    var options: Options = .{};
    if (try query.first(arena, raw, "agentsOnly")) |agents_only| {
        if (std.mem.eql(u8, agents_only, "1")) {
            options.agents_only = true;
        } else if (!std.mem.eql(u8, agents_only, "0")) return error.InvalidQuery;
    }
    if (try query.first(arena, raw, "limit")) |value| {
        const limit = parity.jsNumber(value);
        if (!std.math.isFinite(limit) or limit < 1 or limit > 200 or limit != @floor(limit)) return error.InvalidQuery;
        options.limit = @intFromFloat(limit);
    }
    return options;
}

const feed_sql =
    \\SELECT w.id, w.note_id, w.disk, w.op, w.actor, w.run_id, w.at,
    \\       w.before_hash, w.after_hash, w.before_text, w.after_text
    \\FROM note_writes w
    \\WHERE (w.org_id = ?1 OR (?2 AND w.org_id IS NULL AND substr(w.disk, 1, 7) = 'global/'))
    \\  AND (NOT ?3 OR w.run_id IS NOT NULL)
    \\  AND (substr(w.disk, 1, 7) = 'global/'
    \\    OR substr(w.disk, 1, length(?4)) = ?4
    \\    OR substr(w.disk, 1, length(?5)) = ?5
    \\    OR EXISTS (
    \\        SELECT 1 FROM projects p WHERE p.org_id = ?1 AND instr(p.id, '/') = 0
    \\          AND substr(w.disk, 1, length(?6 || p.id || '/')) = ?6 || p.id || '/'
    \\    ))
    \\ORDER BY w.at DESC, w.id DESC LIMIT ?7
;

fn text(stmt: sqlite.Stmt, arena: Allocator, column: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, column) orelse error.CorruptRow;
}

fn selectFeed(db: sqlite.Db, arena: Allocator, org_id: []const u8, instance_admin: bool, options: Options) ![]View {
    const org_prefix = try std.fmt.allocPrint(arena, "orgs/{s}/org/", .{org_id});
    const agent_prefix = try std.fmt.allocPrint(arena, "orgs/{s}/agents/", .{org_id});
    const project_prefix = try std.fmt.allocPrint(arena, "orgs/{s}/projects/", .{org_id});
    const stmt = try codes.prepared(db, feed_sql, &.{
        .{ .text = org_id },
        .{ .int = @intFromBool(instance_admin) },
        .{ .int = @intFromBool(options.agents_only) },
        .{ .text = org_prefix },
        .{ .text = agent_prefix },
        .{ .text = project_prefix },
        .{ .int = options.limit },
    });
    defer stmt.finalize();
    var feed: std.ArrayList(View) = .empty;
    while (try stmt.step()) {
        const path = try text(stmt, arena, 2);
        const location = vault.locate(path) orelse continue;
        const op = try text(stmt, arena, 3);
        try feed.append(arena, .{
            .id = try text(stmt, arena, 0),
            .noteId = try text(stmt, arena, 1),
            .path = path,
            .op = op,
            .actor = try text(stmt, arena, 4),
            .runId = try stmt.textAlloc(arena, 5),
            .at = stmt.int(6),
            .beforeHash = try stmt.textAlloc(arena, 7),
            .afterHash = try stmt.textAlloc(arena, 8),
            .before = try stmt.textAlloc(arena, 9),
            .after = try stmt.textAlloc(arena, 10),
            .canRevert = (location != .global or instance_admin) and
                !std.mem.eql(u8, op, "rename") and !std.mem.eql(u8, op, "outside"),
        });
    }
    return feed.items;
}

fn cleanText(arena: Allocator, value: ?[]const u8) !?[]const u8 {
    const raw = value orelse return null;
    if (!std.unicode.utf8ValidateSlice(raw)) return null;
    return try redact(arena, raw);
}

fn redactFeed(arena: Allocator, feed: []View) !void {
    for (feed) |*row| {
        row.before = try cleanText(arena, row.before);
        row.after = try cleanText(arena, row.after);
    }
}

const Request = struct {
    arena: Allocator,
    slug: []const u8,
    actor: routes.Actor,
    raw_query: []const u8,
};

fn listLocked(db: sqlite.Db, args: Request) !?[]View {
    const org = try orgs.orgBySlug(db, args.arena, args.slug) orelse return null;
    const member = try orgs.memberForUser(db, args.arena, org.id, args.actor.user_id) orelse return null;
    if (!member.role.atLeast(.member)) return error.Forbidden;
    const options = try parseOptions(args.arena, args.raw_query);
    return try selectFeed(db, args.arena, org.id, args.actor.instance_admin, options);
}

pub fn list(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const arena = call.res.arena;
    const feed = codes.run(call.services.app, Request{
        .arena = arena,
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .actor = actor,
        .raw_query = call.req.url.query,
    }, listLocked) catch |err| switch (err) {
        error.Forbidden => return headers.sendError(call.res, 403, "forbidden"),
        error.InvalidQuery => return headers.sendError(call.res, 400, "invalid query"),
        else => return err,
    };
    const visible = feed orelse return headers.sendNotFoundJson(call.res);
    try redactFeed(arena, visible);
    try headers.sendJson(call.res, visible);
}

test "memory write audit bounds the feed query" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    try std.testing.expectEqual(Options{}, try parseOptions(arena, "unknown=1"));
    try std.testing.expectEqual(Options{ .limit = 200, .agents_only = true }, try parseOptions(arena, "agentsOnly=%31&limit=2e2&limit=201"));
    try std.testing.expectEqual(Options{ .limit = 16 }, try parseOptions(arena, "agentsOnly=0&limit=0x10"));
    for ([_][]const u8{ "agentsOnly", "agentsOnly=yes", "limit=", "limit=0", "limit=201", "limit=1.5", "limit=Infinity" }) |raw| {
        try std.testing.expectError(error.InvalidQuery, parseOptions(arena, raw));
    }
}

test "memory write audit checks org membership before query validation" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const db = try sqlite.Db.open(arena, ":memory:");
    defer db.close();
    try db.exec(
        \\CREATE TABLE orgs (id TEXT, slug TEXT, name TEXT, created_at INTEGER);
        \\INSERT INTO orgs VALUES ('a', 'alpha', 'Alpha', 1);
        \\CREATE TABLE members (id TEXT, org_id TEXT, kind TEXT, user_id TEXT, agent_id TEXT,
        \\    model TEXT, handle TEXT, display_name TEXT, role TEXT, specialties TEXT,
        \\    heartbeat_minutes INTEGER, paused INTEGER, created_at INTEGER);
        \\INSERT INTO members VALUES
        \\ ('m1', 'a', 'human', 'viewer', NULL, NULL, 'viewer', 'Viewer', 'viewer', '[]', 1, 0, 1),
        \\ ('m2', 'a', 'human', 'member', NULL, NULL, 'member', 'Member', 'member', '[]', 1, 0, 1);
    );
    var args: Request = .{ .arena = arena, .slug = "missing", .actor = .{ .user_id = "member" }, .raw_query = "limit=0" };
    try std.testing.expectEqual(null, try listLocked(db, args));
    args.slug = "alpha";
    args.actor = .{ .user_id = "stranger", .instance_admin = true };
    try std.testing.expectEqual(null, try listLocked(db, args));
    args.actor = .{ .user_id = "viewer", .instance_admin = true };
    try std.testing.expectError(error.Forbidden, listLocked(db, args));
    args.actor = .{ .user_id = "member" };
    try std.testing.expectError(error.InvalidQuery, listLocked(db, args));
}

test "memory write audit scopes before limiting and redacts legacy text" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const db = try sqlite.Db.open(arena, ":memory:");
    defer db.close();
    try db.exec(
        \\CREATE TABLE projects (id TEXT PRIMARY KEY, org_id TEXT NOT NULL);
        \\INSERT INTO projects VALUES ('own', 'a'), ('shared', 'b');
        \\CREATE TABLE note_writes (id TEXT PRIMARY KEY, note_id TEXT, disk TEXT, org_id TEXT,
        \\    op TEXT, actor TEXT, run_id TEXT, at INTEGER, before_hash TEXT, after_hash TEXT,
        \\    before_text TEXT, after_text TEXT);
        \\INSERT INTO note_writes VALUES
        \\ ('wrong-org', 'n', 'global/n.md', 'b', 'update', 'alice', NULL, 11, NULL, NULL, NULL, NULL),
        \\ ('wrong-disk', 'n', 'orgs/b/org/n.md', 'a', 'update', 'alice', NULL, 10, NULL, NULL, NULL, NULL),
        \\ ('wrong-project', 'n', 'orgs/a/projects/shared/n.md', 'a', 'update', 'alice', NULL, 9, NULL, NULL, NULL, NULL),
        \\ ('unowned', 'n', 'orgs/a/org/n.md', NULL, 'update', 'alice', NULL, 8, NULL, NULL, NULL, NULL),
        \\ ('global-outside', 'n', 'global/n.md', NULL, 'outside', 'outside', NULL, 7, NULL, NULL, NULL, NULL),
        \\ ('project', 'n', 'orgs/a/projects/own/n.md', 'a', 'update', 'agent', 'run', 6, 'old', 'new',
        \\    'token=legacy-secret', 'Authorization: Bearer abcdefghijklmnop'),
        \\ ('global', 'n', 'global/n.md', 'a', 'update', 'alice', NULL, 6, NULL, NULL, NULL, NULL),
        \\ ('rename', 'n', 'orgs/a/agents/agent/n.md', 'a', 'rename', 'agent', 'run', 5, NULL, NULL, NULL, NULL),
        \\ ('malformed', 'n', 'orgs/a/org/../n.md', 'a', 'update', 'alice', NULL, 4, NULL, NULL, NULL, NULL),
        \\ ('org', 'n', 'orgs/a/org/n.md', 'a', 'delete', 'alice', NULL, 3, NULL, NULL, CAST(x'FF' AS TEXT), NULL);
    );

    const visible = try selectFeed(db, arena, "a", false, .{ .limit = 2 });
    try std.testing.expectEqual(@as(usize, 2), visible.len);
    try std.testing.expectEqualStrings("project", visible[0].id);
    try std.testing.expectEqualStrings("global", visible[1].id);
    try std.testing.expect(visible[0].canRevert);
    try std.testing.expect(!visible[1].canRevert);
    try redactFeed(arena, visible);
    try std.testing.expectEqualStrings("token=[REDACTED:secret]", visible[0].before.?);
    try std.testing.expectEqualStrings("Authorization: [REDACTED:bearer]", visible[0].after.?);
    try std.testing.expectEqualStrings("old", visible[0].beforeHash.?);
    try std.testing.expectEqualStrings("new", visible[0].afterHash.?);
    try std.testing.expectEqual(null, visible[1].before);

    const agents = try selectFeed(db, arena, "a", true, .{ .agents_only = true });
    try std.testing.expectEqual(@as(usize, 2), agents.len);
    try std.testing.expectEqualStrings("rename", agents[1].id);
    try std.testing.expect(!agents[1].canRevert);

    const admin = try selectFeed(db, arena, "a", true, .{});
    try std.testing.expectEqual(@as(usize, 5), admin.len);
    try std.testing.expectEqualStrings("global-outside", admin[0].id);
    try std.testing.expect(!admin[0].canRevert);
    try std.testing.expect(admin[2].canRevert);
    try std.testing.expectEqualStrings("org", admin[4].id);
    try redactFeed(arena, admin);
    try std.testing.expectEqual(null, admin[4].before);
}
