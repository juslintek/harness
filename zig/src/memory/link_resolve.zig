const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const text = @import("../logs/text.zig");
const parity = @import("../parity.zig");
const repo = @import("repo.zig");

const Allocator = std.mem.Allocator;

const candidates =
    \\SELECT n.id, n.disk, CASE n.scope WHEN 'agent' THEN 0 WHEN 'project' THEN 1 WHEN 'org' THEN 2 ELSE 3 END
    \\FROM notes n
++ repo.visible ++ " AND (n.slug = ?2 OR n.title_key = ?2)";

pub fn validateTarget(raw: []const u8) error{InvalidQuery}!void {
    const len = parity.codePoints(raw) catch return error.InvalidQuery;
    if (len < 1 or len > 200) return error.InvalidQuery;
}

fn lowerTarget(arena: Allocator, raw: []const u8) ![]u8 {
    var it = (std.unicode.Utf8View.init(parity.jsTrim(raw)) catch return error.InvalidQuery).iterator();
    var key: std.ArrayList(u8) = .empty;
    errdefer key.deinit(arena);
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            0x0130 => try key.appendSlice(arena, "i\u{0307}"),
            0x212a => try key.append(arena, 'k'),
            else => try text.appendUtf8(&key, arena, text.lowerCp(cp)),
        }
    }
    return key.toOwnedSlice(arena);
}

fn directory(path: []const u8) []const u8 {
    return std.fs.path.dirnamePosix(path) orelse ".";
}

fn pathWeight(byte: u8) u16 {
    const alphabet = "_-./0123456789abcdefghijklmnopqrstuvwxyz";
    return @intCast(std.mem.findScalar(u8, alphabet, std.ascii.toLower(byte)) orelse @as(usize, alphabet.len) + byte);
}

fn pathBefore(left: []const u8, right: []const u8) bool {
    var case_difference: ?bool = null;
    const common = @min(left.len, right.len);
    for (left[0..common], right[0..common]) |a, b| {
        if (a == b) continue;
        const left_weight = pathWeight(a);
        const right_weight = pathWeight(b);
        if (left_weight != right_weight) return left_weight < right_weight;
        case_difference = case_difference orelse std.ascii.isLower(a);
    }
    if (left.len != right.len) return left.len < right.len;
    return case_difference orelse false;
}

pub fn resolve(db: sqlite.Db, arena: Allocator, org_id: []const u8, authorized_source_disk: []const u8, raw_target: []const u8) !?repo.Summary {
    const key = try lowerTarget(arena, raw_target);
    defer arena.free(key);

    const stmt = try codes.prepared(db, candidates, &.{ .{ .text = org_id }, .{ .text = key } });
    defer stmt.finalize();

    const source_dir = directory(authorized_source_disk);
    var chosen_rank: i64 = std.math.maxInt(i64);
    var chosen_disk: std.ArrayList(u8) = .empty;
    defer chosen_disk.deinit(arena);
    var chosen_id: std.ArrayList(u8) = .empty;
    defer chosen_id.deinit(arena);
    while (try stmt.step()) {
        const disk = (try stmt.text(1)) orelse return error.CorruptRow;
        const rank = stmt.int(2) + @as(i64, if (std.mem.eql(u8, source_dir, directory(disk))) 0 else 10);
        if (rank > chosen_rank or (rank == chosen_rank and !pathBefore(disk, chosen_disk.items))) continue;
        const id = (try stmt.text(0)) orelse return error.CorruptRow;
        chosen_rank = rank;
        try chosen_disk.resize(arena, disk.len);
        @memcpy(chosen_disk.items, disk);
        try chosen_id.resize(arena, id.len);
        @memcpy(chosen_id.items, id);
    }
    if (chosen_rank == std.math.maxInt(i64)) return null;
    return repo.get(db, arena, chosen_id.items);
}

fn fixtureDb() !sqlite.Db {
    const db = try sqlite.Db.open(std.testing.allocator, ":memory:");
    errdefer db.close();
    const migrate = @import("../db/migrate.zig");
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('acme', 'acme', 'Acme', 1), ('beta', 'beta', 'Beta', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('owned', 'acme', 'OWNED', 'Owned', 1), ('other', 'beta', 'OTHER', 'Other', 1);
        \\INSERT INTO notes (id, disk, scope, org_id, project_id, type, title, tags, created, updated, hash, slug, title_key)
        \\VALUES
        \\('folder', 'orgs/acme/org/guide/ref.md', 'org', 'acme', NULL, 'fact', 'Folder', '["tag"]', 0, 0, 'hash', 'ref', 'folder'),
        \\('a', 'orgs/acme/agents/a/z.md', 'agent', 'acme', NULL, 'fact', 'Ref', '[]', 0, 0, 'hash', 'z', 'ref'),
        \\('b', 'orgs/acme/agents/b/a.md', 'agent', 'acme', NULL, 'fact', 'Ref', '[]', 0, 0, 'hash', 'a', 'ref'),
        \\('c', 'orgs/acme/agents/a/_ref.md', 'agent', 'acme', NULL, 'fact', 'Ref', '[]', 0, 0, 'hash', '_ref', 'ref'),
        \\('foreign', 'orgs/beta/agents/a/a.md', 'agent', 'beta', NULL, 'fact', 'Far', '[]', 0, 0, 'hash', 'foreign', 'far'),
        \\('orphan', 'orgs/acme/projects/none/a.md', 'project', 'acme', 'none', 'fact', 'Far', '[]', 0, 0, 'hash', 'orphan', 'far'),
        \\('wrong-project', 'orgs/acme/projects/other/a.md', 'project', 'acme', 'other', 'fact', 'Far', '[]', 0, 0, 'hash', 'wrong-project', 'far'),
        \\('global', 'global/far.md', 'global', NULL, NULL, 'fact', 'Far', '[]', 0, 0, 'hash', 'far', 'far'),
        \\('project', 'orgs/acme/projects/owned/p.md', 'project', 'acme', 'owned', 'fact', 'Project', '[]', 0, 0, 'hash', 'p', 'project'),
        \\('accent', 'global/accent.md', 'global', NULL, NULL, 'fact', 'Éclair', '[]', 0, 0, 'hash', 'accent', 'éclair'),
        \\('literal', 'global/literal.md', 'global', NULL, NULL, 'fact', 'Foo#Bar|Label', '[]', 0, 0, 'hash', 'literal', 'foo#bar|label');
    );
    return db;
}

test "memory link resolver trims and matches slug or title, ranks visible notes and returns the summary" {
    const db = try fixtureDb();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const hit = (try resolve(db, alloc, "acme", "orgs/acme/org/guide/source.md", "\u{feff}REF\u{2003}")).?;
    try std.testing.expectEqualStrings("folder", hit.id);
    try std.testing.expectEqualDeep((try repo.get(db, alloc, "folder")).?, hit);
    try std.testing.expectEqualStrings("c", (try resolve(db, alloc, "acme", "global/guide/source.md", "ref")).?.id);
    try std.testing.expectEqualStrings("global", (try resolve(db, alloc, "acme", "orgs/acme/org/source.md", "far")).?.id);
    try std.testing.expectEqualStrings("project", (try resolve(db, alloc, "acme", "orgs/acme/org/source.md", "project")).?.id);
    try std.testing.expectEqualStrings("accent", (try resolve(db, alloc, "acme", "orgs/acme/org/source.md", "ÉCLAIR")).?.id);
    try std.testing.expect((try resolve(db, alloc, "acme", "orgs/acme/org/source.md", "foreign")) == null);
}

test "memory link resolver treats direct API targets literally" {
    const db = try fixtureDb();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "orgs/acme/org/guide/source.md";

    for ([_][]const u8{ "orgs/acme/org/guide/ref.md", "./ref", "ref#heading", "ref|label", "[[ref]]", "   " }) |target| {
        try std.testing.expect((try resolve(db, alloc, "acme", source, target)) == null);
    }
    try std.testing.expectEqualStrings("literal", (try resolve(db, alloc, "acme", source, "Foo#Bar|Label")).?.id);
}

test "memory link resolver validates the raw query in Unicode code points" {
    try validateTarget(" ");
    var emoji: [801]u8 = undefined;
    for (0..200) |i| @memcpy(emoji[i * 4 ..][0..4], "😀");
    emoji[800] = 'a';
    try validateTarget(emoji[0..800]);
    try std.testing.expectError(error.InvalidQuery, validateTarget(""));
    try std.testing.expectError(error.InvalidQuery, validateTarget(&emoji));
    try std.testing.expectError(error.InvalidQuery, validateTarget("\xff"));
}

test "memory link resolver respects replicated project note grants and tombstones" {
    const db = try fixtureDb();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try db.exec(
        \\INSERT INTO instance (id, created_at) VALUES ('self', 1);
        \\INSERT INTO peers (id, name, url, public_key, paired_at) VALUES ('peer', 'Peer', 'https://peer.test', 'key', 1);
        \\INSERT INTO orgs (id, slug, name, created_at, home_instance, origin_instance) VALUES
        \\('remote', 'remote', 'Remote', 1, 'peer', 'peer'),
        \\('recipient', 'recipient', 'Recipient', 1, 'self', 'peer');
        \\INSERT INTO projects (id, org_id, key, name, created_at, home_instance, origin_instance)
        \\VALUES ('copy', 'remote', 'COPY', 'Copy', 1, 'peer', 'peer');
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at, origin_instance)
        \\VALUES ('grant', 'copy', 'recipient', 'read', 'remote', 1, 'peer');
        \\INSERT INTO notes (id, disk, scope, org_id, project_id, type, title, tags, created, updated, hash, slug, title_key, origin_instance, hlc)
        \\VALUES ('shared', 'orgs/remote/projects/copy/shared.md', 'project', 'remote', 'copy', 'fact', 'Shared', '[]', 1, 1, 'hash', 'shared', 'shared', 'peer', '002');
        \\INSERT INTO fed_copy_tombstones (peer_id, project_id, table_name, row_id, hlc)
        \\VALUES ('peer', 'other', 'notes', 'shared', '003'), ('peer', 'copy', 'notes', 'shared', '001');
    );

    const source = "global/source.md";
    const hit = try resolve(db, alloc, "recipient", source, "shared");
    try std.testing.expect(hit != null);
    try std.testing.expectEqualStrings("shared", hit.?.id);
    try std.testing.expect((try resolve(db, alloc, "acme", source, "shared")) == null);

    try db.exec("UPDATE fed_copy_tombstones SET hlc = '002' WHERE peer_id = 'peer' AND project_id = 'copy' AND table_name = 'notes' AND row_id = 'shared'");
    try std.testing.expect((try resolve(db, alloc, "recipient", source, "shared")) == null);
    try std.testing.expect((try resolve(db, alloc, "acme", source, "shared")) == null);
}
