const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const Clock = @import("../federation/feed_capture.zig").Clock;
const index_write = @import("index_write.zig");
const vault = @import("vault.zig");
const vault_write = @import("vault_write.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [Sha256.digest_length * 2]u8;
pub const StagedId = vault_write.StagedId;

pub const Promotion = struct {
    lesson_id: []const u8,
    org_id: []const u8,
    reviewer_id: []const u8,
    original_body: []const u8,
    body: []const u8,
    reason: ?[]const u8,
    decided_at: i64,
};

pub const Replica = struct {
    origin: []const u8,
    hlc: []const u8,
    instance_id: []const u8,
    after_text: []const u8,
};

pub const Intent = struct {
    note: index_write.NewNote,
    promotion: ?Promotion = null,
    replica: ?Replica = null,
    staged_id: StagedId,
    expected_size: usize,
    payload_hash: Digest,

    pub fn bytes(intent: Intent) []const u8 {
        return if (intent.replica) |replica| replica.after_text else intent.note.audit.?.after_text;
    }
};

pub fn prepare(db: sqlite.Db, allocator: Allocator, note: index_write.NewNote, staged_id: StagedId) !Intent {
    return prepareIntent(db, allocator, note, staged_id, null, null);
}

pub fn preparePromotion(db: sqlite.Db, allocator: Allocator, note: index_write.NewNote, staged_id: StagedId, promotion: Promotion) !Intent {
    return prepareIntent(db, allocator, note, staged_id, promotion, null);
}

pub fn prepareReplica(db: sqlite.Db, allocator: Allocator, note: index_write.NewNote, staged_id: StagedId, replica: Replica) !Intent {
    return prepareIntent(db, allocator, note, staged_id, null, replica);
}

const WrappedPayload = struct {
    note: index_write.NewNote,
    promotion: ?Promotion = null,
    replica: ?Replica = null,
};

fn prepareIntent(db: sqlite.Db, allocator: Allocator, note: index_write.NewNote, staged_id: StagedId, promotion: ?Promotion, replica: ?Replica) !Intent {
    if (!validIntent(note, promotion, replica) or !validHex(&staged_id)) return error.InvalidIntent;
    const payload = if (promotion) |value|
        try std.json.Stringify.valueAlloc(allocator, .{ .note = note, .promotion = value }, .{})
    else if (replica) |value|
        try std.json.Stringify.valueAlloc(allocator, .{ .note = note, .replica = value }, .{})
    else
        try std.json.Stringify.valueAlloc(allocator, note, .{});
    defer allocator.free(payload);
    const intent: Intent = .{
        .note = note,
        .promotion = promotion,
        .replica = replica,
        .staged_id = staged_id,
        .expected_size = if (replica) |value| value.after_text.len else note.audit.?.after_text.len,
        .payload_hash = payloadHash(staged_id, payload),
    };
    try db.durableTransaction(Reservation{ .intent = intent, .payload = payload }, reserve);
    return intent;
}

const Reservation = struct { intent: Intent, payload: []const u8 };

fn reserve(reservation: Reservation, db: sqlite.Db) !void {
    const intent = reservation.intent;
    if (intent.replica) |replica| try requireReplicaScope(db, intent.note, replica);
    if (intent.promotion) |promotion| {
        const claimed = try codes.touched(db,
            \\UPDATE lessons SET status = 'accepted', reviewer_id = ?3, body = ?4, reason = ?5, decided_at = ?6
            \\WHERE id = ?1 AND org_id = ?2 AND status = 'pending' AND note_id IS NULL AND body = ?7
            \\  AND reviewer_id IS NULL AND reason IS NULL AND decided_at IS NULL
            \\RETURNING 1
        , &(promotionValues(promotion) ++ [1]codes.Param{.{ .text = promotion.original_body }}));
        if (claimed != 1) return error.IntentConflict;
    }
    const replica_key = replicaKey(intent.staged_id);
    const record = if (intent.note.audit) |audit| audit.id else &replica_key;
    const changed = try codes.touched(db,
        \\INSERT INTO pending_note_creates (disk, note_id, audit_id, staged_id, expected_hash,
        \\  expected_size, payload, payload_hash)
        \\SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8
        \\WHERE NOT EXISTS (SELECT 1 FROM notes WHERE disk = ?1 OR id = ?2)
        \\  AND NOT EXISTS (SELECT 1 FROM pending_note_updates WHERE disk = ?1 OR note_id = ?2)
        \\  AND NOT EXISTS (SELECT 1 FROM note_writes WHERE id = ?3)
        \\ON CONFLICT DO NOTHING RETURNING 1
    , &.{
        .{ .text = intent.note.disk },
        .{ .text = intent.note.id },
        .{ .text = record },
        .{ .text = &intent.staged_id },
        .{ .text = intent.note.hash },
        .{ .int = std.math.cast(i64, intent.expected_size) orelse return error.InvalidIntent },
        .{ .text = reservation.payload },
        .{ .text = &intent.payload_hash },
    });
    if (changed != 1) return error.IntentConflict;
}

const select_intents =
    \\SELECT p.disk, p.note_id, p.audit_id, p.staged_id, p.expected_hash, p.expected_size,
    \\  p.payload, p.payload_hash,
    \\  EXISTS (SELECT 1 FROM notes n WHERE n.disk = p.disk OR n.id = p.note_id)
    \\    OR EXISTS (SELECT 1 FROM note_writes w WHERE w.id = p.audit_id)
    \\FROM pending_note_creates p
;

pub fn read(db: sqlite.Db, arena: Allocator, disk: []const u8) !?Intent {
    return readOne(db, arena, "disk", disk);
}

pub fn readByNoteId(db: sqlite.Db, arena: Allocator, id: []const u8) !?Intent {
    return readOne(db, arena, "note_id", id);
}

fn readOne(db: sqlite.Db, arena: Allocator, comptime column: []const u8, value: []const u8) !?Intent {
    const stmt = try codes.prepared(db, select_intents ++ " WHERE p." ++ column ++ " = ?", &.{.{ .text = value }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const intent = try decode(db, arena, stmt);
    if (try stmt.step()) return error.CorruptIntent;
    return intent;
}

pub fn list(db: sqlite.Db, arena: Allocator) anyerror![]Intent {
    const stmt = try db.prepare(select_intents ++ " ORDER BY p.disk");
    defer stmt.finalize();
    var intents: std.ArrayList(Intent) = .empty;
    while (try stmt.step()) {
        const pending = decode(db, arena, stmt) catch |err| switch (err) {
            error.CorruptIntent, error.IntentConflict => {
                std.log.warn("memory create recovery preserved an invalid reservation: {t}", .{err});
                continue;
            },
            else => return err,
        };
        try intents.append(arena, pending);
    }
    return intents.toOwnedSlice(arena);
}

fn decode(db: sqlite.Db, arena: Allocator, stmt: sqlite.Stmt) !Intent {
    if (stmt.int(8) != 0) return error.IntentConflict;
    const disk = (try stmt.text(0)) orelse return error.CorruptIntent;
    const note_id = (try stmt.text(1)) orelse return error.CorruptIntent;
    const audit_id = (try stmt.text(2)) orelse return error.CorruptIntent;
    const staged_id = (try stmt.text(3)) orelse return error.CorruptIntent;
    const expected_hash = (try stmt.text(4)) orelse return error.CorruptIntent;
    const expected_size = std.math.cast(usize, stmt.int(5)) orelse return error.CorruptIntent;
    const payload = (try stmt.text(6)) orelse return error.CorruptIntent;
    const checksum = (try stmt.text(7)) orelse return error.CorruptIntent;
    if (staged_id.len != @sizeOf(StagedId) or !validHex(staged_id)) return error.CorruptIntent;
    const digest = payloadHash(staged_id[0..@sizeOf(StagedId)].*, payload);
    if (!equal(&digest, checksum)) return error.CorruptIntent;

    const data = try decodePayload(arena, payload);
    const note = data.note;
    const intent: Intent = .{
        .note = note,
        .promotion = data.promotion,
        .replica = data.replica,
        .staged_id = staged_id[0..@sizeOf(StagedId)].*,
        .expected_size = expected_size,
        .payload_hash = digest,
    };
    const replica_key = replicaKey(intent.staged_id);
    const record = if (note.audit) |audit| audit.id else &replica_key;
    if (!validIntent(note, data.promotion, data.replica) or !equal(note.disk, disk) or !equal(note.id, note_id) or
        !equal(record, audit_id) or !equal(note.hash, expected_hash) or intent.bytes().len != expected_size)
        return error.CorruptIntent;
    if (data.promotion) |promotion| {
        if (!try codes.exists(db, "SELECT 1 FROM lessons " ++ matchingPromotion, &promotionValues(promotion))) return error.IntentConflict;
    }
    return intent;
}

fn decodePayload(arena: Allocator, payload: []const u8) !WrappedPayload {
    const options: std.json.ParseOptions = .{ .allocate = .alloc_always };
    const wrapped = std.json.parseFromSliceLeaky(WrappedPayload, arena, payload, options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.UnknownField => {
            const note = std.json.parseFromSliceLeaky(index_write.NewNote, arena, payload, options) catch |legacy_err| switch (legacy_err) {
                error.OutOfMemory => return legacy_err,
                else => return error.CorruptIntent,
            };
            return .{ .note = note, .promotion = null };
        },
        else => return error.CorruptIntent,
    };
    if (wrapped.promotion == null and wrapped.replica == null) return error.CorruptIntent;
    return wrapped;
}

const replica_prefix = "replica:";

fn replicaKey(staged_id: StagedId) [replica_prefix.len + @sizeOf(StagedId)]u8 {
    return replica_prefix.* ++ staged_id;
}

fn requireReplicaScope(db: sqlite.Db, note: index_write.NewNote, replica: Replica) !void {
    if (!try codes.exists(db,
        \\SELECT 1 FROM projects p
        \\JOIN peers peer ON peer.id = p.home_instance AND peer.revoked_at IS NULL
        \\JOIN grants g ON g.project_id = p.id AND g.origin_instance = p.home_instance
        \\JOIN orgs recipient ON recipient.id = g.org_id AND recipient.origin_instance = p.home_instance
        \\JOIN instance local ON local.id = recipient.home_instance
        \\WHERE p.id = ?1 AND p.org_id = ?2 AND p.home_instance = ?3 AND p.origin_instance = ?3
        \\  AND local.id = ?4 AND p.home_instance <> local.id AND g.permission IN ('read','write')
        \\  AND NOT EXISTS (SELECT 1 FROM fed_tombstones WHERE table_name = 'notes' AND row_id = ?5)
        \\  AND NOT EXISTS (
        \\    SELECT 1 FROM fed_copy_tombstones t WHERE t.peer_id = ?3 AND t.project_id = ?1
        \\      AND t.table_name = 'notes' AND t.row_id = ?5 AND t.hlc >= ?6)
    , &.{
        .opt(note.project_id),            .opt(note.org_id),    .{ .text = replica.origin },
        .{ .text = replica.instance_id }, .{ .text = note.id }, .{ .text = replica.hlc },
    })) return error.ReplicaScopeChanged;
}

pub fn verifyReplica(db: sqlite.Db, arena: Allocator, expected: Intent) !void {
    const current = try matchClaim(db, arena, expected);
    try requireReplicaScope(db, current.note, current.replica orelse return error.InvalidIntent);
}

pub fn finalize(db: sqlite.Db, allocator: Allocator, intent: Intent) !i64 {
    return db.durableTransaction(Claim{ .allocator = allocator, .intent = intent }, finalizeTx);
}

pub fn discard(db: sqlite.Db, allocator: Allocator, intent: Intent) !void {
    try db.durableTransaction(Claim{ .allocator = allocator, .intent = intent }, discardTx);
}

const Claim = struct { allocator: Allocator, intent: Intent };

fn finalizeTx(claim: Claim, db: sqlite.Db) !i64 {
    var arena = std.heap.ArenaAllocator.init(claim.allocator);
    defer arena.deinit();
    const current = try matchClaim(db, arena.allocator(), claim.intent);
    const seq = if (current.replica) |replica| seq: {
        try requireReplicaScope(db, current.note, replica);
        break :seq try index_write.insertReplicaInTransaction(db, claim.allocator, current.note, replica.origin, replica.hlc);
    } else try index_write.insertInTransaction(db, claim.allocator, current.note);
    if (current.promotion) |promotion| try updatePromotion(db, "SET note_id = ?7 ", promotion, current.note.id);
    try deleteClaim(db, current);
    return seq;
}

fn discardTx(claim: Claim, db: sqlite.Db) !void {
    var arena = std.heap.ArenaAllocator.init(claim.allocator);
    defer arena.deinit();
    const current = try matchClaim(db, arena.allocator(), claim.intent);
    if (current.promotion) |promotion| {
        try updatePromotion(
            db,
            "SET status = 'pending', reviewer_id = NULL, reason = NULL, body = ?7, decided_at = NULL ",
            promotion,
            promotion.original_body,
        );
    }
    try deleteClaim(db, current);
}

const matchingPromotion =
    "WHERE id = ?1 AND org_id = ?2 AND status = 'accepted' AND note_id IS NULL " ++
    "AND (reviewer_id = ?3 OR (reviewer_id IS NULL AND NOT EXISTS (SELECT 1 FROM members WHERE id = ?3))) " ++
    "AND body = ?4 AND reason IS ?5 AND decided_at = ?6";

fn promotionValues(promotion: Promotion) [6]codes.Param {
    return .{
        .{ .text = promotion.lesson_id },
        .{ .text = promotion.org_id },
        .{ .text = promotion.reviewer_id },
        .{ .text = promotion.body },
        .opt(promotion.reason),
        .{ .int = promotion.decided_at },
    };
}

fn updatePromotion(db: sqlite.Db, comptime assignments: []const u8, promotion: Promotion, value: []const u8) !void {
    const changed = try codes.touched(db, "UPDATE lessons " ++ assignments ++ matchingPromotion ++ " RETURNING 1", &(promotionValues(promotion) ++ [1]codes.Param{.{ .text = value }}));
    if (changed != 1) return error.IntentConflict;
}

fn matchClaim(db: sqlite.Db, arena: Allocator, expected: Intent) !Intent {
    const current = try read(db, arena, expected.note.disk) orelse return error.IntentConflict;
    if (!equal(&current.staged_id, &expected.staged_id) or !equal(&current.payload_hash, &expected.payload_hash) or
        !equal(current.note.hash, expected.note.hash) or current.expected_size != expected.expected_size) return error.IntentConflict;
    return current;
}

fn deleteClaim(db: sqlite.Db, intent: Intent) !void {
    const changed = try codes.touched(
        db,
        "DELETE FROM pending_note_creates WHERE disk = ? AND staged_id = ? AND payload_hash = ? RETURNING 1",
        &.{ .{ .text = intent.note.disk }, .{ .text = &intent.staged_id }, .{ .text = &intent.payload_hash } },
    );
    if (changed != 1) return error.IntentConflict;
}

fn payloadHash(staged_id: StagedId, payload: []const u8) Digest {
    var hash = Sha256.init(.{});
    hash.update(&staged_id);
    hash.update(payload);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn validHex(value: []const u8) bool {
    for (value) |ch| if (!std.ascii.isDigit(ch) and (ch < 'a' or ch > 'f')) return false;
    return true;
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn sameId(value: ?[]const u8, id: []const u8) bool {
    return equal(value orelse return false, id);
}

fn validPromotion(note: index_write.NewNote, promotion: Promotion) bool {
    return promotion.lesson_id.len > 0 and promotion.org_id.len > 0 and promotion.reviewer_id.len > 0 and
        note.note_type == .lesson and sameId(note.org_id, promotion.org_id) and sameId(note.audit.?.org_id, promotion.org_id) and
        equal(std.mem.trimEnd(u8, note.body, "\n"), std.mem.trimEnd(u8, promotion.body, "\n"));
}

fn validIntent(note: index_write.NewNote, promotion: ?Promotion, replica: ?Replica) bool {
    const after_text = if (replica) |value| bytes: {
        if (promotion != null or note.audit != null or note.scope != .project) return false;
        _ = Clock.parse(value.hlc) catch return false;
        if (!equal(value.hlc[19..], value.origin) or value.instance_id.len == 0 or
            !std.unicode.utf8ValidateSlice(value.after_text)) return false;
        break :bytes value.after_text;
    } else bytes: {
        const audit = note.audit orelse return false;
        if (audit.id.len == 0) return false;
        if (promotion) |value| if (!validPromotion(note, value)) return false;
        break :bytes audit.after_text;
    };
    const location = vault.locate(note.disk) orelse return false;
    if (!equal(@tagName(location), @tagName(note.scope))) return false;
    switch (location) {
        .global => if (note.org_id != null or note.project_id != null or note.member_id != null) return false,
        .org => |org| if (!sameId(note.org_id, org) or note.project_id != null or note.member_id != null) return false,
        .project => |p| if (!sameId(note.org_id, p.org) or !sameId(note.project_id, p.project) or note.member_id != null) return false,
        .agent => |a| if (!sameId(note.org_id, a.org) or !sameId(note.member_id, a.member) or note.project_id != null) return false,
    }
    if (note.id.len == 0) return false;
    if (note.confidence) |confidence| if (!(confidence >= 0 and confidence <= 1)) return false;
    return vault.matchesHash(after_text, note.hash) and equal(vault.markdownBody(after_text), note.body);
}

const testing = std.testing;
const sample_text = "---\ntype: howto\n---\n# Manual\nDeploy with [REDACTED].";
const sample_hash = blk: {
    var digest: [Sha256.digest_length]u8 = undefined;
    @setEvalBranchQuota(10_000);
    Sha256.hash(sample_text, &digest, .{});
    break :blk std.fmt.bytesToHex(digest, .lower);
};
const sample: index_write.NewNote = .{
    .id = "note-id",
    .disk = "global/manual.md",
    .scope = .global,
    .note_type = .howto,
    .title = "Manual",
    .tags = &.{ "releases", "with \"quotes\"" },
    .source_agent = "writer",
    .confidence = 0.75,
    .created = 0,
    .updated = 1234,
    .hash = &sample_hash,
    .slug = "manual",
    .title_key = "manual",
    .body = "# Manual\nDeploy with [REDACTED].",
    .links = &.{"rollout"},
    .audit = .{
        .id = "write-id",
        .org_id = "writer-org",
        .actor = "writer",
        .after_text = sample_text,
        .at = 9876,
    },
};

fn installFixture(db: sqlite.Db) !void {
    try db.exec("CREATE TABLE orgs (id TEXT PRIMARY KEY)");
    try db.exec(@embedFile("migration_025"));
    try db.exec(@embedFile("migration_050"));
    try db.exec(@embedFile("migration_051"));
}

fn fixtureDb() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try installFixture(db);
    return db;
}

test "vault create intent survives database reopen and finalizes index and audit together" {
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/intent.db", .{fixture.sub_path});
    defer testing.allocator.free(path);
    const staged_id = "0123456789abcdef0123456789abcdef".*;
    {
        const db = try sqlite.Db.open(testing.allocator, path);
        defer db.close();
        try installFixture(db);
        try db.exec("CREATE TRIGGER require_durable BEFORE INSERT ON pending_note_creates WHEN (SELECT synchronous FROM pragma_synchronous) < 2 BEGIN SELECT RAISE(ABORT, 'fixture durability'); END");
        const prepared = try prepare(db, testing.allocator, sample, staged_id);
        try testing.expectEqual(sample_text.len, prepared.expected_size);
        try testing.expectEqual(@as(i64, 1), try db.synchronousLevel());
    }

    const db = try sqlite.Db.open(testing.allocator, path);
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const intents = try list(db, arena.allocator());
    try testing.expectEqual(1, intents.len);
    try testing.expectEqualDeep(sample, intents[0].note);
    try testing.expectEqual(null, intents[0].promotion);
    try testing.expectEqual(staged_id, intents[0].staged_id);
    try testing.expectEqual(sample_text.len, intents[0].expected_size);
    _ = try finalize(db, testing.allocator, intents[0]);
    try testing.expectEqual(null, try read(db, arena.allocator(), sample.disk));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE id = 'note-id'", &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM notes_fts WHERE notes_fts MATCH 'REDACTED'", &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM note_links WHERE src_id = 'note-id' AND target = 'rollout'", &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM note_writes WHERE id = 'write-id' AND op = 'create' AND after_text = ?", &.{.{ .text = sample_text }}));
    try testing.expectError(error.IntentConflict, prepare(db, testing.allocator, sample, staged_id));
}

test "vault create intent reserves unique paths and identities and rolls back an audit failure" {
    const db = try fixtureDb();
    defer db.close();
    const staged_id = "0123456789abcdef0123456789abcdef".*;
    const other_id = "fedcba9876543210fedcba9876543210".*;
    const intent = try prepare(db, testing.allocator, sample, staged_id);
    var competing = sample;
    competing.id = "another-note";
    competing.audit.?.id = "another-write";
    try testing.expectError(error.IntentConflict, prepare(db, testing.allocator, competing, other_id));
    competing.disk = "global/elsewhere.md";
    try testing.expectError(error.IntentConflict, prepare(db, testing.allocator, competing, staged_id));
    try db.exec("CREATE TRIGGER reject_audit BEFORE INSERT ON note_writes BEGIN SELECT RAISE(ABORT, 'fixture audit failure'); END");
    try testing.expectError(error.Constraint, finalize(db, testing.allocator, intent));
    try testing.expectEqual(@as(i64, 1), try db.synchronousLevel());
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes_fts", &.{}));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
    try db.exec("DROP TRIGGER reject_audit");
    try discard(db, testing.allocator, intent);
    const replacement = try prepare(db, testing.allocator, sample, other_id);
    try testing.expectError(error.IntentConflict, discard(db, testing.allocator, intent));
    _ = try finalize(db, testing.allocator, replacement);
}

test "vault create intent preserves corrupt or conflicting prior state" {
    const db = try fixtureDb();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var invalid = sample;
    invalid.hash = "wrong";
    const staged_id = "0123456789abcdef0123456789abcdef".*;
    try testing.expectError(error.InvalidIntent, prepare(db, testing.allocator, invalid, staged_id));
    const intent = try prepare(db, testing.allocator, sample, staged_id);
    try db.exec("UPDATE pending_note_creates SET expected_size = expected_size - 1");
    try testing.expectError(error.CorruptIntent, read(db, arena.allocator(), sample.disk));
    try testing.expectError(error.CorruptIntent, finalize(db, testing.allocator, intent));
    try db.exec("UPDATE pending_note_creates SET expected_size = expected_size + 1, payload = '{}'");
    try testing.expectError(error.CorruptIntent, discard(db, testing.allocator, intent));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
    try codes.execute(db,
        \\INSERT INTO notes(id, disk, scope, type, title, tags, created, updated, hash, slug, title_key)
        \\VALUES (?, ?, 'global', 'fact', 'other', '[]', 0, 0, 'other', 'other', 'other')
    , &.{ .{ .text = sample.id }, .{ .text = sample.disk } });
    try testing.expectError(error.IntentConflict, read(db, arena.allocator(), sample.disk));
    var independent = sample;
    independent.id = "independent-note";
    independent.disk = "global/independent.md";
    independent.audit.?.id = "independent-audit";
    _ = try prepare(db, testing.allocator, independent, "abcdef0123456789abcdef0123456789".*);
    const recoverable = try list(db, arena.allocator());
    try testing.expectEqual(@as(usize, 1), recoverable.len);
    try testing.expectEqualStrings(independent.id, recoverable[0].note.id);
    try testing.expectError(error.IntentConflict, finalize(db, testing.allocator, intent));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
}

const sample_promotion: Promotion = .{
    .lesson_id = "lesson-id",
    .org_id = "writer-org",
    .reviewer_id = "reviewer",
    .original_body = "Initial lesson",
    .body = sample.body,
    .reason = "checked",
    .decided_at = 9876,
};
const promoted_note: index_write.NewNote = blk: {
    var note = sample;
    note.disk = "orgs/writer-org/org/manual.md";
    note.scope = .org;
    note.org_id = sample_promotion.org_id;
    note.note_type = .lesson;
    break :blk note;
};
const promoted_stage = "0123456789abcdef0123456789abcdef".*;
const alternate_stage = "fedcba9876543210fedcba9876543210".*;

fn installPromotionFixture(db: sqlite.Db) !void {
    try db.exec("CREATE TABLE tasks (id TEXT PRIMARY KEY); CREATE TABLE members (id TEXT PRIMARY KEY)");
    try db.exec(@embedFile("migration_026"));
    try db.exec(
        \\INSERT INTO orgs (id) VALUES ('writer-org');
        \\INSERT INTO tasks (id) VALUES ('task-id');
        \\INSERT INTO members (id) VALUES ('reviewer');
        \\INSERT INTO lessons (id, task_id, org_id, author_handle, body, scope, type, confidence, status, created_at)
        \\VALUES ('lesson-id', 'task-id', 'writer-org', 'writer', 'Initial lesson', 'org', 'lesson', 0.75, 'pending', 0);
    );
}

fn expectPendingLesson(db: sqlite.Db) !void {
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM lessons WHERE id = 'lesson-id' AND status = 'pending' AND body = 'Initial lesson'
        \\  AND reviewer_id IS NULL AND reason IS NULL AND note_id IS NULL AND decided_at IS NULL
    , &.{}));
}

test "vault create intent persists promotion and links the exact note on recovery" {
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/promotion.db", .{fixture.sub_path});
    defer testing.allocator.free(path);
    {
        const db = try sqlite.Db.open(testing.allocator, path);
        defer db.close();
        try installFixture(db);
        try installPromotionFixture(db);
        try db.exec("CREATE TRIGGER require_durable BEFORE UPDATE ON lessons WHEN (SELECT synchronous FROM pragma_synchronous) < 2 BEGIN SELECT RAISE(ABORT, 'fixture durability'); END");
        _ = try preparePromotion(db, testing.allocator, promoted_note, promoted_stage, sample_promotion);
        try testing.expect(try codes.exists(db, "SELECT 1 FROM lessons " ++ matchingPromotion, &promotionValues(sample_promotion)));
        try testing.expectEqual(@as(i64, 1), try db.synchronousLevel());

        var competitor = promoted_note;
        competitor.id = "competing-note";
        competitor.disk = "orgs/writer-org/org/competing.md";
        competitor.audit.?.id = "competing-audit";
        try testing.expectError(error.IntentConflict, preparePromotion(db, testing.allocator, competitor, alternate_stage, sample_promotion));
    }

    const db = try sqlite.Db.open(testing.allocator, path);
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const intents = try list(db, arena.allocator());
    try testing.expectEqual(1, intents.len);
    try testing.expectEqualDeep(sample_promotion, intents[0].promotion.?);
    try testing.expectEqualDeep(promoted_note, intents[0].note);
    _ = try finalize(db, testing.allocator, intents[0]);
    try testing.expect(try codes.exists(db,
        \\SELECT 1 FROM lessons l JOIN notes n ON n.id = l.note_id JOIN note_writes w ON w.note_id = n.id
        \\WHERE l.id = 'lesson-id' AND l.status = 'accepted' AND l.note_id = 'note-id' AND l.reviewer_id = 'reviewer'
        \\  AND l.body = ? AND l.reason = 'checked' AND l.decided_at = 9876 AND w.id = 'write-id'
    , &.{.{ .text = sample_promotion.body }}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
}

test "vault create intent rolls back a colliding lesson claim and all finalization writes on link failure" {
    const db = try fixtureDb();
    defer db.close();
    try installPromotionFixture(db);
    const occupied = try prepare(db, testing.allocator, promoted_note, alternate_stage);
    try testing.expectError(error.IntentConflict, preparePromotion(db, testing.allocator, promoted_note, promoted_stage, sample_promotion));
    try expectPendingLesson(db);
    try discard(db, testing.allocator, occupied);
    try db.exec("CREATE TRIGGER fail_reserve BEFORE INSERT ON pending_note_creates BEGIN SELECT RAISE(ABORT, 'fixture reservation failure'); END");
    try testing.expectError(error.Constraint, preparePromotion(db, testing.allocator, promoted_note, promoted_stage, sample_promotion));
    try expectPendingLesson(db);
    try db.exec("DROP TRIGGER fail_reserve");
    const intent = try preparePromotion(db, testing.allocator, promoted_note, promoted_stage, sample_promotion);
    try db.exec("CREATE TRIGGER fail_link BEFORE UPDATE OF note_id ON lessons BEGIN SELECT RAISE(ABORT, 'fixture link failure'); END");
    try testing.expectError(error.Constraint, finalize(db, testing.allocator, intent));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM lessons " ++ matchingPromotion, &promotionValues(sample_promotion)));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes UNION ALL SELECT 1 FROM note_writes UNION ALL SELECT 1 FROM notes_fts", &.{}));
    try db.exec("DROP TRIGGER fail_link");
    _ = try finalize(db, testing.allocator, intent);
}

test "vault create intent checks the promotion checksum and reverts only its exact lesson claim" {
    const db = try fixtureDb();
    defer db.close();
    try installPromotionFixture(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var promotion = sample_promotion;
    promotion.reason = null;
    const intent = try preparePromotion(db, testing.allocator, promoted_note, promoted_stage, promotion);
    try db.exec("UPDATE pending_note_creates SET payload = replace(payload, 'Initial lesson', 'Changed lesson')");
    try testing.expectError(error.CorruptIntent, discard(db, testing.allocator, intent));
    try db.exec("UPDATE pending_note_creates SET payload = replace(payload, 'Changed lesson', 'Initial lesson')");
    try db.exec("UPDATE lessons SET reason = 'new decision'");
    try testing.expectError(error.IntentConflict, finalize(db, testing.allocator, intent));
    try testing.expectError(error.IntentConflict, discard(db, testing.allocator, intent));
    try testing.expectEqual(0, (try list(db, arena.allocator())).len);
    try testing.expect(try codes.exists(db, "SELECT 1 FROM lessons WHERE reason = 'new decision' AND status = 'accepted'", &.{}));
    try db.exec("UPDATE lessons SET reason = NULL");
    try db.exec("CREATE TRIGGER fail_discard BEFORE DELETE ON pending_note_creates BEGIN SELECT RAISE(ABORT, 'fixture discard failure'); END");
    try testing.expectError(error.Constraint, discard(db, testing.allocator, intent));
    try testing.expect(try codes.exists(db, "SELECT 1 FROM lessons " ++ matchingPromotion, &promotionValues(promotion)));
    try db.exec("DROP TRIGGER fail_discard");
    try discard(db, testing.allocator, intent);
    try expectPendingLesson(db);
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
    const replacement = try preparePromotion(db, testing.allocator, promoted_note, alternate_stage, promotion);
    try testing.expectError(error.IntentConflict, discard(db, testing.allocator, intent));
    _ = try finalize(db, testing.allocator, replacement);
}

test "vault create intent survives the bound reviewer's foreign key tombstone" {
    const db = try fixtureDb();
    defer db.close();
    try installPromotionFixture(db);
    const first = try preparePromotion(db, testing.allocator, promoted_note, promoted_stage, sample_promotion);
    try db.exec("UPDATE lessons SET reviewer_id = NULL WHERE id = 'lesson-id'");
    try testing.expectError(error.IntentConflict, discard(db, testing.allocator, first));
    try db.exec("UPDATE lessons SET reviewer_id = 'reviewer' WHERE id = 'lesson-id'");
    try db.exec("DELETE FROM members WHERE id = 'reviewer'");
    try discard(db, testing.allocator, first);
    try expectPendingLesson(db);

    try db.exec("INSERT INTO members (id) VALUES ('reviewer')");
    const second = try preparePromotion(db, testing.allocator, promoted_note, alternate_stage, sample_promotion);
    try db.exec("DELETE FROM members WHERE id = 'reviewer'");
    _ = try finalize(db, testing.allocator, second);
    try testing.expect(try codes.exists(
        db,
        "SELECT 1 FROM lessons WHERE id = 'lesson-id' AND status = 'accepted' AND note_id = 'note-id' AND reviewer_id IS NULL",
        &.{},
    ));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
}

test "replicated note create publishes exact bytes and recovers after index interruption" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const io = testing.io;
    const app_mod = @import("../app.zig");
    const migrate = @import("../db/migrate.zig");
    const store = @import("create_store.zig");
    const attachDb = struct {
        fn run(handle: sqlite.Db, state: *app_mod.State) void {
            state.db = handle.handle;
        }
    }.run;
    const disk = "orgs/source/projects/project/nested/note.md";
    const path = "memory/" ++ disk;
    const bytes = "---\r\ntype: fact\r\n---\r\n\r\n# Café\r\nRelease [[fresh]]\r\n  \r\n";
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const note: index_write.NewNote = .{
        .id = "note",
        .disk = disk,
        .scope = .project,
        .org_id = "source",
        .project_id = "project",
        .note_type = .fact,
        .title = "Café",
        .tags = &.{"home"},
        .confidence = 0.75,
        .created = 1,
        .updated = 2,
        .hash = &hash,
        .slug = "note",
        .title_key = "café",
        .body = vault.markdownBody(bytes),
        .links = &.{"fresh"},
    };
    const replica: Replica = .{
        .origin = "peer",
        .hlc = "0000000000002-0000-peer",
        .instance_id = "self",
        .after_text = bytes,
    };
    for ([_]bool{ false, true }) |interrupted| {
        var fixture = testing.tmpDir(.{});
        defer fixture.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const dir_path = try fixture.dir.realPathFileAlloc(io, ".", alloc);
        const db_path = try std.fs.path.join(alloc, &.{ dir_path, "state.sqlite" });
        var app = app_mod.App.init(testing.allocator, io);
        defer app.deinit();
        {
            const db = try sqlite.Db.open(alloc, db_path);
            defer db.close();
            app.withLock(db, attachDb);
            _ = try migrate.run(db, &migrate.embedded);
            try db.exec(
                \\INSERT INTO instance (id, created_at) VALUES ('self', 1);
                \\INSERT INTO peers (id, name, url, public_key, paired_at)
                \\VALUES ('peer', 'Peer', 'https://peer.invalid', 'test-key', 1);
                \\INSERT INTO orgs (id, slug, name, created_at, home_instance, origin_instance)
                \\VALUES ('source', 'source', 'Source', 1, 'peer', 'peer'),
                \\       ('recipient', 'recipient', 'Recipient', 1, 'self', 'peer');
                \\INSERT INTO projects (id, org_id, key, name, created_at, home_instance, origin_instance)
                \\VALUES ('project', 'source', 'PR', 'Project', 1, 'peer', 'peer');
                \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at, origin_instance)
                \\VALUES ('grant', 'project', 'recipient', 'read', 'remote', 1, 'peer');
                \\DELETE FROM fed_dirty;
            );
            var invalid = note;
            invalid.disk = "orgs/recipient/projects/project/nested/note.md";
            try testing.expectError(error.InvalidIntent, prepareReplica(db, alloc, invalid, promoted_stage, replica));
            invalid = note;
            invalid.hash = &sample_hash;
            try testing.expectError(error.InvalidIntent, prepareReplica(db, alloc, invalid, promoted_stage, replica));
            try db.exec(
                \\INSERT INTO fed_tombstones (table_name, row_id, hlc, origin_instance)
                \\VALUES ('notes', 'note', '0000000000003-0000-peer', 'peer');
            );
            try testing.expectError(error.ReplicaScopeChanged, prepareReplica(db, alloc, note, promoted_stage, replica));
            try db.exec("DELETE FROM fed_tombstones");
            try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
            if (interrupted) {
                try db.exec(
                    \\CREATE TRIGGER blocked_replica_before_index BEFORE INSERT ON notes
                    \\BEGIN SELECT RAISE(ABORT, 'fixture interrupted settlement'); END
                );
                try testing.expectError(error.Constraint, store.publishReplica(&app, alloc, fixture.dir, note, replica));
                try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes", &.{}));
                try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
                try testing.expectEqualStrings(bytes, try fixture.dir.readFileAlloc(io, path, alloc, .limited(200)));
            } else {
                const parent = try vault_write.openParent(io, fixture.dir, disk, true);
                defer parent.dir.close(io);
                try parent.dir.writeFile(io, .{ .sub_path = parent.leaf, .data = "existing work" });
                try testing.expectError(error.PathAlreadyExists, store.publishReplica(&app, alloc, fixture.dir, note, replica));
                try testing.expectEqualStrings("existing work", try fixture.dir.readFileAlloc(io, path, alloc, .limited(200)));
                try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
                try parent.dir.deleteFile(io, parent.leaf);
                _ = try prepareReplica(db, alloc, note, promoted_stage, replica);
                var staged = try vault_write.stageFor(io, fixture.dir, disk, bytes, promoted_stage);
                defer staged.deinit(io) catch unreachable;
                try testing.expect(!try store.resumeReplica(db, alloc, io, dir_path, note.id, "project", "other-peer"));
                try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
                try testing.expect(!try store.resumeReplica(db, alloc, io, dir_path, note.id, "project", replica.origin));
                try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
                const created = try store.publishReplica(&app, alloc, fixture.dir, note, replica);
                try testing.expectEqualStrings(note.id, created.id);
                var duplicate = note;
                duplicate.disk = "orgs/source/projects/project/different.md";
                try testing.expectError(error.IntentConflict, prepareReplica(db, alloc, duplicate, promoted_stage, replica));
                duplicate = note;
                duplicate.id = "different";
                try testing.expectError(error.IntentConflict, prepareReplica(db, alloc, duplicate, promoted_stage, replica));
            }
        }
        const db = try sqlite.Db.open(alloc, db_path);
        defer db.close();
        app.withLock(db, attachDb);
        if (interrupted) {
            try db.exec("DROP TRIGGER blocked_replica_before_index; UPDATE peers SET revoked_at = 3 WHERE id = 'peer'");
            const pending = (try read(db, alloc, disk)).?;
            try testing.expectEqualStrings(bytes, pending.bytes());
            try testing.expectError(error.ReplicaScopeChanged, finalize(db, alloc, pending));
            try testing.expect(!try codes.exists(db, "SELECT 1 FROM notes", &.{}));
            try db.exec("UPDATE peers SET revoked_at = NULL WHERE id = 'peer'; UPDATE grants SET origin_instance = NULL");
            try testing.expectError(error.ReplicaScopeChanged, finalize(db, alloc, pending));
            try db.exec("UPDATE grants SET origin_instance = 'peer'");
        }
        try store.recover(&app, dir_path, alloc);
        try store.recover(&app, dir_path, alloc);
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_creates", &.{}));
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_writes UNION ALL SELECT 1 FROM fed_dirty WHERE table_name = 'notes'", &.{}));
        try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_state WHERE key = 'applying' AND value = '0'", &.{}));
        try testing.expect(try codes.exists(db,
            \\SELECT 1 FROM notes n JOIN notes_fts f ON f.rowid = n.seq JOIN note_links l ON l.src_id = n.id
            \\WHERE n.id = 'note' AND n.origin_instance = 'peer' AND n.hlc = ? AND n.hash = ? AND n.confidence = 0.75
            \\  AND l.target = 'fresh' AND notes_fts MATCH 'release'
        , &.{ .{ .text = replica.hlc }, .{ .text = &hash } }));
        try testing.expectEqualStrings(bytes, try fixture.dir.readFileAlloc(io, path, alloc, .limited(200)));
    }
}
