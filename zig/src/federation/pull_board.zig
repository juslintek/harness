const std = @import("std");
const keys = @import("../agents/keys.zig");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const board = @import("../board/routes.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const Hub = @import("../realtime/hub.zig").Hub;
const topics = @import("../realtime/topics.zig");
const apply_board = @import("apply_board.zig");
const apply_note = @import("apply_note.zig");
const note_revision = @import("note_revision.zig");
const client = @import("client.zig");
const capture = @import("feed_capture.zig");
const identity = @import("identity.zig");

const Allocator = std.mem.Allocator;
const interval_ms = 5_000;
const max_pending_count = 4_096;
const max_pending_bytes = 24 * 1024 * 1024;
const max_pages_per_round = 32;
const max_pending_passes = 4;

const Peer = struct {
    id: []const u8,
    url: []const u8,
    key: []const u8,
};

fn activePeers(db: sqlite.Db, arena: Allocator) anyerror![]Peer {
    const stmt = try db.prepare("SELECT id, url, public_key FROM peers WHERE revoked_at IS NULL ORDER BY id");
    defer stmt.finalize();
    var result: std.ArrayList(Peer) = .empty;
    while (try stmt.step()) try result.append(arena, .{
        .id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
        .url = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
        .key = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
    });
    return result.items;
}

fn cursorKey(arena: Allocator, peer_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "cursor:board-v1:{s}", .{peer_id});
}

pub const CursorRequest = struct { arena: Allocator, peer_id: []const u8 };

pub fn committedCursor(db: sqlite.Db, args: CursorRequest) !i64 {
    return readCursor(db, try cursorKey(args.arena, args.peer_id));
}

fn readCursor(db: sqlite.Db, key: []const u8) anyerror!i64 {
    const stmt = try codes.prepared(db, "SELECT value FROM fed_state WHERE key = ?", &.{.{ .text = key }});
    defer stmt.finalize();
    if (!try stmt.step()) return 0;
    const cursor = std.fmt.parseInt(i64, (try stmt.text(0)) orelse return error.CorruptRow, 10) catch return error.InvalidFederationCursor;
    if (cursor < 0 or cursor > 9_007_199_254_740_991) return error.InvalidFederationCursor;
    return cursor;
}

const ApplyPage = struct {
    context: capture.Context,
    peer: Peer,
    cursor_key: []const u8,
    scan_key: []const u8,
    committed: i64,
    since: i64,
    page: client.Page,
    limit: u16,
    lookahead: bool = false,
    hub: ?*Hub = null,
};

const AppliedPage = struct {
    high: i64,
    chat: []const apply_board.ChatChange,
    tasks: []const apply_board.TaskChange,
};

fn acceptedStamp(change: client.Change, peer_id: []const u8, now: i64) ?capture.Clock {
    if (!std.mem.eql(u8, change.origin, peer_id)) return null;
    if (change.hlc.len <= 19 or !std.mem.eql(u8, peer_id, change.hlc[19..])) return null;
    const clock = capture.Clock.parse(change.hlc) catch return null;
    if (clock.ms > (std.math.cast(u64, now + 5 * 60_000) orelse 0)) return null;
    return clock;
}

fn stage(db: sqlite.Db, args: ApplyPage) !i64 {
    var high = args.since;
    var temp = std.heap.ArenaAllocator.init(args.context.arena);
    defer temp.deinit();
    for (args.page.changes) |change| {
        if (change.seq <= high) return error.UnorderedFederationPage;
        high = change.seq;
        const note = std.mem.eql(u8, change.table, "notes");
        if ((if (note) args.lookahead else apply_board.tableOf(change.table) == null) or
            acceptedStamp(change, args.peer.id, args.context.now) == null or
            change.projectId.len == 0 or change.projectId.len > 128 or change.rowId.len == 0 or change.rowId.len > 257)
            continue;
        _ = temp.reset(.retain_capacity);
        const data = if (change.data) |value| try std.json.Stringify.valueAlloc(temp.allocator(), value, .{}) else null;
        if ((change.op == .put) != (data != null)) continue;
        try codes.execute(db,
            \\INSERT INTO fed_pending_copy (peer_id, seq, project_id, table_name, row_id, op, hlc, data)
            \\VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        , &.{
            .{ .text = args.peer.id }, .{ .int = change.seq },    .{ .text = change.projectId },
            .{ .text = change.table }, .{ .text = change.rowId }, .{ .text = @tagName(change.op) },
            .{ .text = change.hlc },   codes.Param.opt(data),
        });
    }
    return high;
}

fn decodePending(arena: Allocator, peer_id: []const u8, row: sqlite.Stmt) !client.Change {
    const data = (try row.text(6)) orelse "null";
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{ .allocate = .alloc_always });
    return .{
        .seq = row.int(0),
        .projectId = (try row.textAlloc(arena, 1)) orelse return error.CorruptRow,
        .table = (try row.textAlloc(arena, 2)) orelse return error.CorruptRow,
        .rowId = (try row.textAlloc(arena, 3)) orelse return error.CorruptRow,
        .op = std.meta.stringToEnum(@FieldType(client.Change, "op"), (try row.text(4)) orelse return error.CorruptRow) orelse return error.CorruptRow,
        .hlc = (try row.textAlloc(arena, 5)) orelse return error.CorruptRow,
        .origin = peer_id,
        .data = if (value == .null) null else value,
    };
}

fn applyPendingRow(db: sqlite.Db, context: apply_board.Context, row: sqlite.Stmt, clock: *capture.Clock, now: i64) !apply_board.Outcome {
    const change = try decodePending(context.arena, context.peer_id, row);
    const seen = acceptedStamp(change, context.peer_id, now) orelse return .rejected;
    const result = try apply_board.apply(db, context, change);
    if (result == .applied) clock.receive(seen, now);
    return result;
}

fn drainPending(db: sqlite.Db, args: ApplyPage, clock: *capture.Clock, chat: *apply_board.ChatChanges, tasks: *apply_board.TaskChanges) !bool {
    var temp = std.heap.ArenaAllocator.init(args.context.arena);
    defer temp.deinit();
    var changed = false;
    for (0..max_pending_passes) |_| {
        const stmt = try codes.prepared(db,
            \\SELECT seq, project_id, table_name, row_id, op, hlc, data
            \\FROM fed_pending_copy WHERE peer_id = ? AND table_name <> 'notes'
            \\ORDER BY CASE table_name
            \\  WHEN 'orgs' THEN 0 WHEN 'members' THEN 1 WHEN 'projects' THEN 2 WHEN 'grants' THEN 3
            \\  WHEN 'tasks' THEN 4 WHEN 'task_deps' THEN 5 WHEN 'comments' THEN 6
            \\  WHEN 'channels' THEN 7 ELSE 8 END, seq
        , &.{.{ .text = args.peer.id }});
        var removals: std.ArrayList(i64) = .empty;
        defer removals.deinit(args.context.arena);
        {
            defer stmt.finalize();
            while (try stmt.step()) {
                _ = temp.reset(.retain_capacity);
                const result = try applyPendingRow(db, .{
                    .arena = temp.allocator(),
                    .peer_id = args.peer.id,
                    .instance_id = args.context.instance_id,
                    .chat = if (args.hub != null) chat else null,
                    .tasks = if (args.hub != null) tasks else null,
                }, stmt, clock, args.context.now);
                if (result != .missing) try removals.append(args.context.arena, stmt.int(0));
                changed = changed or result == .applied;
            }
        }
        if (removals.items.len == 0) break;
        const discard = try codes.prepared(db, "DELETE FROM fed_pending_copy WHERE peer_id = ? AND seq = ?", &.{.{ .text = args.peer.id }});
        defer discard.finalize();
        for (removals.items) |seq| {
            try discard.bindInt(2, seq);
            _ = try discard.step();
            try discard.reset();
        }
    }
    return changed;
}

fn adoptRecipientOrgs(db: sqlite.Db, args: ApplyPage) !void {
    const seats = try codes.prepared(db,
        \\SELECT o.id, u.id, u.name FROM orgs o CROSS JOIN users u
        \\WHERE o.home_instance = ?1 AND o.origin_instance = ?2 AND u.instance_admin = 1
        \\  AND EXISTS (SELECT 1 FROM grants g JOIN projects p ON p.id = g.project_id
        \\              WHERE g.org_id = o.id AND g.origin_instance = ?2 AND p.home_instance = ?2)
        \\  AND NOT EXISTS (SELECT 1 FROM members m WHERE m.org_id = o.id AND m.user_id = u.id)
    , &.{ .{ .text = args.context.instance_id }, .{ .text = args.peer.id } });
    var entries: std.ArrayList([3][]const u8) = .empty;
    {
        defer seats.finalize();
        while (try seats.step()) {
            var entry: [3][]const u8 = undefined;
            for (&entry, 0..) |*column, i| column.* = (try seats.textAlloc(args.context.arena, @intCast(i))) orelse return error.CorruptRow;
            try entries.append(args.context.arena, entry);
        }
    }
    for (entries.items) |entry| {
        const id = ids.uuidV7(args.context.io);
        const handle = try std.fmt.allocPrint(args.context.arena, "admin-{s}", .{&id});
        try codes.execute(db,
            \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
            \\VALUES (?, ?, 'human', ?, ?, ?, 'admin', ?) ON CONFLICT(org_id, user_id) DO NOTHING
        , &.{
            .{ .text = &id },    .{ .text = entry[0] }, .{ .text = entry[1] },
            .{ .text = handle }, .{ .text = entry[2] }, .{ .int = args.context.now },
        });
    }
}

fn applyPage(db: sqlite.Db, args: ApplyPage) anyerror!?AppliedPage {
    if (!try codes.exists(db, "SELECT 1 FROM peers WHERE id = ? AND url = ? AND public_key = ? AND revoked_at IS NULL", &.{
        .{ .text = args.peer.id }, .{ .text = args.peer.url }, .{ .text = args.peer.key },
    }) or try readCursor(db, args.cursor_key) != args.committed) return null;
    if (try codes.exists(db, "SELECT 1 FROM fed_dirty LIMIT 1", &.{})) try capture.flush(db, args.context);
    const high = try stage(db, args);
    var clock = try capture.Clock.load(db);
    var chat: apply_board.ChatChanges = .{ .arena = args.context.arena };
    var tasks: apply_board.TaskChanges = .{ .arena = args.context.arena };
    try db.exec("UPDATE fed_state SET value = '1' WHERE key = 'applying'");
    const changed = try drainPending(db, args, &clock, &chat, &tasks);
    try db.exec("UPDATE fed_state SET value = '0' WHERE key = 'applying'");
    if (args.lookahead) try codes.execute(db, "DELETE FROM fed_pending_copy WHERE peer_id = ? AND seq > ?", &.{
        .{ .text = args.peer.id }, .{ .int = args.committed },
    });
    if (try codes.exists(db,
        \\SELECT 1 FROM fed_pending_copy WHERE peer_id = ? GROUP BY peer_id
        \\HAVING COUNT(*) > ? OR SUM(COALESCE(length(CAST(data AS BLOB)),0)) > ?
    , &.{ .{ .text = args.peer.id }, .{ .int = max_pending_count }, .{ .int = max_pending_bytes } })) return error.FederationInboxFull;
    if (changed) {
        const stamp = try args.context.arena.alloc(u8, 19 + args.context.instance_id.len);
        try clock.save(db, args.context, stamp);
    }
    try adoptRecipientOrgs(db, args);
    if (args.lookahead and args.page.changes.len == args.limit and high > args.since) {
        try writeCursor(db, args.scan_key, high);
    } else {
        try codes.execute(db, "DELETE FROM fed_state WHERE key = ?", &.{.{ .text = args.scan_key }});
        if (!args.lookahead and high > args.committed) try writeCursor(db, args.cursor_key, high);
    }
    return .{ .high = high, .chat = chat.items.items, .tasks = tasks.items.items };
}

const Recipient = struct { topic: []const u8, user_id: []const u8 };
fn chatAudience(db: sqlite.Db, arena: Allocator, project_id: []const u8) ![]const Recipient {
    const stmt = try codes.prepared(db,
        \\SELECT m.org_id, m.user_id FROM members m JOIN users u ON u.id = m.user_id
        \\WHERE m.org_id IN (
        \\  SELECT org_id FROM projects WHERE id = ?1
        \\  UNION SELECT org_id FROM grants WHERE project_id = ?1
        \\)
    , &.{.{ .text = project_id }});
    defer stmt.finalize();
    var list: std.ArrayList(Recipient) = .empty;
    while (try stmt.step()) {
        const org_id = (try stmt.text(0)) orelse return error.CorruptRow;
        try list.append(arena, .{
            .topic = try std.fmt.allocPrint(arena, "org:{s}", .{org_id}),
            .user_id = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
        });
    }
    return list.items;
}

fn receivesChat(audience: []const Recipient, connection: topics.Info) bool {
    for (audience) |recipient| {
        if (std.mem.eql(u8, recipient.topic, connection.topic) and std.mem.eql(u8, recipient.user_id, connection.user_id)) return true;
    }
    return false;
}

fn publishChat(db: sqlite.Db, hub: *Hub, arena: Allocator, changes: []const apply_board.ChatChange) void {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    var project: ?[]const u8 = null;
    var audience: []const Recipient = &.{};
    for (changes) |event| {
        if (project == null or !std.mem.eql(u8, project.?, event.project_id)) {
            project = event.project_id;
            _ = scratch.reset(.retain_capacity);
            audience = chatAudience(db, scratch.allocator(), event.project_id) catch |err| failed: {
                std.log.warn("federation chat audience failed: {t}", .{err});
                break :failed &.{};
            };
        }
        if (audience.len == 0) continue;
        const nudge: topics.Nudge = if (event.message_id) |id| .{ .chat = .{
            .channel_id = event.channel_id,
            .message_id = id,
            .thread_root_id = event.thread_root_id,
            .deleted = event.deleted,
        } } else .chatChannels;
        _ = hub.registry.publishWhere(audience, receivesChat, nudge) catch |err| {
            std.log.warn("federation chat nudge failed: {t}", .{err});
        };
    }
}

fn publishTasks(db: sqlite.Db, hub: *Hub, arena: Allocator, changes: []const apply_board.TaskChange) void {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    for (changes) |event| {
        _ = scratch.reset(.retain_capacity);
        board.publishTaskLocked(db, scratch.allocator(), hub, event.project_id, event.task_id, event.kind);
    }
}

fn storePage(args: ApplyPage, db: sqlite.Db) anyerror!?AppliedPage {
    return applyPage(db, args);
}

fn commitAndPublish(db: sqlite.Db, args: ApplyPage) anyerror!?i64 {
    const applied = (try db.transaction(args, storePage)) orelse return null;
    if (args.hub) |hub| {
        publishChat(db, hub, args.context.arena, applied.chat);
        publishTasks(db, hub, args.context.arena, applied.tasks);
    }
    return applied.high;
}

fn writeCursor(db: sqlite.Db, key: []const u8, value: i64) !void {
    var buffer: [20]u8 = undefined;
    const next = try std.fmt.bufPrint(&buffer, "{d}", .{value});
    try codes.execute(db, "INSERT OR REPLACE INTO fed_state (key, value) VALUES (?, ?)", &.{ .{ .text = key }, .{ .text = next } });
}

const PendingNote = struct { arena: Allocator, peer_id: []const u8, after: i64 };

fn readPendingNote(db: sqlite.Db, args: PendingNote) !?client.Change {
    const stmt = try codes.prepared(db,
        \\SELECT seq, project_id, table_name, row_id, op, hlc, data
        \\FROM fed_pending_copy WHERE peer_id = ? AND seq > ? AND table_name = 'notes'
        \\ORDER BY seq LIMIT 1
    , &.{ .{ .text = args.peer_id }, .{ .int = args.after } });
    defer stmt.finalize();
    return if (try stmt.step()) try decodePending(args.arena, args.peer_id, stmt) else null;
}

const DropNote = struct { peer_id: []const u8, seq: i64 };

fn dropPendingNote(db: sqlite.Db, args: DropNote) !void {
    try codes.execute(db, "DELETE FROM fed_pending_copy WHERE peer_id = ? AND seq = ? AND table_name = 'notes'", &.{
        .{ .text = args.peer_id }, .{ .int = args.seq },
    });
}

fn drainNotes(app: *App, home: []const u8, instance_id: []const u8, peer: Peer, after: *i64, hub: ?*Hub) !void {
    var scratch = std.heap.ArenaAllocator.init(app.gpa);
    defer scratch.deinit();
    for (0..max_pending_count) |_| {
        try app.io.checkCancel();
        _ = scratch.reset(.retain_capacity);
        const arena = scratch.allocator();
        const row = (try codes.run(app, PendingNote{ .arena = arena, .peer_id = peer.id, .after = after.* }, readPendingNote)) orelse return;
        after.* = row.seq;
        const context: apply_note.Context = .{
            .arena = arena,
            .io = app.io,
            .home = home,
            .instance_id = instance_id,
            .peer_id = peer.id,
            .peer = .{ .url = peer.url, .public_key = peer.key },
        };
        const now = ids.nowMs(app.io);
        const result: anyerror!apply_note.Outcome = switch (row.op) {
            .put => if (note_revision.decodePeer(row, peer.id, now)) |rev| apply_note.apply(app, context, rev, hub) else .ignored,
            .del => if (note_revision.decodeDeletion(row, peer.id, now)) |tombstone| apply_note.applyDeletion(app, context, tombstone, hub) else .ignored,
        };
        const outcome = result catch |err| switch (err) {
            error.Canceled, error.OutOfMemory, error.PeerChanged => return err,
            else => {
                std.log.warn("federation note remains pending: {t}", .{err});
                continue;
            },
        };
        if (outcome == .waiting) continue;
        try codes.run(app, DropNote{ .peer_id = peer.id, .seq = row.seq }, dropPendingNote);
    }
}

fn pullPeer(app: *App, home: []const u8, arena: Allocator, own: identity.Identity, peer: Peer, max_pages: usize, hub: ?*Hub, replicate_notes: bool) !void {
    const key = try cursorKey(arena, peer.id);
    const scan_key = try std.fmt.allocPrint(arena, "{s}:lookahead", .{key});
    var cursor = try codes.run(app, key, readCursor);
    var scan = try codes.run(app, scan_key, readCursor);
    var lookahead = false;
    var limit: u16 = client.page_limit;
    var page_arena = std.heap.ArenaAllocator.init(arena);
    defer page_arena.deinit();
    var note_after: i64 = 0;
    if (replicate_notes) try drainNotes(app, home, own.instance_id, peer, &note_after, hub);
    for (0..max_pages) |_| {
        _ = page_arena.reset(.retain_capacity);
        const scratch = page_arena.allocator();
        const since = if (lookahead) scan else cursor;
        const page = client.fetchPeerPage(scratch, app, own, peer.id, .{ .url = peer.url, .public_key = peer.key }, since, limit, null) catch |err| switch (err) {
            error.BodyTooLarge => {
                if (limit == 1) return err;
                limit /= 2;
                continue;
            },
            else => return err,
        };
        if (page.changes.len > limit) return error.InvalidFederationPage;
        var request: ApplyPage = .{
            .context = .{ .arena = scratch, .io = app.io, .home = home, .instance_id = own.instance_id, .now = ids.nowMs(app.io) },
            .peer = peer,
            .cursor_key = key,
            .scan_key = scan_key,
            .committed = cursor,
            .since = since,
            .page = page,
            .limit = limit,
            .lookahead = lookahead,
            .hub = hub,
        };
        const next = (codes.run(app, request, commitAndPublish) catch |err| switch (err) {
            error.FederationInboxFull => more: {
                if (lookahead) return err;
                lookahead = true;
                if (scan > cursor) continue;
                request.lookahead = true;
                break :more try codes.run(app, request, commitAndPublish);
            },
            else => return err,
        }) orelse return;
        if (replicate_notes and !lookahead) try drainNotes(app, home, own.instance_id, peer, &note_after, hub);
        if (next == since or page.changes.len < limit) return;
        if (lookahead) {
            scan = next;
        } else {
            cursor = next;
            scan = 0;
        }
        limit = @min(client.page_limit, limit * 2);
    }
}

pub fn refresh(app: *App, home: []const u8, arena: Allocator, own: identity.Identity, peer_id: []const u8, peer: client.PeerSnapshot, hub: ?*Hub) !void {
    try pullPeer(app, home, arena, own, .{ .id = peer_id, .url = peer.url, .key = peer.public_key }, 1, hub, false);
}

fn round(app: *App, store: *keys.Store, home: []const u8, instance_id: *const [ids.uuid_len]u8, hub: *Hub) !bool {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const peers = try codes.run(app, alloc, activePeers);
    if (peers.len == 0) return true;
    const own = try identity.loadFromStore(store, alloc, instance_id);
    var all_ok = true;
    for (peers) |peer| {
        try app.io.checkCancel();
        var peer_arena = std.heap.ArenaAllocator.init(alloc);
        defer peer_arena.deinit();
        pullPeer(app, home, peer_arena.allocator(), own, peer, max_pages_per_round, hub, true) catch |err| {
            if (err == error.Canceled) return err;
            all_ok = false;
            std.log.warn("federation board pull failed: {t}", .{err});
        };
    }
    return all_ok;
}

pub fn loop(app: *App, store: *keys.Store, home: []const u8, instance_id: *const [ids.uuid_len]u8, hub: *Hub) void {
    var delay: i64 = interval_ms;
    while (true) {
        app.io.sleep(.fromMilliseconds(delay), .awake) catch return;
        const ok = round(app, store, home, instance_id, hub) catch |err| failed: {
            if (err == error.Canceled) return;
            std.log.warn("federation board replication stopped a round: {t}", .{err});
            break :failed false;
        };
        delay = if (ok) interval_ms else @min(60_000, delay * 2);
    }
}

fn testApplyPage(args: ApplyPage, db: sqlite.Db) !?i64 {
    return if (try applyPage(db, args)) |page| page.high else null;
}

fn testTaskChange(alloc: Allocator, seq: i64, id: []const u8, parent: ?[]const u8) !client.Change {
    const fields = .{
        .id = id,
        .org_id = "remote-org",
        .project_id = "project",
        .number = seq,
        .parent_id = parent,
        .title = id,
        .description = "",
        .status = "todo",
        .rank = seq,
        .assignee_id = null,
        .holder_id = null,
        .checked_out_at = null,
        .estimate_minutes = null,
        .created_by = "remote-member",
        .created_at = 1,
        .updated_at = 1,
    };
    const wire = try std.json.Stringify.valueAlloc(alloc, fields, .{});
    return .{
        .seq = seq,
        .projectId = "project",
        .table = "tasks",
        .rowId = id,
        .op = .put,
        .hlc = "0000000000050-0000-peer",
        .origin = "peer",
        .data = try std.json.parseFromSliceLeaky(std.json.Value, alloc, wire, .{}),
    };
}

test "federation board pull: cursor and blocked dependencies survive reopening SQLite" {
    const testing = std.testing;
    const migrate = @import("../db/migrate.zig");
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dir = try home.dir.realPathFileAlloc(testing.io, ".", alloc);
    const path = try std.fs.path.join(alloc, &.{ dir, "copy.db" });
    var args: ApplyPage = .{
        .context = .{ .arena = alloc, .io = testing.io, .home = dir, .instance_id = "local", .now = 51 },
        .peer = .{ .id = "peer", .url = "http://localhost:1234", .key = "test-key" },
        .cursor_key = try cursorKey(alloc, "peer"),
        .scan_key = "board-lookahead",
        .committed = 0,
        .since = 0,
        .page = .{ .changes = &.{try testTaskChange(alloc, 11, "child", "parent")}, .next = 900 },
        .limit = client.page_limit,
    };
    {
        const db = try sqlite.Db.open(alloc, path);
        defer db.close();
        _ = try migrate.run(db, &migrate.embedded);
        try db.exec(
            \\UPDATE fed_state SET value = '1' WHERE key = 'applying';
            \\INSERT INTO peers (id, name, url, public_key, paired_at) VALUES ('peer','Peer','http://localhost:1234','test-key',1);
            \\INSERT INTO orgs (id,slug,name,created_at,home_instance,origin_instance) VALUES ('remote-org','remote','Remote',1,'peer','peer');
            \\INSERT INTO projects (id,org_id,key,name,created_at,home_instance,origin_instance) VALUES ('project','remote-org','RP','Project',1,'peer','peer');
            \\UPDATE fed_state SET value = '0' WHERE key = 'applying';
        );
        try testing.expectEqual(@as(?i64, 11), try db.transaction(args, testApplyPage));
        try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_pending_copy WHERE row_id = 'child'", &.{}));
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM tasks WHERE id = 'child'", &.{}));
        args.committed = 11;
        args.since = 11;
        args.lookahead = true;
        args.limit = 1;
        args.page = .{ .changes = &.{try testTaskChange(alloc, 12, "skipped-child", "parent")}, .next = 12 };
        try testing.expectEqual(@as(?i64, 12), try db.transaction(args, testApplyPage));
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM fed_pending_copy WHERE row_id = 'skipped-child'", &.{}));
    }
    const db = try sqlite.Db.open(alloc, path);
    defer db.close();
    args.committed = try readCursor(db, args.cursor_key);
    args.since = try readCursor(db, args.scan_key);
    const parent_row = try testTaskChange(alloc, 13, "parent", null);
    args.page = .{ .changes = &.{parent_row}, .next = 0 };
    args.limit = client.page_limit;
    try testing.expectEqual(@as(i64, 11), args.committed);
    try testing.expectEqual(@as(i64, 12), args.since);
    try testing.expectEqual(@as(?i64, 13), try db.transaction(args, testApplyPage));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM tasks WHERE id = 'child' AND parent_id = 'parent'", &.{}));
    try testing.expectEqual(@as(i64, 11), try readCursor(db, args.cursor_key));
    try testing.expectEqual(@as(i64, 0), try readCursor(db, args.scan_key));
    args.lookahead = false;
    args.since = args.committed;
    args.page = .{ .changes = &.{ try testTaskChange(alloc, 12, "skipped-child", "parent"), parent_row }, .next = 13 };
    try testing.expectEqual(@as(?i64, 13), try db.transaction(args, testApplyPage));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM tasks WHERE id = 'skipped-child' AND parent_id = 'parent'", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM fed_dirty WHERE table_name = 'tasks'", &.{}));
    args.since = 13;
    args.committed = args.since;
    args.page = .{ .changes = &.{try testTaskChange(alloc, 14, "retry-task", "parent")}, .next = 14 };
    try db.exec("CREATE TRIGGER reject_copy_task BEFORE INSERT ON tasks WHEN NEW.id = 'retry-task' BEGIN SELECT RAISE(ABORT, 'fixture'); END");
    try testing.expectError(error.Constraint, db.transaction(args, testApplyPage));
    try testing.expectEqual(@as(i64, 13), try readCursor(db, args.cursor_key));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM fed_pending_copy", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM tasks WHERE id = 'retry-task'", &.{}));
    try db.exec("DROP TRIGGER reject_copy_task");
    try testing.expectEqual(@as(?i64, 14), try db.transaction(args, testApplyPage));
    args.since = 14;
    args.committed = args.since;
    args.page = .{ .changes = &.{try testTaskChange(alloc, 15, "revoked-task", null)}, .next = 15 };
    try db.exec("UPDATE peers SET revoked_at = 52 WHERE id = 'peer'");
    try testing.expectEqual(@as(?i64, null), try db.transaction(args, testApplyPage));
    try testing.expectEqual(@as(i64, 14), try readCursor(db, args.cursor_key));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM tasks WHERE id = 'revoked-task'", &.{}));
}
