const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const repo = @import("repo.zig");
const vault = @import("vault.zig");

pub const UpdateNote = struct {
    id: []const u8,
    disk: []const u8,
    base_hash: []const u8,
    note_type: repo.NoteType,
    title: []const u8,
    tags: []const []const u8,
    source_agent: ?[]const u8 = null,
    confidence: ?f64 = null,
    updated: i64,
    hash: []const u8,
    title_key: []const u8,
    body: []const u8,
    links: []const []const u8,
    audit: UpdateAudit,
};

pub const ReplicaUpdate = struct {
    id: []const u8,
    disk: []const u8,
    base_hash: []const u8,
    project_id: []const u8,
    origin: []const u8,
    hlc: []const u8,
    after_text: []const u8,
    note_type: repo.NoteType,
    title: []const u8,
    tags: []const []const u8,
    source_agent: ?[]const u8 = null,
    confidence: ?f64 = null,
    updated: i64,
    hash: []const u8,
    title_key: []const u8,
    body: []const u8,
    links: []const []const u8,
};

pub const UpdateAudit = struct {
    id: []const u8,
    org_id: ?[]const u8,
    actor: []const u8,
    member_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    before_text: []const u8,
    after_text: ?[]const u8 = null,
    at: i64,
    revert: bool = false,
};

pub const DeleteNote = struct {
    id: []const u8,
    disk: []const u8,
    base_hash: []const u8,
    audit: UpdateAudit,
};

pub const ReplicaDelete = struct {
    id: []const u8,
    disk: []const u8,
    base_hash: []const u8,
    project_id: []const u8,
    origin: []const u8,
    hlc: []const u8,
};

pub fn updateInTransaction(db: sqlite.Db, allocator: std.mem.Allocator, note: UpdateNote) !i64 {
    if (!db.inTransaction()) return error.TransactionRequired;
    const seq = try replaceIndex(db, allocator, note);
    try insertAudit(db, allocator, note.id, note.disk, note.base_hash, note.hash, note.audit);
    return seq;
}

pub fn requireReplicaBase(db: sqlite.Db, note: anytype) !void {
    const location = vault.locate(note.disk) orelse return error.InvalidIntent;
    if (location != .project or !std.mem.eql(u8, location.project.project, note.project_id)) return error.InvalidIntent;
    if (!try codes.exists(db,
        \\SELECT 1 FROM notes n JOIN projects p ON p.id = n.project_id AND p.org_id = n.org_id
        \\JOIN peers peer ON peer.id = p.home_instance AND peer.revoked_at IS NULL
        \\WHERE n.id = ?1 AND n.disk = ?2 AND n.hash = ?3 AND n.scope = 'project'
        \\  AND n.project_id = ?4 AND n.org_id = ?5 AND n.origin_instance = ?6
        \\  AND p.home_instance = ?6 AND p.origin_instance = ?6 AND (n.hlc IS NULL OR n.hlc < ?7)
        \\  AND EXISTS (
        \\    SELECT 1 FROM grants g JOIN orgs o ON o.id = g.org_id AND o.origin_instance = peer.id
        \\    JOIN instance local ON local.id = o.home_instance
        \\    WHERE g.origin_instance = peer.id AND g.project_id = p.id AND peer.id <> local.id
        \\      AND g.permission IN ('read', 'write')
        \\  )
        \\  AND NOT EXISTS (
        \\    SELECT 1 FROM fed_copy_tombstones
        \\    WHERE peer_id = ?6 AND project_id = ?4 AND table_name = 'notes' AND row_id = ?1 AND hlc >= ?7
        \\  )
    , &.{
        .{ .text = note.id },         .{ .text = note.disk },            .{ .text = note.base_hash },
        .{ .text = note.project_id }, .{ .text = location.project.org }, .{ .text = note.origin },
        .{ .text = note.hlc },
    })) return error.StaleNote;
}

pub fn replicaInTransaction(db: sqlite.Db, allocator: std.mem.Allocator, note: ReplicaUpdate) !void {
    if (!db.inTransaction()) return error.TransactionRequired;
    try requireReplicaBase(db, note);
    const resume_capture = try suppressCapture(db);
    _ = try replaceIndex(db, allocator, note);
    if (resume_capture) try db.exec("UPDATE fed_state SET value = '0' WHERE key = 'applying'");
}

pub fn replicaDeleteInTransaction(db: sqlite.Db, note: ReplicaDelete) !void {
    if (!db.inTransaction()) return error.TransactionRequired;
    try requireReplicaBase(db, note);
    const resume_capture = try suppressCapture(db);
    try removeIndex(db, note.id, note.disk, note.base_hash);
    const changed = try codes.touched(db,
        \\INSERT INTO fed_copy_tombstones (peer_id, project_id, table_name, row_id, hlc)
        \\VALUES (?, ?, 'notes', ?, ?)
        \\ON CONFLICT(peer_id, project_id, table_name, row_id) DO UPDATE SET hlc = excluded.hlc
        \\WHERE fed_copy_tombstones.hlc < excluded.hlc RETURNING 1
    , &.{
        .{ .text = note.origin }, .{ .text = note.project_id }, .{ .text = note.id }, .{ .text = note.hlc },
    });
    if (changed != 1) return error.StaleNote;
    if (resume_capture) try db.exec("UPDATE fed_state SET value = '0' WHERE key = 'applying'");
}

fn suppressCapture(db: sqlite.Db) !bool {
    return try codes.touched(
        db,
        "UPDATE fed_state SET value = '1' WHERE key = 'applying' AND value = '0' RETURNING 1",
        &.{},
    ) != 0;
}

fn replaceIndex(db: sqlite.Db, allocator: std.mem.Allocator, note: anytype) !i64 {
    const tags_json = try std.json.Stringify.valueAlloc(allocator, note.tags, .{});
    defer allocator.free(tags_json);
    const tags_text = try std.mem.join(allocator, " ", note.tags);
    defer allocator.free(tags_text);

    const seq = try updateNote(db, note, tags_json);
    try codes.execute(db, "DELETE FROM notes_fts WHERE rowid = ?", &.{.{ .int = seq }});
    try codes.execute(db, "INSERT INTO notes_fts (rowid, title, body, tags) VALUES (?, ?, ?, ?)", &.{
        .{ .int = seq },
        .{ .text = note.title },
        .{ .text = note.body },
        .{ .text = tags_text },
    });
    try codes.execute(db, "DELETE FROM note_links WHERE src_id = ?", &.{.{ .text = note.id }});
    for (note.links) |target| {
        try codes.execute(db, "INSERT INTO note_links (src_id, target) VALUES (?, ?) ON CONFLICT(src_id, target) DO NOTHING", &.{
            .{ .text = note.id }, .{ .text = target },
        });
    }
    return seq;
}

pub fn deleteInTransaction(db: sqlite.Db, allocator: std.mem.Allocator, note: DeleteNote) !void {
    if (!db.inTransaction()) return error.TransactionRequired;
    try removeIndex(db, note.id, note.disk, note.base_hash);
    try insertAudit(db, allocator, note.id, note.disk, note.base_hash, null, note.audit);
}

fn removeIndex(db: sqlite.Db, id: []const u8, disk: []const u8, base_hash: []const u8) !void {
    const stmt = try codes.prepared(db, "DELETE FROM notes WHERE id = ? AND disk = ? AND hash = ? RETURNING seq", &.{
        .{ .text = id }, .{ .text = disk }, .{ .text = base_hash },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return error.StaleNote;
    const seq = stmt.int(0);
    if (try stmt.step()) return error.Step;
    try codes.execute(db, "DELETE FROM notes_fts WHERE rowid = ?", &.{.{ .int = seq }});
}

fn updateNote(db: sqlite.Db, note: anytype, tags_json: []const u8) !i64 {
    const replica = @TypeOf(note) == ReplicaUpdate;
    const set =
        \\UPDATE notes SET type = ?1, title = ?2, tags = ?3, updated = ?4, hash = ?5,
        \\  title_key = ?6, source_agent = ?7, confidence = ?8
    ;
    const where = " WHERE id = ?9 AND disk = ?10 AND hash = ?11 RETURNING seq";
    const params = [_]codes.Param{
        .{ .text = @tagName(note.note_type) },
        .{ .text = note.title },
        .{ .text = tags_json },
        .{ .int = note.updated },
        .{ .text = note.hash },
        .{ .text = note.title_key },
        .opt(note.source_agent),
        .none,
        .{ .text = note.id },
        .{ .text = note.disk },
        .{ .text = note.base_hash },
    };
    const stmt = if (replica)
        try codes.prepared(db, set ++ ", hlc = ?12" ++ where, &(params ++ [1]codes.Param{.{ .text = note.hlc }}))
    else
        try codes.prepared(db, set ++ where, &params);
    defer stmt.finalize();
    if (note.confidence) |value| try stmt.bindReal(8, value);
    if (!try stmt.step()) return error.StaleNote;
    const seq = stmt.int(0);
    if (try stmt.step()) return error.Step;
    return seq;
}

fn insertAudit(
    db: sqlite.Db,
    allocator: std.mem.Allocator,
    note_id: []const u8,
    disk: []const u8,
    before_hash: []const u8,
    after_hash: ?[]const u8,
    audit: UpdateAudit,
) !void {
    if ((after_hash == null) != (audit.after_text == null) or
        !std.unicode.utf8ValidateSlice(audit.before_text) or
        !std.unicode.utf8ValidateSlice(audit.after_text orelse "")) return error.InvalidAuditText;
    const before = try redact(allocator, audit.before_text);
    defer allocator.free(before);
    const after = if (audit.after_text) |text| try redact(allocator, text) else null;
    defer if (after) |text| allocator.free(text);
    try codes.execute(db,
        \\INSERT INTO note_writes (id, note_id, disk, org_id, op, actor, member_id, run_id,
        \\  before_text, after_text, before_hash, after_hash, at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    , &.{
        .{ .text = audit.id },
        .{ .text = note_id },
        .{ .text = disk },
        .opt(audit.org_id),
        .{ .text = if (audit.revert) "revert" else if (after_hash == null) "delete" else "update" },
        .{ .text = audit.actor },
        .opt(audit.member_id),
        .opt(audit.run_id),
        .{ .text = before },
        .opt(after),
        .{ .text = before_hash },
        .opt(after_hash),
        .{ .int = audit.at },
    });
}

const testing = std.testing;
const fixture_disk = "orgs/org-id/projects/project-id/manual.md";
const fixture_before = "# Manual\nOld canary. token=fixture-old-value [[retired]]";
const fixture_after = "# Updated manual\nNew rollout. token=fixture-new-value [[fresh]]";

fn hashText(text: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn updateFixture(base_hash: []const u8, hash: []const u8) UpdateNote {
    return .{
        .id = "note-id",
        .disk = fixture_disk,
        .base_hash = base_hash,
        .note_type = .decision,
        .title = "Updated manual",
        .tags = &.{ "verification", "with \"quotes\"" },
        .source_agent = "original-writer",
        .updated = 200,
        .hash = hash,
        .title_key = "updated manual",
        .body = "# Updated manual\nNew rollout. token=[REDACTED:secret] [[fresh]]",
        .links = &.{ "fresh", "monitoring", "fresh" },
        .audit = .{
            .id = "edit-id",
            .org_id = "org-id",
            .actor = "writer",
            .member_id = "writer-member",
            .run_id = "writer-run",
            .before_text = fixture_before,
            .after_text = fixture_after,
            .at = 201,
        },
    };
}

fn fixtureDb(base_hash: []const u8) !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec("CREATE TABLE orgs (id TEXT PRIMARY KEY); INSERT INTO orgs VALUES ('org-id')");
    try db.exec(@embedFile("migration_025"));
    try codes.execute(db,
        \\INSERT INTO notes (seq, id, disk, scope, org_id, project_id, member_id, type, title,
        \\  tags, source_agent, confidence, created, updated, hash, slug, title_key)
        \\VALUES (7, 'note-id', ?, 'project', 'org-id', 'project-id', 'original-member', 'fact', 'Manual',
        \\  '["canary"]', 'original-writer', 0.8, 100, 100, ?, 'manual', 'manual')
    , &.{ .{ .text = fixture_disk }, .{ .text = base_hash } });
    try db.exec(
        \\INSERT INTO notes_fts (rowid, title, body, tags) VALUES (7, 'Manual', 'Old canary', 'canary');
        \\INSERT INTO note_links (src_id, target) VALUES ('note-id', 'retired');
        \\INSERT INTO note_writes (id, note_id, disk, org_id, op, actor, at)
        \\  SELECT 'create-id', id, disk, org_id, 'create', 'original-writer', 100 FROM notes;
    );
    return db;
}

fn runFixture(note: UpdateNote, db: sqlite.Db) !i64 {
    return updateInTransaction(db, testing.allocator, note);
}

test "vault update index preserves ownership and replaces search, links and audit" {
    const before = hashText(fixture_before);
    const after = hashText(fixture_after);
    const db = try fixtureDb(&before);
    defer db.close();
    const note = updateFixture(&before, &after);
    try testing.expectError(error.TransactionRequired, runFixture(note, db));
    try testing.expectEqual(7, try db.transaction(note, runFixture));

    const indexed = try db.prepare(
        \\SELECT seq, id, disk, scope, org_id, project_id, member_id, source_agent, slug, created,
        \\  type, title, tags, updated, hash, title_key, confidence FROM notes
    );
    defer indexed.finalize();
    try testing.expect(try indexed.step());
    try testing.expectEqual(7, indexed.int(0));
    for ([_][]const u8{ "note-id", fixture_disk, "project", "org-id", "project-id", "original-member", "original-writer", "manual" }, 1..) |value, column| {
        try testing.expectEqualStrings(value, (try indexed.text(@intCast(column))).?);
    }
    try testing.expectEqual(100, indexed.int(9));
    try testing.expectEqualStrings("decision", (try indexed.text(10)).?);
    try testing.expectEqualStrings(note.title, (try indexed.text(11)).?);
    try testing.expectEqualStrings("[\"verification\",\"with \\\"quotes\\\"\"]", (try indexed.text(12)).?);
    try testing.expectEqual(note.updated, indexed.int(13));
    try testing.expectEqualStrings(&after, (try indexed.text(14)).?);
    try testing.expectEqualStrings(note.title_key, (try indexed.text(15)).?);
    try testing.expect(indexed.isNull(16));
    try testing.expect(!try indexed.step());

    const search = try db.prepare("SELECT rowid, title, body, tags FROM notes_fts WHERE notes_fts MATCH 'rollout'");
    defer search.finalize();
    try testing.expect(try search.step());
    try testing.expectEqual(7, search.int(0));
    try testing.expectEqualStrings(note.title, (try search.text(1)).?);
    try testing.expectEqualStrings(note.body, (try search.text(2)).?);
    try testing.expectEqualStrings("verification with \"quotes\"", (try search.text(3)).?);
    try testing.expect(!try search.step());
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes_fts WHERE notes_fts MATCH 'canary'", &.{}));

    const targets = try db.prepare("SELECT target FROM note_links WHERE src_id = 'note-id' ORDER BY target");
    defer targets.finalize();
    for ([_][]const u8{ "fresh", "monitoring" }) |target| {
        try testing.expect(try targets.step());
        try testing.expectEqualStrings(target, (try targets.text(0)).?);
    }
    try testing.expect(!try targets.step());

    const audit = try db.prepare(
        \\SELECT id, note_id, disk, org_id, op, actor, member_id, run_id, before_text, after_text, before_hash, after_hash, at
        \\FROM note_writes WHERE op = 'update'
    );
    defer audit.finalize();
    try testing.expect(try audit.step());
    for ([_][]const u8{
        "edit-id",                                                   "note-id", fixture_disk, "org-id", "update", "writer", "writer-member", "writer-run",
        "# Manual\nOld canary. token=[REDACTED:secret] [[retired]]", note.body, &before,      &after,
    }, 0..) |value, column| try testing.expectEqualStrings(value, (try audit.text(@intCast(column))).?);
    try testing.expectEqual(note.audit.at, audit.int(12));
    try testing.expect(!try audit.step());
}

test "vault update index rolls back note, search and links on an audit ID collision" {
    const before = hashText(fixture_before);
    const after = hashText(fixture_after);
    const db = try fixtureDb(&before);
    defer db.close();
    var note = updateFixture(&before, &after);
    note.audit.id = "create-id";
    try testing.expectError(error.Constraint, db.transaction(note, runFixture));
    try testing.expect(!db.inTransaction());
    try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE seq = 7 AND title = 'Manual' AND hash = ?", &.{.{ .text = &before }}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM notes_fts WHERE rowid = 7 AND notes_fts MATCH 'canary'", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes_fts WHERE notes_fts MATCH 'rollout'", &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM note_links WHERE src_id = 'note-id' AND target = 'retired'", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_links WHERE target <> 'retired'", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_writes WHERE op = 'update'", &.{}));

    note.audit.id = "edit-id";
    note.confidence = 0.5;
    note.source_agent = null;
    try testing.expectEqual(7, try db.transaction(note, runFixture));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE seq = 7 AND confidence = 0.5 AND source_agent IS NULL", &.{}));
}

test "vault update index rejects mismatched note ID, disk and base hash" {
    const before = hashText(fixture_before);
    const after = hashText(fixture_after);
    const db = try fixtureDb(&before);
    defer db.close();
    const note = updateFixture(&before, &after);
    var stale = note;
    stale.id = "other-id";
    try testing.expectError(error.StaleNote, db.transaction(stale, runFixture));
    stale = note;
    stale.disk = "global/other.md";
    try testing.expectError(error.StaleNote, db.transaction(stale, runFixture));
    stale = note;
    stale.base_hash = &after;
    try testing.expectError(error.StaleNote, db.transaction(stale, runFixture));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE seq = 7 AND hash = ?", &.{.{ .text = &before }}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_writes WHERE op = 'update'", &.{}));
}
