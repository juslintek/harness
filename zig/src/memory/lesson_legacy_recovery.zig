const std = @import("std");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const sqlite = @import("../db/sqlite.zig");
const vault = @import("vault.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const unresolved =
    \\status = 'accepted' AND note_id IS NULL
    \\AND NOT EXISTS (
    \\  SELECT 1 FROM pending_note_creates p
    \\  WHERE CASE WHEN json_valid(p.payload)
    \\    THEN json_extract(p.payload, '$.promotion.lesson_id') END = lessons.id
    \\)
;

const Candidate = struct {
    seq: i64,
    id: []const u8,
    disk: []const u8,
    hash: []const u8,
    audit_id: []const u8,
    lesson_body: []const u8,
};

const Lookup = struct {
    arena: Allocator,
    lesson_id: []const u8,

    fn find(db: sqlite.Db, args: Lookup) anyerror!?Candidate {
        const stmt = try codes.prepared(db,
            \\WITH lesson AS (
            \\  SELECT *, CASE scope
            \\    WHEN 'org' THEN 'orgs/' || org_id || '/org/lessons/'
            \\    WHEN 'project' THEN 'orgs/' || org_id || '/projects/' || project_id || '/lessons/'
            \\    WHEN 'agent' THEN 'orgs/' || org_id || '/agents/' || author_id || '/lessons/'
            \\  END AS dir
            \\  FROM lessons WHERE id = ? AND
        ++ " " ++ unresolved ++
            \\)
            \\SELECT n.seq, n.id, n.disk, n.hash, l.scope, l.org_id, l.project_id, l.author_id,
            \\       EXISTS (SELECT 1 FROM pending_note_creates p WHERE p.note_id = n.id OR p.disk = n.disk),
            \\       CASE WHEN w.actor = n.source_agent AND (w.actor = l.author_handle OR w.actor = m.handle)
            \\         AND w.member_id IS l.author_id
            \\         AND (l.author_id IS NULL OR (m.org_id = l.org_id AND m.kind = 'agent'))
            \\       THEN w.id END, l.body
            \\FROM lesson l JOIN notes n ON n.org_id = l.org_id AND n.scope = l.scope
            \\LEFT JOIN members m ON m.id = l.author_id
            \\LEFT JOIN note_writes w ON w.note_id = n.id AND w.disk = n.disk AND w.org_id = n.org_id
            \\  AND w.op = 'create' AND w.after_hash = n.hash
            \\WHERE n.type = 'lesson'
            \\  AND (l.scope != 'project' OR (
            \\    n.project_id = l.project_id AND EXISTS (
            \\      SELECT 1 FROM projects p WHERE p.id = l.project_id AND p.org_id = l.org_id
            \\    )
            \\  ))
            \\  AND (l.scope != 'agent' OR (
            \\    n.member_id = l.author_id AND m.org_id = l.org_id AND m.kind = 'agent'
            \\  ))
            \\  AND substr(n.disk, 1, length(l.dir)) = l.dir
            \\  AND instr(substr(n.disk, length(l.dir) + 1), '/') = 0
            \\  AND EXISTS (
            \\    SELECT 1 FROM json_each(CASE WHEN json_valid(n.tags) THEN n.tags END)
            \\    WHERE type = 'text' AND typeof(key) = 'integer' AND value = 'lesson-' || l.id
            \\  )
        , &.{.{ .text = args.lesson_id }});
        defer stmt.finalize();

        var candidate: ?Candidate = null;
        while (try stmt.step()) {
            const disk = (try stmt.text(2)) orelse return error.CorruptRow;
            const location = vault.locate(disk) orelse continue;
            const scope = (try stmt.text(4)) orelse return error.CorruptRow;
            const org = (try stmt.text(5)) orelse return error.CorruptRow;
            const project = (try stmt.text(6)) orelse "";
            const author = (try stmt.text(7)) orelse "";
            const valid = switch (location) {
                .org => |id| eql(u8, scope, "org") and eql(u8, id, org),
                .project => |owner| eql(u8, scope, "project") and eql(u8, owner.org, org) and eql(u8, owner.project, project),
                .agent => |owner| eql(u8, scope, "agent") and eql(u8, owner.org, org) and eql(u8, owner.member, author),
                .global => false,
            };
            if (!valid) continue;
            if (candidate != null or stmt.int(8) != 0) return null;
            const audit_id = (try stmt.textAlloc(args.arena, 9)) orelse continue;
            candidate = .{
                .seq = stmt.int(0),
                .id = (try stmt.textAlloc(args.arena, 1)) orelse return error.CorruptRow,
                .disk = try args.arena.dupe(u8, disk),
                .hash = (try stmt.textAlloc(args.arena, 3)) orelse return error.CorruptRow,
                .audit_id = audit_id,
                .lesson_body = (try stmt.textAlloc(args.arena, 10)) orelse return error.CorruptRow,
            };
        }
        return candidate;
    }
};

const Link = struct {
    lookup: Lookup,
    checked: Candidate,

    fn run(db: sqlite.Db, args: Link) anyerror!void {
        const current = try Lookup.find(db, args.lookup) orelse return;
        const checked = args.checked;
        if (current.seq != checked.seq or !eql(u8, current.id, checked.id) or
            !eql(u8, current.disk, checked.disk) or !eql(u8, current.hash, checked.hash) or
            !eql(u8, current.audit_id, checked.audit_id) or !eql(u8, current.lesson_body, checked.lesson_body)) return;
        try codes.execute(db, "UPDATE lessons SET note_id = ?1 WHERE id = ?2 AND " ++ unresolved, &.{
            .{ .text = current.id },
            .{ .text = args.lookup.lesson_id },
        });
    }
};

fn lessonIds(db: sqlite.Db, arena: Allocator) anyerror![]const []const u8 {
    const stmt = try db.prepare("SELECT id FROM lessons WHERE " ++ unresolved);
    defer stmt.finalize();
    var ids: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) {
        try ids.append(arena, (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow);
    }
    return ids.toOwnedSlice(arena);
}

fn equivalentBody(arena: Allocator, bytes: []const u8, lesson_body: []const u8) !bool {
    const body = vault.markdownBody(bytes);
    if (body.len == bytes.len or !std.unicode.utf8ValidateSlice(body) or !std.unicode.utf8ValidateSlice(lesson_body)) return false;
    const redacted = try redact(arena, lesson_body);
    const expected = try std.mem.replaceOwned(u8, arena, redacted, "\r\n", "\n");
    const actual = try std.mem.replaceOwned(u8, arena, body, "\r\n", "\n");
    return eql(u8, std.mem.trimEnd(u8, expected, "\n"), std.mem.trimEnd(u8, actual, "\n"));
}

pub fn recover(app: *app_mod.App, home: []const u8, arena: Allocator) !void {
    const ids = try codes.run(app, arena, lessonIds);
    for (ids) |id| {
        var scratch = std.heap.ArenaAllocator.init(app.gpa);
        defer scratch.deinit();
        const lookup: Lookup = .{ .arena = scratch.allocator(), .lesson_id = id };
        const candidate = try codes.run(app, lookup, Lookup.find) orelse continue;
        const bytes = try vault.read(app.io, app.gpa, home, candidate.disk) orelse continue;
        defer app.gpa.free(bytes);
        if (!vault.matchesHash(bytes, candidate.hash) or !try equivalentBody(lookup.arena, bytes, candidate.lesson_body)) continue;
        try codes.runTx(app, Link{ .lookup = lookup, .checked = candidate }, Link.run);
    }
}

const testing = std.testing;
const accepted_body = "Accepted lesson body.";
const note_bytes = "---\ntype: lesson\nsource_agent: dev\n---\n\n" ++ accepted_body ++ "\n";
const org_disk = "orgs/org-1/org/lessons/old.md";

fn testDb() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec("PRAGMA foreign_keys = OFF");
    try db.exec(@embedFile("migration_010"));
    try db.exec(@embedFile("migration_011"));
    try db.exec(@embedFile("migration_025"));
    try db.exec(@embedFile("migration_026"));
    try db.exec(@embedFile("migration_050"));
    try db.exec(
        \\INSERT INTO orgs VALUES ('org-1', 'one', 'One', 0), ('org-2', 'two', 'Two', 0);
        \\INSERT INTO projects (id, org_id, key, name, created_at)
        \\VALUES ('project-1', 'org-1', 'project', 'Project', 0);
        \\INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at)
        \\VALUES ('author', 'org-1', 'agent', NULL, 'author-agent', 'dev', 'Author', 'member', 0);
        \\INSERT INTO lessons (id, task_id, org_id, project_id, author_id, author_handle, body, scope, type, confidence, status, created_at)
        \\VALUES ('a', 'task', 'org-1', 'project-1', 'author', 'dev', 'Accepted lesson body.', 'org', 'lesson', 0.9, 'accepted', 1)
    );
    return db;
}

fn testApp(db: sqlite.Db) app_mod.App {
    const Set = struct {
        fn run(handle: sqlite.Db, state: *app_mod.State) void {
            state.db = handle.handle;
        }
    };
    var app = app_mod.App.init(testing.allocator, testing.io);
    app.withLock(db, Set.run);
    return app;
}

fn insertTestNote(db: sqlite.Db, id: []const u8, disk: []const u8, bytes: []const u8) !void {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    try codes.execute(db,
        \\INSERT INTO notes (id, disk, scope, org_id, type, title, tags, source_agent, created, updated, hash, slug, title_key)
        \\VALUES (?, ?, 'org', 'org-1', 'lesson', 'Title', '["task-1","lesson-a"]', 'dev', 1, 1, ?, 'old', 'title')
    , &.{ .{ .text = id }, .{ .text = disk }, .{ .text = &hash } });
    try codes.execute(db,
        \\INSERT INTO note_writes (id, note_id, disk, org_id, op, actor, member_id, after_text, after_hash, at)
        \\VALUES ('audit-' || ?1, ?1, ?2, 'org-1', 'create', 'dev', 'author', ?3, ?4, 1)
    , &.{ .{ .text = id }, .{ .text = disk }, .{ .text = bytes }, .{ .text = &hash } });
}

fn expectLink(db: sqlite.Db, note_id: ?[]const u8) !void {
    try testing.expect(try codes.exists(
        db,
        "SELECT 1 FROM lessons WHERE id = 'a' AND note_id IS ? AND status = 'accepted' AND body = 'Accepted lesson body.'",
        &.{.opt(note_id)},
    ));
}

fn writeTestNote(dir: std.Io.Dir, disk: []const u8, bytes: []const u8) !void {
    const path = try std.mem.concat(testing.allocator, u8, &.{ "memory/", disk });
    defer testing.allocator.free(path);
    try dir.createDirPath(testing.io, std.fs.path.dirname(path).?);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
}

test "legacy lesson recovery links existing indexed files in all three canonical scopes" {
    const db = try testDb();
    defer db.close();
    var app = testApp(db);
    defer app.deinit();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try temp.dir.realPathFileAlloc(testing.io, ".", a);

    try writeTestNote(temp.dir, org_disk, note_bytes);
    try insertTestNote(db, "original", org_disk, note_bytes);
    try recover(&app, home, a);
    try expectLink(db, "original");
    try recover(&app, home, a);
    try expectLink(db, "original");

    const project_disk = "orgs/org-1/projects/project-1/lessons/old.md";
    try writeTestNote(temp.dir, project_disk, note_bytes);
    try db.exec(
        \\UPDATE lessons SET note_id = NULL, scope = 'project';
        \\UPDATE notes SET scope = 'project', project_id = 'project-1', disk = '
    ++ project_disk ++ "'; UPDATE note_writes SET disk = '" ++ project_disk ++ "';");
    try db.exec("UPDATE projects SET org_id = 'org-2'");
    try recover(&app, home, a);
    try expectLink(db, null);
    try db.exec("UPDATE projects SET org_id = 'org-1'");
    try recover(&app, home, a);
    try expectLink(db, "original");

    const agent_disk = "orgs/org-1/agents/author/lessons/old.md";
    try writeTestNote(temp.dir, agent_disk, note_bytes);
    try db.exec(
        \\UPDATE lessons SET note_id = NULL, scope = 'agent';
        \\UPDATE notes SET scope = 'agent', project_id = NULL, member_id = 'other-author', disk = '
    ++ agent_disk ++ "'; UPDATE note_writes SET disk = '" ++ agent_disk ++ "';");
    try recover(&app, home, a);
    try expectLink(db, null);
    try db.exec("UPDATE notes SET member_id = 'author'; UPDATE members SET org_id = 'org-2'");
    try recover(&app, home, a);
    try expectLink(db, null);
    try db.exec("UPDATE members SET org_id = 'org-1'");
    try recover(&app, home, a);
    try expectLink(db, "original");
}

test "legacy lesson recovery leaves ambiguous, unindexed, changed, and symlinked files alone" {
    const db = try testDb();
    defer db.close();
    var app = testApp(db);
    defer app.deinit();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try temp.dir.realPathFileAlloc(testing.io, ".", a);
    const original_path = "memory/" ++ org_disk;
    const canonical_dir = "memory/orgs/org-1/org/lessons";

    try writeTestNote(temp.dir, org_disk, note_bytes);
    try recover(&app, home, a);
    try expectLink(db, null);
    try insertTestNote(db, "original", org_disk, note_bytes);
    try insertTestNote(db, "duplicate", "orgs/org-1/org/lessons/duplicate.md", note_bytes);
    try recover(&app, home, a);
    try expectLink(db, null);
    try db.exec("DELETE FROM notes WHERE id = 'duplicate'");

    for ([_][:0]const u8{
        "UPDATE notes SET tags = '[\"lesson-aa\",\"lesson-A\"]'",
        "UPDATE notes SET org_id = 'org-2', tags = '[\"lesson-a\"]'",
        "UPDATE notes SET org_id = 'org-1', type = 'fact'",
        "UPDATE notes SET type = 'lesson', disk = 'orgs/org-1/org/lessons/archive/old.md'",
    }) |change| {
        try db.exec(change);
        try recover(&app, home, a);
        try expectLink(db, null);
    }
    try db.exec("UPDATE notes SET disk = '" ++ org_disk ++ "'");
    try temp.dir.writeFile(testing.io, .{ .sub_path = original_path, .data = "Changed bytes." });
    try recover(&app, home, a);
    try expectLink(db, null);
    try temp.dir.deleteFile(testing.io, original_path);
    try recover(&app, home, a);
    try expectLink(db, null);

    try temp.dir.createDirPath(testing.io, "outside");
    try temp.dir.writeFile(testing.io, .{ .sub_path = "outside/old.md", .data = note_bytes });
    const target = try std.fs.path.join(a, &.{ home, "outside/old.md" });
    try temp.dir.symLink(testing.io, target, original_path, .{});
    try recover(&app, home, a);
    try expectLink(db, null);
    try temp.dir.deleteFile(testing.io, original_path);
    try temp.dir.deleteDir(testing.io, canonical_dir);
    const parent = try std.fs.path.join(a, &.{ home, "outside" });
    try temp.dir.symLink(testing.io, parent, canonical_dir, .{ .is_directory = true });
    try recover(&app, home, a);
    try expectLink(db, null);
}

test "legacy lesson recovery checks promotion conflicts and revalidates the index before linking" {
    const db = try testDb();
    defer db.close();
    var app = testApp(db);
    defer app.deinit();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try temp.dir.realPathFileAlloc(testing.io, ".", a);
    try writeTestNote(temp.dir, org_disk, note_bytes);
    try insertTestNote(db, "original", org_disk, note_bytes);

    const lookup: Lookup = .{ .arena = a, .lesson_id = "a" };
    const checked = (try Lookup.find(db, lookup)).?;
    const link: Link = .{ .lookup = lookup, .checked = checked };
    try db.exec("UPDATE notes SET tags = 'invalid json'");
    try codes.runTx(&app, link, Link.run);
    try expectLink(db, null);
    try db.exec("UPDATE notes SET tags = '[\"lesson-a\"]', hash = 'new hash'");
    try codes.runTx(&app, link, Link.run);
    try expectLink(db, null);
    try codes.execute(db, "UPDATE notes SET hash = ?", &.{.{ .text = checked.hash }});
    try db.exec("UPDATE lessons SET body = 'A different accepted body.'");
    try codes.runTx(&app, link, Link.run);
    try testing.expect(try codes.exists(db, "SELECT 1 FROM lessons WHERE note_id IS NULL", &.{}));
    try codes.execute(db, "UPDATE lessons SET body = ?", &.{.{ .text = accepted_body }});

    try db.exec(
        \\INSERT INTO pending_note_creates VALUES (
        \\  'other-disk', 'other-id', 'audit-id', '0123456789abcdef0123456789abcdef',
        \\  '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef', 0,
        \\  '{"promotion":{"lesson_id":"a"}}',
        \\  '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
        \\)
    );
    try recover(&app, home, a);
    try expectLink(db, null);
    try codes.runTx(&app, link, Link.run);
    try expectLink(db, null);
    try db.exec("UPDATE pending_note_creates SET payload = 'invalid json', note_id = 'original'");
    try recover(&app, home, a);
    try expectLink(db, null);
    try db.exec("UPDATE pending_note_creates SET note_id = 'other-id', disk = '" ++ org_disk ++ "'");
    try recover(&app, home, a);
    try expectLink(db, null);
    try db.exec("DELETE FROM pending_note_creates");
    try recover(&app, home, a);
    try expectLink(db, "original");
}

test "legacy lesson recovery requires accepted content and a unique create audit from the author" {
    const db = try testDb();
    defer db.close();
    var app = testApp(db);
    defer app.deinit();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try temp.dir.realPathFileAlloc(testing.io, ".", a);

    const unrelated = "---\ntype: lesson\nsource_agent: dev\n---\n\nArbitrary content.\n";
    try writeTestNote(temp.dir, org_disk, unrelated);
    try insertTestNote(db, "unrelated", org_disk, unrelated);
    try recover(&app, home, a);
    try expectLink(db, null);
    try db.exec("DELETE FROM notes; DELETE FROM note_writes");

    try writeTestNote(temp.dir, org_disk, note_bytes);
    try insertTestNote(db, "original", org_disk, note_bytes);
    for ([_][:0]const u8{
        "UPDATE note_writes SET member_id = 'impostor'",
        "UPDATE note_writes SET member_id = 'author', actor = 'impostor'; UPDATE notes SET source_agent = 'impostor'",
        "UPDATE note_writes SET actor = 'dev', op = 'outside'; UPDATE notes SET source_agent = 'dev'",
        "UPDATE note_writes SET op = 'create', after_hash = 'wrong hash'",
        "UPDATE note_writes SET after_hash = (SELECT hash FROM notes); " ++
            "INSERT INTO note_writes SELECT 'other-audit', note_id, disk, org_id, op, actor, member_id, run_id, " ++
            "before_text, after_text, before_hash, after_hash, at FROM note_writes",
    }) |change| {
        try db.exec(change);
        try recover(&app, home, a);
        try expectLink(db, null);
    }
    try db.exec("DELETE FROM note_writes");
    try recover(&app, home, a);
    try expectLink(db, null);

    const qualified = "orgs/org-1/org/lessons/qualified.md";
    try writeTestNote(temp.dir, qualified, note_bytes);
    try insertTestNote(db, "qualified", qualified, note_bytes);
    try recover(&app, home, a);
    try expectLink(db, "qualified");
}

test "legacy lesson recovery matches redacted Markdown across CRLF and final newlines" {
    const db = try testDb();
    defer db.close();
    var app = testApp(db);
    defer app.deinit();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try temp.dir.realPathFileAlloc(testing.io, ".", a);
    const lesson_body = "Do not save token=example\nKeep this instruction.\n\n";
    const document = "---\r\ntype: lesson\r\nsource_agent: dev\r\n---\r\n\r\nDo not save token=[REDACTED:secret]\r\nKeep this instruction.\r\n";
    try codes.execute(db, "UPDATE lessons SET body = ?", &.{.{ .text = lesson_body }});
    try db.exec("UPDATE members SET handle = 'renamed-dev'");
    try writeTestNote(temp.dir, org_disk, document);
    try insertTestNote(db, "original", org_disk, document);
    try recover(&app, home, a);
    try testing.expect(try codes.exists(db, "SELECT 1 FROM lessons WHERE note_id = 'original' AND body = ?", &.{.{ .text = lesson_body }}));
}
