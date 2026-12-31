const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const repo = @import("repo.zig");

pub const NewNote = struct {
    id: []const u8,
    disk: []const u8,
    scope: repo.Scope,
    org_id: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
    member_id: ?[]const u8 = null,
    note_type: repo.NoteType,
    title: []const u8,
    tags: []const []const u8,
    source_agent: ?[]const u8 = null,
    confidence: ?f64 = null,
    created: i64,
    updated: i64,
    hash: []const u8,
    slug: []const u8,
    title_key: []const u8,
    body: []const u8,
    links: []const []const u8,
    audit: ?CreateAudit = null,
};

pub const CreateAudit = struct {
    id: []const u8,
    org_id: ?[]const u8,
    actor: []const u8,
    member_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    after_text: []const u8,
    at: i64,
    revert: bool = false,
};

pub fn insertInTransaction(db: sqlite.Db, allocator: std.mem.Allocator, note: NewNote) !i64 {
    if (!db.inTransaction()) return error.TransactionRequired;
    const audit = note.audit orelse return error.InvalidIntent;
    const seq = try insertIndex(db, allocator, note, null);
    try codes.execute(db,
        \\INSERT INTO note_writes (id, note_id, disk, org_id, op, actor, member_id, run_id,
        \\  before_text, after_text, before_hash, after_hash, at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, NULL, ?, ?)
    , &.{
        .{ .text = audit.id },
        .{ .text = note.id },
        .{ .text = note.disk },
        .opt(audit.org_id),
        .{ .text = if (audit.revert) "revert" else "create" },
        .{ .text = audit.actor },
        .opt(audit.member_id),
        .opt(audit.run_id),
        .{ .text = audit.after_text },
        .{ .text = note.hash },
        .{ .int = audit.at },
    });
    return seq;
}

const Stamp = struct { origin: []const u8, hlc: []const u8 };

pub fn insertReplicaInTransaction(db: sqlite.Db, allocator: std.mem.Allocator, note: NewNote, origin: []const u8, hlc: []const u8) !i64 {
    if (!db.inTransaction()) return error.TransactionRequired;
    if (note.audit != null) return error.InvalidIntent;
    const resume_capture = try codes.touched(
        db,
        "UPDATE fed_state SET value = '1' WHERE key = 'applying' AND value = '0' RETURNING 1",
        &.{},
    ) != 0;
    const seq = try insertIndex(db, allocator, note, .{ .origin = origin, .hlc = hlc });
    if (resume_capture) try db.exec("UPDATE fed_state SET value = '0' WHERE key = 'applying'");
    return seq;
}

fn insertIndex(db: sqlite.Db, allocator: std.mem.Allocator, note: NewNote, stamp: ?Stamp) !i64 {
    const tags_json = try std.json.Stringify.valueAlloc(allocator, note.tags, .{});
    defer allocator.free(tags_json);
    const tags_text = try std.mem.join(allocator, " ", note.tags);
    defer allocator.free(tags_text);

    const seq = try insertNote(db, note, tags_json, stamp);
    for (note.links) |target| {
        try codes.execute(db, "INSERT INTO note_links (src_id, target) VALUES (?, ?) ON CONFLICT(src_id, target) DO NOTHING", &.{ .{ .text = note.id }, .{ .text = target } });
    }
    try codes.execute(db, "INSERT INTO notes_fts (rowid, title, body, tags) VALUES (?, ?, ?, ?)", &.{
        .{ .int = seq },
        .{ .text = note.title },
        .{ .text = note.body },
        .{ .text = tags_text },
    });
    return seq;
}

fn insertNote(db: sqlite.Db, note: NewNote, tags_json: []const u8, stamp: ?Stamp) !i64 {
    const columns =
        \\INSERT INTO notes (id, disk, scope, org_id, project_id, member_id, type, title, tags,
        \\  source_agent, created, updated, hash, slug, title_key, confidence
    ;
    const values = ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?";
    const params = [_]codes.Param{
        .{ .text = note.id },
        .{ .text = note.disk },
        .{ .text = @tagName(note.scope) },
        .opt(note.org_id),
        .opt(note.project_id),
        .opt(note.member_id),
        .{ .text = @tagName(note.note_type) },
        .{ .text = note.title },
        .{ .text = tags_json },
        .opt(note.source_agent),
        .{ .int = note.created },
        .{ .int = note.updated },
        .{ .text = note.hash },
        .{ .text = note.slug },
        .{ .text = note.title_key },
        .none,
    };
    const stmt = if (stamp) |remote|
        try codes.prepared(db, columns ++ ", origin_instance, hlc" ++ values ++ ", ?, ?) RETURNING seq", &(params ++ [2]codes.Param{ .{ .text = remote.origin }, .{ .text = remote.hlc } }))
    else
        try codes.prepared(db, columns ++ values ++ ") RETURNING seq", &params);
    defer stmt.finalize();
    if (note.confidence) |value| try stmt.bindReal(16, value);
    if (!try stmt.step()) return error.Step;
    const seq = stmt.int(0);
    if (try stmt.step()) return error.Step;
    return seq;
}

const testing = std.testing;
const sample: NewNote = .{
    .id = "note-id",
    .disk = "global/manual.md",
    .scope = .global,
    .note_type = .howto,
    .title = "Deployment manual",
    .tags = &.{ "releases", "with \"quotes\"" },
    .source_agent = "writer",
    .confidence = 0.75,
    .created = 0,
    .updated = 1234,
    .hash = "redacted-file-hash",
    .slug = "manual",
    .title_key = "deployment manual",
    .body = "# Deployment manual\nCanaries use [REDACTED]. See [[Rollout]].",
    .links = &.{ "rollout", "monitoring", "rollout" },
    .audit = .{
        .id = "write-id",
        .org_id = "writer-org",
        .actor = "writer",
        .member_id = "writer-member",
        .run_id = "writer-run",
        .after_text = "---\ntype: howto\n---\n# Deployment manual\nCanaries use [REDACTED]. See [[Rollout]].",
        .at = 9876,
    },
};

fn fixtureDb() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec("CREATE TABLE orgs (id TEXT PRIMARY KEY)");
    try db.exec(@embedFile("migration_025"));
    return db;
}

fn insertFixture(note: NewNote, db: sqlite.Db) !i64 {
    return insertInTransaction(db, testing.allocator, note);
}

test "vault create index materializes note reads, FTS, links and audit" {
    const db = try fixtureDb();
    defer db.close();
    try testing.expectError(error.TransactionRequired, insertFixture(sample, db));
    const seq = try db.transaction(sample, insertFixture);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const found = try repo.listForAgent(db, alloc, "writer-org", .{ .text = "canaries", .tag = "releases" }, .{
        .member_id = "writer-member",
        .project_ids_json = "[]",
    }, null);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings(sample.body, found[0].indexed_body.?);
    try testing.expect(std.mem.find(u8, found[0].snippet.?, "[Canaries]") != null);
    const summary = (try repo.get(db, alloc, sample.id)).?;
    try testing.expectEqualDeep(found[0].summary, summary);
    try testing.expectEqualDeep(repo.Summary{
        .id = sample.id,
        .path = sample.disk,
        .scope = "global",
        .orgId = null,
        .projectId = null,
        .memberId = null,
        .type = "howto",
        .title = sample.title,
        .tags = sample.tags,
        .sourceAgent = "writer",
        .confidence = 0.75,
        .created = "1970-01-01T00:00:00.000Z",
        .updated = "1970-01-01T00:00:01.234Z",
        .hash = sample.hash,
    }, summary);

    const indexed = try db.prepare(
        \\SELECT n.seq, f.rowid, f.tags, n.slug, n.title_key,
        \\  (SELECT group_concat(target, ',' ORDER BY target) FROM note_links WHERE src_id = n.id)
        \\FROM notes n JOIN notes_fts f ON n.seq = f.rowid
    );
    defer indexed.finalize();
    try testing.expect(try indexed.step());
    try testing.expectEqual(seq, indexed.int(0));
    try testing.expectEqual(seq, indexed.int(1));
    try testing.expectEqualStrings("releases with \"quotes\"", (try indexed.text(2)).?);
    try testing.expectEqualStrings(sample.slug, (try indexed.text(3)).?);
    try testing.expectEqualStrings(sample.title_key, (try indexed.text(4)).?);
    try testing.expectEqualStrings("monitoring,rollout", (try indexed.text(5)).?);
    try testing.expect(!try indexed.step());

    const audit = try db.prepare(
        \\SELECT id, note_id, disk, org_id, op, actor, member_id, run_id, after_text, after_hash, at,
        \\  before_text, before_hash FROM note_writes
    );
    defer audit.finalize();
    try testing.expect(try audit.step());
    for ([_][]const u8{
        sample.audit.?.id,
        sample.id,
        sample.disk,
        sample.audit.?.org_id.?,
        "create",
        sample.audit.?.actor,
        sample.audit.?.member_id.?,
        sample.audit.?.run_id.?,
        sample.audit.?.after_text,
        sample.hash,
    }, 0..) |value, column| try testing.expectEqualStrings(value, (try audit.text(@intCast(column))).?);
    try testing.expectEqual(sample.audit.?.at, audit.int(10));
    try testing.expect(audit.isNull(11));
    try testing.expect(audit.isNull(12));
    try testing.expect(!try audit.step());
}

test "vault create index rolls back all rows on audit failure and can retry" {
    const db = try fixtureDb();
    defer db.close();
    try db.exec("CREATE TRIGGER reject_audit BEFORE INSERT ON note_writes BEGIN SELECT RAISE(ABORT, 'fixture audit failure'); END");
    try testing.expectError(error.Constraint, db.transaction(sample, insertFixture));
    for ([_][]const u8{ "notes", "note_links", "notes_fts", "note_writes" }) |table| {
        const sql = try std.fmt.allocPrint(testing.allocator, "SELECT 1 FROM {s}", .{table});
        defer testing.allocator.free(sql);
        try testing.expect(!try codes.exists(db, sql, &.{}));
    }
    try testing.expect(!db.inTransaction());
    try db.exec("DROP TRIGGER reject_audit");
    _ = try db.transaction(sample, insertFixture);
    try testing.expect(try codes.exists(db, "SELECT 1 FROM note_writes WHERE id = 'write-id'", &.{}));
}

test "vault create index rolls back note and links on FTS failure" {
    const db = try fixtureDb();
    defer db.close();
    try db.exec("DROP TABLE notes_fts");
    try testing.expectError(error.Prepare, db.transaction(sample, insertFixture));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_links", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_writes", &.{}));
    try testing.expect(!db.inTransaction());
}
