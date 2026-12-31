const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const vault = @import("../memory/vault.zig");

pub const Context = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    instance_id: []const u8,
    now: i64,
};

const max_page_bytes = 16 * 1024 * 1024;
const hlc_prefix_len = 19;

pub const Table = enum { orgs, members, projects, grants, tasks, task_deps, comments, channels, messages, notes };

pub fn columns(comptime table: Table) []const []const u8 {
    return switch (table) {
        .orgs => &.{ "id", "slug", "name", "home_instance" },
        .members => &.{ "id", "org_id", "kind", "handle", "display_name", "role" },
        .projects => &.{ "id", "org_id", "key", "name", "home_instance", "created_at" },
        .grants => &.{ "id", "project_id", "org_id", "permission", "created_at" },
        .tasks => &.{
            "id",         "org_id",         "project_id",       "number",     "parent_id",
            "title",      "description",    "status",           "rank",       "assignee_id",
            "holder_id",  "checked_out_at", "estimate_minutes", "created_by", "created_at",
            "updated_at",
        },
        .task_deps => &.{ "task_id", "depends_on" },
        .comments => &.{ "id", "task_id", "author_id", "body", "created_at" },
        .channels => &.{ "id", "org_id", "kind", "name", "project_id", "created_at" },
        .messages => &.{ "id", "channel_id", "thread_root_id", "author_id", "body", "created_at", "edited_at" },
        .notes => &.{
            "id",         "disk",    "scope",   "org_id", "project_id", "type",      "title", "tags",
            "confidence", "created", "updated", "hash",   "slug",       "title_key",
        },
    };
}

pub fn predicate(comptime table: Table) []const u8 {
    return if (table == .task_deps) "task_id = ? AND depends_on = ?" else "id = ?";
}

const scoped_local_member =
    \\  (m.origin_instance IS NULL OR m.origin_instance = :instance)
    \\  AND CASE m.kind WHEN 'human' THEN m.user_id ELSE m.agent_id END NOT GLOB 'remote:*'
    \\  AND EXISTS (SELECT 1 FROM fed_scope s WHERE s.project_id = p.id AND s.org_id = m.org_id)
;

const wire_message_author =
    \\CASE WHEN EXISTS (SELECT 1 FROM channels ch JOIN projects p ON p.id = ch.project_id
    \\  WHERE ch.id = messages.channel_id AND p.home_instance IS NULL
    \\    AND NOT EXISTS (SELECT 1 FROM members m WHERE m.id = messages.author_id AND
    \\
++ scoped_local_member ++ ")) THEN NULL ELSE author_id END";

fn rowQuery(comptime table: Table) []const u8 {
    var data: []const u8 = "";
    var org: []const u8 = "NULL";
    for (columns(table)) |column| {
        const value = if (std.mem.eql(u8, column, "home_instance"))
            "COALESCE(home_instance, ?), "
        else if (std.mem.eql(u8, column, "rank") or std.mem.eql(u8, column, "confidence"))
            "CASE WHEN abs(" ++ column ++ ") <= 1.7976931348623157e308 THEN " ++ column ++ " END, "
        else if (table == .messages and std.mem.eql(u8, column, "author_id"))
            wire_message_author ++ ", "
        else
            column ++ ", ";
        data = data ++ "'" ++ column ++ "', " ++ value;
        if (std.mem.eql(u8, column, "org_id")) org = "org_id";
    }
    const path = if (table == .notes) ", project_id, disk, hash" else ", NULL, NULL, NULL";
    const filter = switch (table) {
        .channels => " AND kind = 'project'",
        .notes => " AND scope = 'project'",
        else => "",
    };
    return "SELECT json_object(" ++ data[0 .. data.len - 2] ++ "), " ++ org ++ path ++
        " FROM " ++ @tagName(table) ++ " WHERE " ++ predicate(table) ++ filter;
}

pub const Clock = struct {
    ms: u64 = 0,
    counter: u16 = 0,

    pub fn load(db: sqlite.Db) !Clock {
        const stmt = try db.prepare("SELECT value FROM fed_state WHERE key = 'hlc'");
        defer stmt.finalize();
        if (!try stmt.step()) return .{};
        return parse((try stmt.text(0)) orelse return error.InvalidFederationClock);
    }

    pub fn parse(value: []const u8) !Clock {
        if (value.len < 20 or value[13] != '-' or value[18] != '-') return error.InvalidFederationClock;
        for (value[0..13]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidFederationClock;
        for (value[14..18]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidFederationClock;
        return .{ .ms = try std.fmt.parseInt(u64, value[0..13], 10), .counter = try std.fmt.parseInt(u16, value[14..18], 10) };
    }

    fn advance(clock: *Clock, wall_ms: i64) void {
        const ms = std.math.cast(u64, wall_ms) orelse 0;
        if (ms > clock.ms) {
            clock.* = .{ .ms = ms };
        } else if (clock.counter == 9999) {
            clock.* = .{ .ms = clock.ms + 1 };
        } else {
            clock.counter += 1;
        }
    }

    pub fn receive(clock: *Clock, seen: Clock, wall_ms: i64) void {
        const wall = std.math.cast(u64, wall_ms) orelse 0;
        const ms = @max(clock.ms, seen.ms, wall);
        if (ms > clock.ms and ms > seen.ms) {
            clock.* = .{ .ms = ms };
            return;
        }
        const counter = @max(if (ms == clock.ms) clock.counter else 0, if (ms == seen.ms) seen.counter else 0);
        clock.* = if (counter == 9999) .{ .ms = ms + 1 } else .{ .ms = ms, .counter = counter + 1 };
    }

    fn format(clock: Clock, instance_id: []const u8, buffer: []u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "{d:0>13}-{d:0>4}-{s}", .{ clock.ms, clock.counter, instance_id });
    }

    pub fn save(clock: Clock, db: sqlite.Db, args: Context, buffer: []u8) !void {
        try codes.execute(db, "INSERT OR REPLACE INTO fed_state (key, value) VALUES ('hlc', ?)", &.{.{ .text = try clock.format(args.instance_id, buffer) }});
    }
};

const Key = struct {
    id: []const u8,
    other: ?[]const u8,

    fn parse(table: Table, id: []const u8) !Key {
        var parts = std.mem.splitScalar(u8, id, ':');
        const first = parts.first();
        const other = parts.next();
        if ((table == .task_deps) != (other != null) or parts.next() != null) return error.InvalidFederationRowId;
        return .{ .id = first, .other = other };
    }
};

fn selectRow(db: sqlite.Db, table: Table, key: Key, instance_id: []const u8) !sqlite.Stmt {
    const sql = switch (table) {
        inline else => |tag| comptime rowQuery(tag),
    };
    const first: codes.Param = .{ .text = key.id };
    const params: []const codes.Param = switch (table) {
        .orgs, .projects, .messages => &.{ .{ .text = instance_id }, first },
        .task_deps => &.{ first, .{ .text = key.other.? } },
        else => &.{first},
    };
    return codes.prepared(db, sql, params);
}

fn stampRow(db: sqlite.Db, table: Table, key: Key, hlc: []const u8, instance_id: []const u8) !void {
    const sql = switch (table) {
        inline else => |tag| comptime "UPDATE " ++ @tagName(tag) ++ " SET hlc = ?, origin_instance = ? WHERE " ++ predicate(tag),
    };
    const params = [_]codes.Param{ .{ .text = hlc }, .{ .text = instance_id }, .{ .text = key.id }, codes.Param.opt(key.other) };
    try codes.execute(db, sql, params[0..if (key.other == null) 3 else 4]);
}

fn noteBody(args: Context, row: sqlite.Stmt, project_id: []const u8) !?[]const u8 {
    const disk = (try row.text(3)) orelse return null;
    const org = (try row.text(1)) orelse return null;
    const project = (try row.text(2)) orelse return null;
    const location = vault.locate(disk) orelse return null;
    if (location != .project or !std.mem.eql(u8, org, location.project.org) or
        !std.mem.eql(u8, project, location.project.project) or !std.mem.eql(u8, project, project_id)) return null;
    const bytes = (try vault.readLimited(args.io, args.arena, args.home, disk, .limited(max_page_bytes))) orelse return null;
    const hash = (try row.text(4)) orelse return null;
    if (!vault.matchesHash(bytes, hash)) return null;
    return try utf8Text(args.arena, bytes);
}

fn utf8Text(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const first = bytes[i];
        const width: usize = switch (first) {
            0...0x7f => 1,
            0xc2...0xdf => 2,
            0xe0...0xef => 3,
            0xf0...0xf4 => 4,
            else => 0,
        };
        var len: usize = 1;
        while (len < width and i + len < bytes.len) : (len += 1) {
            const min: u8 = if (len != 1) 0x80 else switch (first) {
                0xe0 => 0xa0,
                0xf0 => 0x90,
                else => 0x80,
            };
            const max: u8 = if (len != 1) 0xbf else switch (first) {
                0xed => 0x9f,
                0xf4 => 0x8f,
                else => 0xbf,
            };
            if (bytes[i + len] < min or bytes[i + len] > max) break;
        }
        try text.appendSlice(arena, if (width == len) bytes[i..][0..len] else "\xef\xbf\xbd");
        i += len;
    }
    return text.toOwnedSlice(arena);
}

const capture_sql =
    "INSERT INTO fed_changes (project_id, table_name, row_id, op, hlc, origin_instance, data) " ++
    "VALUES (?, ?, ?, ?, ?, ?, ?)";

const unpublished_member_filter =
    \\  AND p.home_instance IS NULL
    \\  AND
    \\
++ scoped_local_member ++
    \\
    \\  AND COALESCE((SELECT c.op FROM fed_changes c
    \\                WHERE c.project_id = p.id AND c.table_name = 'members' AND c.row_id = m.id
    \\                ORDER BY c.seq DESC LIMIT 1), 'del') = 'del'
    \\ORDER BY m.id
;

fn emitReferencedMembers(db: sqlite.Db, args: Context, table: Table, row_id: []const u8, project_id: []const u8, clock: *Clock, stamp: []u8) !void {
    const sql = switch (table) {
        .tasks =>
        \\SELECT m.id FROM tasks t
        \\JOIN projects p ON p.id = t.project_id
        \\JOIN members m ON m.id IN (t.assignee_id, t.holder_id)
        \\WHERE t.id = ?1 AND p.id = ?2
        \\
        ++ unpublished_member_filter,
        .messages =>
        \\SELECT m.id FROM messages x
        \\JOIN channels ch ON ch.id = x.channel_id
        \\JOIN projects p ON p.id = ch.project_id
        \\JOIN members m ON m.id = x.author_id
        \\WHERE x.id = ?1 AND p.id = ?2
        \\
        ++ unpublished_member_filter,
        else => return,
    };
    const needed = try codes.prepared(db, sql, &.{ .{ .text = row_id }, .{ .text = project_id }, .{ .text = args.instance_id } });
    defer needed.finalize();
    while (try needed.step()) {
        const member_id = (try needed.text(0)) orelse return error.CorruptFederationRow;
        const key: Key = .{ .id = member_id, .other = null };
        const row = try selectRow(db, .members, key, args.instance_id);
        defer row.finalize();
        if (!try row.step()) return error.CorruptFederationRow;
        const data = (try row.text(0)) orelse return error.CorruptFederationRow;
        clock.advance(args.now);
        const hlc = try clock.format(args.instance_id, stamp);
        try stampRow(db, .members, key, hlc, args.instance_id);
        try codes.execute(db, "DELETE FROM fed_tombstones WHERE table_name = 'members' AND row_id = ?", &.{.{ .text = member_id }});
        try codes.execute(db, capture_sql, &.{
            .{ .text = project_id }, .{ .text = "members" },        .{ .text = member_id }, .{ .text = "put" },
            .{ .text = hlc },        .{ .text = args.instance_id }, .{ .text = data },
        });
    }
}

fn notePayload(db: sqlite.Db, data: []const u8, body: []const u8) !sqlite.Stmt {
    return codes.prepared(db, "SELECT json_set(?, '$.body', ?)", &.{ .{ .text = data }, .{ .text = body } });
}

fn fitsNotePage(data_len: usize, project_id: []const u8, row_id: []const u8, instance_id: []const u8) bool {
    const fixed = "{\"changes\":[{\"seq\":9223372036854775807,\"projectId\":\"\",\"table\":\"notes\",\"rowId\":\"\",\"op\":\"put\",\"hlc\":\"\",\"origin\":\"\",\"data\":" ++
        "}],\"next\":9223372036854775807}";
    const variable = project_id.len +| row_id.len +| hlc_prefix_len +| (instance_id.len *| 2);
    return data_len +| fixed.len +| (variable *| 6) <= max_page_bytes;
}

fn emit(db: sqlite.Db, args: Context, table: Table, dirty: sqlite.Stmt, clock: *Clock, stamp: []u8) !bool {
    const row_id = (try dirty.text(0)) orelse return error.CorruptFederationRow;
    const key = try Key.parse(table, row_id);
    const row = try selectRow(db, table, key, args.instance_id);
    defer row.finalize();
    const present = try row.step();
    const org_id = if (table == .orgs) row_id else if (present) try row.text(1) else null;
    const project_hint = try dirty.text(1);
    const project_id = if (project_hint) |id| if (id.len > 0) id else null else null;
    const targets = try codes.prepared(
        db,
        "SELECT ?1 AS project_id WHERE ?1 IS NOT NULL " ++
            "UNION ALL SELECT project_id FROM fed_scope WHERE ?1 IS NULL AND org_id = ?2",
        &.{ codes.Param.opt(project_id), codes.Param.opt(org_id) },
    );
    defer targets.finalize();
    if (!try targets.step()) return true;
    const metadata = if (present) try row.text(0) else null;
    const note = if (present and table == .notes) blk: {
        const body = (try noteBody(args, row, project_id orelse return false)) orelse return false;
        break :blk try notePayload(db, metadata orelse return error.CorruptFederationRow, body);
    } else null;
    defer if (note) |stmt| stmt.finalize();
    const data = if (note) |stmt| blk: {
        if (!try stmt.step()) return error.CorruptFederationRow;
        const payload = (try stmt.text(0)) orelse return error.CorruptFederationRow;
        if (!fitsNotePage(payload.len, project_id.?, row_id, args.instance_id)) return false;
        break :blk payload;
    } else metadata;

    if (present) {
        if (project_id) |target| try emitReferencedMembers(db, args, table, row_id, target, clock, stamp);
    }
    clock.advance(args.now);
    const hlc = try clock.format(args.instance_id, stamp);
    const table_row = [_]codes.Param{ .{ .text = @tagName(table) }, .{ .text = row_id } };
    if (present) {
        try stampRow(db, table, key, hlc, args.instance_id);
        try codes.execute(db, "DELETE FROM fed_tombstones WHERE table_name = ? AND row_id = ?", &table_row);
    } else {
        try codes.execute(db, "INSERT OR REPLACE INTO fed_tombstones (table_name, row_id, hlc, origin_instance) VALUES (?, ?, ?, ?)", &(table_row ++ [2]codes.Param{ .{ .text = hlc }, .{ .text = args.instance_id } }));
    }
    while (true) {
        const target = (try targets.text(0)) orelse return error.CorruptFederationRow;
        try codes.execute(db, capture_sql, &.{
            .{ .text = target }, table_row[0],                  table_row[1],          .{ .text = if (present) "put" else "del" },
            .{ .text = hlc },    .{ .text = args.instance_id }, codes.Param.opt(data),
        });
        if (!try targets.step()) return true;
    }
}

const ready =
    \\(table_name <> 'notes' OR (
    \\  NOT EXISTS (SELECT 1 FROM pending_note_creates p WHERE p.note_id = fed_dirty.row_id
    \\      OR p.disk = (SELECT disk FROM notes WHERE id = fed_dirty.row_id))
    \\  AND NOT EXISTS (SELECT 1 FROM pending_note_updates p WHERE p.note_id = fed_dirty.row_id
    \\      OR p.disk = (SELECT disk FROM notes WHERE id = fed_dirty.row_id))
    \\))
;

pub fn flush(db: sqlite.Db, args: Context) !void {
    if (!db.inTransaction()) return error.FederationCaptureRequiresTransaction;
    var clock = try Clock.load(db);
    const stamp = try args.arena.alloc(u8, hlc_prefix_len + args.instance_id.len);
    var row_arena = std.heap.ArenaAllocator.init(args.arena);
    defer row_arena.deinit();
    var row_args = args;
    row_args.arena = row_arena.allocator();
    var handled_notes: std.ArrayList(i64) = .empty;
    defer handled_notes.deinit(args.arena);
    try db.exec("UPDATE fed_state SET value = '1' WHERE key = 'applying'");
    for (std.enums.values(Table)) |table| {
        const dirty = try codes.prepared(db, "SELECT row_id, project_id, rowid FROM fed_dirty WHERE table_name = ? AND " ++ ready ++ " ORDER BY rowid", &.{.{ .text = @tagName(table) }});
        defer dirty.finalize();
        while (try dirty.step()) {
            _ = row_arena.reset(.retain_capacity);
            if (try emit(db, row_args, table, dirty, &clock, stamp) and table == .notes)
                try handled_notes.append(args.arena, dirty.int(2));
        }
    }
    try db.exec("DELETE FROM fed_dirty WHERE table_name <> 'notes'");
    const discard = try db.prepare("DELETE FROM fed_dirty WHERE rowid = ?");
    defer discard.finalize();
    for (handled_notes.items) |row_id| {
        try discard.bindInt(1, row_id);
        _ = try discard.step();
        try discard.reset();
    }
    try db.exec("UPDATE fed_state SET value = '0' WHERE key = 'applying'");
    try clock.save(db, args, stamp);
}

test "feed capture retries a stale note without stamping or discarding it" {
    const testing = std.testing;
    const migrate = @import("../db/migrate.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const db = try sqlite.Db.open(alloc, ":memory:");
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);

    const vault_path = "memory/orgs/org/projects/project";
    const file = vault_path ++ "/note.md";
    try fixture.dir.createDirPath(testing.io, vault_path);
    try fixture.dir.writeFile(testing.io, .{ .sub_path = file, .data = "stale" });
    try db.exec(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at, home_instance)
        \\VALUES ('project', 'org', 'PR', 'Project', 1, 'peer');
    );
    const good = "indexed text";
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(good, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try codes.execute(db,
        \\INSERT INTO notes (id, disk, scope, org_id, project_id, type, title, tags, created, updated, hash, slug, title_key)
        \\VALUES ('note', 'orgs/org/projects/project/note.md', 'project', 'org', 'project', 'knowledge', 'Note', '[]', 1, 1, ?, 'note', 'note')
    , &.{.{ .text = &hex }});

    const context: Context = .{
        .arena = alloc,
        .io = testing.io,
        .home = try fixture.dir.realPathFileAlloc(testing.io, ".", alloc),
        .instance_id = "instance",
        .now = 122,
    };
    const transactional = struct {
        fn capture(args: Context, database: sqlite.Db) !void {
            try flush(database, args);
        }
    }.capture;

    try db.transaction(context, transactional);
    try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_dirty WHERE table_name = 'notes' AND row_id = 'note'", &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE id = 'note' AND hlc IS NULL AND origin_instance IS NULL", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM fed_changes WHERE table_name = 'notes'", &.{}));

    try fixture.dir.writeFile(testing.io, .{ .sub_path = file, .data = good });
    try db.transaction(context, transactional);
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM fed_dirty", &.{}));
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM fed_changes
        \\WHERE table_name = 'notes' AND row_id = 'note' AND op = 'put' AND json_extract(data, '$.body') = ?
    , &.{.{ .text = good }}));

    try db.exec("DELETE FROM notes WHERE id = 'note'");
    try db.transaction(context, transactional);
    try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_changes WHERE table_name = 'notes' AND row_id = 'note' AND op = 'del' AND data IS NULL", &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_tombstones WHERE table_name = 'notes' AND row_id = 'note'", &.{}));
}

test "feed capture counts escaped note bytes and the one-row feed envelope" {
    const testing = std.testing;
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    defer db.close();
    const raw = try testing.allocator.alloc(u8, max_page_bytes / 6);
    defer testing.allocator.free(raw);
    @memset(raw, 1);
    const escaped = try notePayload(db, "{\"id\":\"note\"}", raw);
    defer escaped.finalize();
    try testing.expect(try escaped.step());
    const encoded = (try escaped.text(0)).?;
    try testing.expect(encoded.len > max_page_bytes);
    try testing.expect(!fitsNotePage(encoded.len, "project", "note", "instance"));
    try testing.expect(!fitsNotePage(max_page_bytes - 1, "project", "note", "instance"));
    try testing.expect(fitsNotePage(64, "project", "note", "instance"));
}

test "feed capture emits newly referenced local task and chat members only in their project" {
    const testing = std.testing;
    const migrate = @import("../db/migrate.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const db = try sqlite.Db.open(alloc, ":memory:");
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec(
        \\UPDATE fed_state SET value = '1' WHERE key = 'applying';
        \\INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES
        \\  ('owner', 'owner', 'Owner', 1, NULL), ('grantee', 'grantee', 'Grantee', 1, 'peer'),
        \\  ('outside', 'outside', 'Outside', 1, NULL);
        \\INSERT INTO projects (id, org_id, key, name, created_at, home_instance) VALUES
        \\  ('project', 'owner', 'P', 'Home Project', 1, NULL), ('other', 'owner', 'O', 'Other Project', 1, NULL),
        \\  ('copy', 'grantee', 'C', 'Copy', 1, 'peer');
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
        \\  ('share', 'project', 'grantee', 'write', 'local', 1), ('other-share', 'other', 'grantee', 'read', 'local', 1);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at, origin_instance) VALUES
        \\  ('holder', 'owner', 'human', 'local-holder', 'holder', 'Holder', 'member', 1, NULL),
        \\  ('assignee', 'grantee', 'human', 'local-assignee', 'assignee', 'Assignee', 'member', 1, 'self'),
        \\  ('reverse', 'grantee', 'human', 'remote:reverse', 'reverse', 'Reverse', 'member', 1, 'peer'),
        \\  ('author', 'owner', 'human', 'local-author', 'author', 'Author', 'member', 1, NULL),
        \\  ('stranger', 'outside', 'human', 'local-stranger', 'stranger', 'Stranger', 'member', 1, NULL);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, holder_id, created_by, created_at, updated_at) VALUES
        \\  ('task', 'owner', 'project', 1, 'Task', 'todo', 1, 'assignee', 'holder', 'holder', 1, 1),
        \\  ('copy-task', 'grantee', 'copy', 1, 'Copy Task', 'todo', 1, 'assignee', 'reverse', 'reverse', 1, 1),
        \\  ('foreign-refs', 'owner', 'project', 2, 'Other Task', 'todo', 1, 'stranger', 'reverse', 'holder', 1, 1);
        \\INSERT INTO fed_changes (project_id, table_name, row_id, op, hlc, origin_instance)
        \\VALUES ('project', 'members', 'assignee', 'del', '0000000000001-0000-self', 'self');
        \\INSERT INTO channels (id, org_id, kind, name, project_id, created_at) VALUES
        \\  ('project-chat', 'owner', 'project', 'Project', 'project', 1),
        \\  ('org-chat', 'owner', 'org', 'Organization', NULL, 1),
        \\  ('copy-chat', 'grantee', 'project', 'Copy', 'copy', 1);
        \\UPDATE fed_state SET value = '0' WHERE key = 'applying';
        \\INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at) VALUES
        \\  ('private', 'org-chat', NULL, 'author', 'Private', 2),
        \\  ('copy-post', 'copy-chat', NULL, 'assignee', 'Copy post', 2),
        \\  ('post', 'project-chat', NULL, 'author', 'Project post', 2);
        \\INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at)
        \\VALUES ('reply', 'project-chat', 'post', 'author', 'Reply', 3);
        \\UPDATE tasks SET updated_at = 2;
    );
    const context: Context = .{ .arena = alloc, .io = testing.io, .home = ".", .instance_id = "self", .now = 200 };
    const transactional = struct {
        fn capture(args: Context, database: sqlite.Db) !void {
            try flush(database, args);
        }
    }.capture;
    try db.transaction(context, transactional);
    try db.exec("UPDATE tasks SET updated_at = 3 WHERE id = 'task'");
    try db.transaction(context, transactional);
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM fed_changes AS task WHERE task.project_id = 'project' AND task.table_name = 'tasks' AND task.row_id = 'task'
        \\AND (SELECT COUNT(*) FROM fed_changes AS seat WHERE seat.table_name = 'members' AND seat.op = 'put'
        \\     AND seat.project_id = task.project_id AND seat.row_id IN ('holder', 'assignee') AND seat.seq < task.seq) = 2
        \\AND (SELECT COUNT(*) FROM fed_changes WHERE table_name = 'members' AND op = 'put') = 3
    , &.{}));
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM fed_changes AS seat WHERE seat.project_id = 'project' AND seat.table_name = 'members' AND seat.row_id = 'author'
        \\AND seat.op = 'put' AND (SELECT COUNT(*) FROM fed_changes AS message WHERE message.project_id = seat.project_id
        \\    AND message.table_name = 'messages' AND message.row_id IN ('post', 'reply') AND message.seq > seat.seq) = 2
        \\AND NOT EXISTS (SELECT 1 FROM fed_changes WHERE table_name = 'messages' AND row_id = 'private')
    , &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM members WHERE id = 'reverse' AND origin_instance = 'peer' AND hlc IS NULL", &.{}));
}
