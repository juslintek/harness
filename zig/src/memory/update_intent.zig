const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const Clock = @import("../federation/feed_capture.zig").Clock;
const vault = @import("vault.zig");
const replacement = @import("vault_replace.zig");
const index = @import("update_index.zig");

const Allocator = std.mem.Allocator;
const Version = replacement.Version;
const equal = std.mem.eql;

pub const PendingOperation = enum { edit, deletion };

pub fn pendingOperation(db: sqlite.Db, disk: []const u8) !?PendingOperation {
    const stmt = try codes.prepared(db,
        \\SELECT CASE WHEN json_valid(payload)
        \\  THEN json_type(payload, '$.delete') = 'object' OR json_type(payload, '$.replica_delete') = 'object'
        \\  ELSE 0 END
        \\FROM pending_note_updates WHERE disk = ?
    , &.{.{ .text = disk }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return if (stmt.int(0) == 1) .deletion else .edit;
}

pub const ReplicaUpdate = index.ReplicaUpdate;
pub const ReplicaDelete = index.ReplicaDelete;

pub const Change = union(enum) {
    update: index.UpdateNote,
    delete: index.DeleteNote,
    replica: ReplicaUpdate,
    replica_delete: ReplicaDelete,

    fn disk(change: Change) []const u8 {
        return switch (change) {
            inline else => |note| note.disk,
        };
    }

    fn id(change: Change) []const u8 {
        return switch (change) {
            inline else => |note| note.id,
        };
    }

    fn baseHash(change: Change) []const u8 {
        return switch (change) {
            inline else => |note| note.base_hash,
        };
    }

    fn newVersion(change: Change) !?Version {
        return switch (change) {
            .update => |note| try checkedVersion(note.audit.after_text orelse return error.InvalidIntent, note.hash),
            .delete => |note| if (note.audit.after_text == null) null else error.InvalidIntent,
            .replica => |note| version: {
                try validateStamp(note.hlc, note.origin);
                if (!std.unicode.utf8ValidateSlice(note.after_text)) return error.InvalidIntent;
                break :version try checkedVersion(note.after_text, note.hash);
            },
            .replica_delete => |note| version: {
                try validateStamp(note.hlc, note.origin);
                break :version null;
            },
        };
    }
};

fn validateStamp(hlc: []const u8, origin: []const u8) !void {
    _ = Clock.parse(hlc) catch return error.InvalidIntent;
    if (!equal(u8, hlc[19..], origin)) return error.InvalidIntent;
}

fn checkedVersion(bytes: []const u8, hash: []const u8) !Version {
    const version = Version.fromBytes(bytes);
    if (!equal(u8, &version.hash, hash)) return error.InvalidIntent;
    return version;
}

const Intent = struct {
    change: Change,
    staged_id: replacement.StagedId,
    before: Version,
    after: ?Version,
    digest: [64]u8,
    committed: bool = false,

    fn sameBytes(self: Intent) bool {
        return if (self.after) |after| equal(u8, &self.before.hash, &after.hash) else false;
    }

    fn params(self: *const Intent) [3]codes.Param {
        return .{ .{ .text = self.change.disk() }, .{ .text = &self.staged_id }, .{ .text = &self.digest } };
    }
};

const Reservation = struct {
    intent: Intent,
    payload: []const u8,

    fn insert(reservation: Reservation, db: sqlite.Db) !void {
        const intent = reservation.intent;
        switch (intent.change) {
            .replica => |note| try index.requireReplicaBase(db, note),
            .replica_delete => |note| try index.requireReplicaBase(db, note),
            else => {},
        }
        const changed = try codes.touched(db,
            \\INSERT INTO pending_note_updates (disk, note_id, staged_id, before_size, payload, payload_hash)
            \\SELECT disk, id, ?4, ?5, ?6, ?7 FROM notes WHERE disk = ?1 AND id = ?2 AND hash = ?3
            \\AND NOT EXISTS (SELECT 1 FROM pending_note_creates WHERE disk = ?1 OR note_id = ?2)
            \\ON CONFLICT DO NOTHING RETURNING 1
        , &.{
            .{ .text = intent.change.disk() },
            .{ .text = intent.change.id() },
            .{ .text = &intent.before.hash },
            .{ .text = &intent.staged_id },
            .{ .int = @intCast(intent.before.size) },
            .{ .text = reservation.payload },
            .{ .text = &intent.digest },
        });
        if (changed != 1) return error.StaleNote;
    }
};

const Finalization = struct {
    arena: Allocator,
    intent: Intent,

    fn settle(finalization: Finalization, db: sqlite.Db) !void {
        const changed = try codes.touched(db,
            \\UPDATE pending_note_updates SET committed = 1
            \\WHERE disk = ?1 AND staged_id = ?2 AND payload_hash = ?3 AND committed = 0 RETURNING 1
        , &finalization.intent.params());
        if (changed != 1) return error.IntentConflict;
        switch (finalization.intent.change) {
            .update => |note| _ = try index.updateInTransaction(db, finalization.arena, note),
            .delete => |note| try index.deleteInTransaction(db, finalization.arena, note),
            .replica => |note| try index.replicaInTransaction(db, finalization.arena, note),
            .replica_delete => |note| try index.replicaDeleteInTransaction(db, note),
        }
    }
};

fn forget(intent: Intent, db: sqlite.Db) !void {
    const changed = try codes.touched(db,
        \\DELETE FROM pending_note_updates
        \\WHERE disk = ?1 AND staged_id = ?2 AND payload_hash = ?3 AND committed = ?4 RETURNING 1
    , &(intent.params() ++ [1]codes.Param{.{ .int = @intFromBool(intent.committed) }}));
    if (changed != 1) return error.IntentConflict;
}

fn clear(db: sqlite.Db, io: std.Io, home: std.Io.Dir, intent: Intent) !void {
    if (if (intent.committed) intent.before else intent.after) |version|
        try replacement.discardSibling(io, home, intent.change.disk(), intent.staged_id, version);
    try db.durableTransaction(intent, forget);
}

fn finish(db: sqlite.Db, arena: Allocator, io: std.Io, home: std.Io.Dir, intent: Intent) !void {
    try db.durableTransaction(Finalization{ .arena = arena, .intent = intent }, Finalization.settle);
    var committed = intent;
    committed.committed = true;
    clear(db, io, home, committed) catch |err| std.log.warn("memory update cleanup deferred: {t}", .{err});
}

pub fn apply(db: sqlite.Db, arena: Allocator, io: std.Io, home: std.Io.Dir, before: Version, change: Change) !void {
    const after = try change.newVersion();
    const disk = change.disk();
    if (!equal(u8, &before.hash, change.baseHash()) or vault.locate(disk) == null) return error.InvalidIntent;
    const staged_id = try replacement.newStagedId(io);
    const payload = switch (change) {
        .update => |note| try std.json.Stringify.valueAlloc(arena, note, .{}),
        .delete => |note| try std.json.Stringify.valueAlloc(arena, .{ .delete = note }, .{}),
        .replica => |note| try std.json.Stringify.valueAlloc(arena, .{ .replica = note }, .{}),
        .replica_delete => |note| try std.json.Stringify.valueAlloc(arena, .{ .replica_delete = note }, .{}),
    };
    const intent: Intent = .{
        .change = change,
        .staged_id = staged_id,
        .before = before,
        .after = after,
        .digest = payloadDigest(staged_id, before.size, payload),
    };
    if (intent.sameBytes()) try replacement.checkCurrent(io, home, disk, before);
    try db.durableTransaction(Reservation{ .intent = intent, .payload = payload }, Reservation.insert);
    switch (change) {
        .update => |note| if (!intent.sameBytes()) try publishUpdate(db, io, home, intent, note.audit.after_text.?),
        .replica => |note| if (!intent.sameBytes()) try publishUpdate(db, io, home, intent, note.after_text),
        .delete, .replica_delete => replacement.remove(io, home, disk, staged_id, before) catch |err| {
            if (err != error.PostRemovalConflict and err != error.PostRemovalSyncFailure) {
                const state = replacement.inspectRemoval(io, home, disk, staged_id, before) catch .conflict;
                if (state == .unpublished) clear(db, io, home, intent) catch |cleanup| {
                    std.log.warn("memory delete reservation retained: {t}", .{cleanup});
                };
            }
            return err;
        },
    }
    try finish(db, arena, io, home, intent);
}

fn publishUpdate(db: sqlite.Db, io: std.Io, home: std.Io.Dir, intent: Intent, after_text: []const u8) !void {
    const disk = intent.change.disk();
    replacement.stageFor(io, home, disk, intent.staged_id, intent.before, after_text) catch |err| {
        clear(db, io, home, intent) catch |cleanup| std.log.warn("memory update stage cleanup deferred: {t}", .{cleanup});
        return err;
    };
    replacement.exchange(io, home, disk, intent.staged_id, intent.before, intent.after.?) catch |err| {
        if (err != error.PostExchangeConflict and err != error.PostExchangeSyncFailure) {
            clear(db, io, home, intent) catch |cleanup| std.log.warn("memory update stage cleanup deferred: {t}", .{cleanup});
        }
        return err;
    };
}

fn payloadDigest(staged_id: replacement.StagedId, before_size: u64, payload: []const u8) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var size: [8]u8 = undefined;
    std.mem.writeInt(u64, &size, before_size, .little);
    hasher.update(&staged_id);
    hasher.update(&size);
    hasher.update(payload);
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

fn load(arena: Allocator, stmt: sqlite.Stmt) !Intent {
    const disk = (try stmt.text(0)) orelse return error.InvalidIntent;
    const id = (try stmt.text(1)) orelse return error.InvalidIntent;
    const raw_stage = (try stmt.text(2)) orelse return error.InvalidIntent;
    const before_size = std.math.cast(u64, stmt.int(3)) orelse return error.InvalidIntent;
    const payload = (try stmt.text(4)) orelse return error.InvalidIntent;
    const raw_digest = (try stmt.text(5)) orelse return error.InvalidIntent;
    if (raw_stage.len != @sizeOf(replacement.StagedId)) return error.InvalidIntent;
    const staged_id = raw_stage[0..@sizeOf(replacement.StagedId)].*;
    _ = try replacement.siblingName(staged_id);
    const digest = payloadDigest(staged_id, before_size, payload);
    if (!equal(u8, raw_digest, &digest)) return error.InvalidIntent;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{ .allocate = .alloc_always });
    if (parsed != .object) return error.InvalidIntent;
    const change: Change = if (parsed.object.get("delete")) |note|
        .{ .delete = try std.json.parseFromValueLeaky(index.DeleteNote, arena, note, .{}) }
    else if (parsed.object.get("replica")) |note|
        .{ .replica = try std.json.parseFromValueLeaky(ReplicaUpdate, arena, note, .{}) }
    else if (parsed.object.get("replica_delete")) |note|
        .{ .replica_delete = try std.json.parseFromValueLeaky(ReplicaDelete, arena, note, .{}) }
    else
        .{ .update = try std.json.parseFromValueLeaky(index.UpdateNote, arena, parsed, .{}) };
    if (!equal(u8, change.disk(), disk) or !equal(u8, change.id(), id) or vault.locate(disk) == null or
        change.baseHash().len != 64) return error.InvalidIntent;
    return .{
        .change = change,
        .staged_id = staged_id,
        .before = .{ .size = before_size, .hash = change.baseHash()[0..64].* },
        .after = try change.newVersion(),
        .digest = digest,
        .committed = stmt.int(6) == 1,
    };
}

fn recoverOne(db: sqlite.Db, arena: Allocator, io: std.Io, home: std.Io.Dir, intent: Intent) !void {
    if (intent.committed) return clear(db, io, home, intent);
    const disk = intent.change.disk();
    if (intent.sameBytes()) {
        if (intent.change != .replica) return clear(db, io, home, intent);
        try replacement.checkCurrent(io, home, disk, intent.before);
        return finish(db, arena, io, home, intent);
    }
    if (intent.after) |after| {
        switch (try replacement.inspect(io, home, disk, intent.staged_id, intent.before, after)) {
            .unstaged, .staged => try clear(db, io, home, intent),
            .published => try finish(db, arena, io, home, intent),
            .conflict => return error.ReplacementConflict,
        }
    } else {
        switch (try replacement.inspectRemoval(io, home, disk, intent.staged_id, intent.before)) {
            .unpublished => try clear(db, io, home, intent),
            .removed => try finish(db, arena, io, home, intent),
            .conflict => return error.ReplacementConflict,
        }
    }
}

const select_pending = "SELECT disk, note_id, staged_id, before_size, payload, payload_hash, committed FROM pending_note_updates";

pub const ReplicaRecovery = enum { missing, recovered, newer };

pub fn resumeReplica(db: sqlite.Db, arena: Allocator, io: std.Io, home: []const u8, disk: []const u8, id: []const u8, origin: []const u8, hlc: []const u8) !ReplicaRecovery {
    const intent = blk: {
        const stmt = try codes.prepared(db, select_pending ++ " WHERE disk = ? AND note_id = ?", &.{ .{ .text = disk }, .{ .text = id } });
        defer stmt.finalize();
        if (!try stmt.step()) return .missing;
        break :blk try load(arena, stmt);
    };
    switch (intent.change) {
        inline .replica, .replica_delete => |note| {
            if (!equal(u8, note.origin, origin)) return .missing;
            if (std.mem.order(u8, note.hlc, hlc) == .gt) return .newer;
        },
        else => return .missing,
    }
    const home_dir = try std.Io.Dir.cwd().openDir(io, home, .{ .iterate = true });
    defer home_dir.close(io);
    try recoverOne(db, arena, io, home_dir, intent);
    return .recovered;
}

pub fn recover(db: sqlite.Db, arena: Allocator, io: std.Io, home: std.Io.Dir) !void {
    var pending: std.ArrayList(Intent) = .empty;
    {
        const stmt = try db.prepare(select_pending);
        defer stmt.finalize();
        while (try stmt.step()) {
            const intent = load(arena, stmt) catch |err| {
                std.log.warn("memory update retained an invalid reservation: {t}", .{err});
                continue;
            };
            try pending.append(arena, intent);
        }
    }
    for (pending.items) |intent| recoverOne(db, arena, io, home, intent) catch |err| {
        std.log.warn("memory update recovery deferred for note {s}: {t}", .{ intent.change.id(), err });
    };
}

test "pending note edit recovery settles an exchanged file or abandons a staged edit" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const disk = "global/manual.md";
    const before_text = "# Manual\nOld guidance\n";
    const after_text = "# Revised manual\nNew guidance\n";
    const before = Version.fromBytes(before_text);
    const after = Version.fromBytes(after_text);
    const Phase = enum { published, staged, partial };
    for ([_]Phase{ .published, .staged, .partial }) |phase| {
        const published = phase == .published;
        var fixture = testing.tmpDir(.{});
        defer fixture.cleanup();
        try fixture.dir.createDir(io, "memory", .fromMode(0o700));
        try fixture.dir.createDir(io, "memory/global", .fromMode(0o700));
        try fixture.dir.writeFile(io, .{ .sub_path = "memory/" ++ disk, .data = before_text });
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const db = try sqlite.Db.open(allocator, ":memory:");
        defer db.close();
        try db.exec("CREATE TABLE orgs (id TEXT PRIMARY KEY)");
        try db.exec(@embedFile("migration_025"));
        try db.exec(@embedFile("migration_050"));
        try db.exec(@embedFile("migration_051"));
        try codes.execute(db,
            \\INSERT INTO notes (id, disk, scope, type, title, tags, created, updated, hash, slug, title_key)
            \\VALUES ('note', 'global/manual.md', 'global', 'fact', 'Manual', '[]', 1, 1, ?, 'manual', 'manual')
        , &.{.{ .text = &before.hash }});
        try db.exec(
            \\CREATE TRIGGER blocked_audit BEFORE INSERT ON note_writes
            \\BEGIN SELECT RAISE(ABORT, 'fixture blocked audit'); END
        );
        try testing.expectError(error.Constraint, apply(db, allocator, io, fixture.dir, before, .{ .update = .{
            .id = "note",
            .disk = disk,
            .base_hash = &before.hash,
            .note_type = .howto,
            .title = "Revised manual",
            .tags = &.{},
            .updated = 2,
            .hash = &after.hash,
            .title_key = "revised manual",
            .body = after_text,
            .links = &.{"guidance"},
            .audit = .{ .id = "update", .org_id = "test", .actor = "writer", .before_text = before_text, .after_text = after_text, .at = 2 },
        } }));
        try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE title = 'Manual'", &.{}));
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_writes", &.{}));
        const intent = intent: {
            const stmt = try db.prepare("SELECT disk, note_id, staged_id, before_size, payload, payload_hash, committed FROM pending_note_updates");
            defer stmt.finalize();
            try testing.expect(try stmt.step());
            break :intent try load(allocator, stmt);
        };
        try testing.expectEqual(replacement.State.published, try replacement.inspect(io, fixture.dir, disk, intent.staged_id, before, after));
        if (!published) try replacement.exchange(io, fixture.dir, disk, intent.staged_id, after, before);
        if (phase == .partial) {
            try replacement.discardSibling(io, fixture.dir, disk, intent.staged_id, after);
            const partial = try std.fmt.allocPrint(allocator, "memory/global/.note-replace-{s}.part", .{intent.staged_id});
            try fixture.dir.writeFile(io, .{ .sub_path = partial, .data = "partial" });
        }
        try db.exec("DROP TRIGGER blocked_audit");
        try recover(db, allocator, io, fixture.dir);
        try recover(db, allocator, io, fixture.dir);
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_updates", &.{}));
        try testing.expectEqual(published, try codes.exists(db, "SELECT 1 FROM note_writes WHERE id = 'update' AND op = 'update'", &.{}));
        try testing.expectEqual(published, try codes.exists(db, "SELECT 1 FROM notes_fts WHERE notes_fts MATCH 'revised'", &.{}));
        const bytes = try fixture.dir.readFileAlloc(io, "memory/" ++ disk, allocator, .limited(100));
        try testing.expectEqualStrings(if (published) after_text else before_text, bytes);
        const parent = try fixture.dir.openDir(io, "memory/global", .{ .iterate = true });
        defer parent.close(io);
        const sibling = try replacement.siblingName(intent.staged_id);
        try testing.expectError(error.FileNotFound, parent.statFile(io, &sibling, .{ .follow_symlinks = false }));
    }
}

test "replicated note update settles exact bytes normally and after interrupted exchange" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const migrate = @import("../db/migrate.zig");
    const disk = "orgs/org/projects/project/note.md";
    const path = "memory/" ++ disk;
    const before_text = "# Old note\nArchive [[retired]]\n";
    const before = Version.fromBytes(before_text);
    const Phase = enum { ordinary, exchanged, same_bytes, stale };
    for ([_]Phase{ .ordinary, .exchanged, .same_bytes, .stale }) |phase| {
        var fixture = testing.tmpDir(.{});
        defer fixture.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const dir_path = try fixture.dir.realPathFileAlloc(io, ".", allocator);
        const db_path = try std.fs.path.join(allocator, &.{ dir_path, "state.sqlite" });
        const after_text = if (phase == .same_bytes) before_text else "# Home note\r\nRelease [[fresh]]\r\n  \r\n";
        const after = Version.fromBytes(after_text);
        try fixture.dir.createDir(io, "memory", .fromMode(0o700));
        try fixture.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try fixture.dir.writeFile(io, .{ .sub_path = path, .data = before_text });
        const note: ReplicaUpdate = .{
            .id = "note",
            .disk = disk,
            .base_hash = &before.hash,
            .project_id = "project",
            .origin = "peer",
            .hlc = "0000000000002-0000-peer",
            .after_text = after_text,
            .note_type = .fact,
            .title = if (phase == .same_bytes) "Old note" else "Home note",
            .tags = &.{"home"},
            .updated = 2,
            .hash = &after.hash,
            .title_key = if (phase == .same_bytes) "old note" else "home note",
            .body = after_text,
            .links = if (phase == .same_bytes) &.{"retired"} else &.{"fresh"},
        };
        {
            const db = try sqlite.Db.open(allocator, db_path);
            defer db.close();
            _ = try migrate.run(db, &migrate.embedded);
            try db.exec(
                \\INSERT INTO instance (id, created_at) VALUES ('self', 1);
                \\INSERT INTO peers (id, name, url, public_key, paired_at)
                \\VALUES ('peer', 'Peer', 'https://peer.invalid', 'test-key', 1);
                \\INSERT INTO orgs (id, slug, name, created_at, home_instance, origin_instance)
                \\VALUES ('org', 'org', 'Org', 1, 'peer', 'peer'),
                \\  ('recipient', 'recipient', 'Recipient', 1, 'self', 'peer');
                \\INSERT INTO projects (id, org_id, key, name, created_at, home_instance, origin_instance)
                \\VALUES ('project', 'org', 'PR', 'Project', 1, 'peer', 'peer');
                \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at, origin_instance)
                \\VALUES ('grant', 'project', 'recipient', 'read', 'remote', 1, 'peer');
            );
            try codes.execute(db,
                \\INSERT INTO notes (seq, id, disk, scope, org_id, project_id, type, title, tags, created, updated,
                \\  hash, slug, title_key, origin_instance, hlc)
                \\VALUES (7, 'note', ?, 'project', 'org', 'project', 'fact', 'Old note', '[]', 1, 1, ?,
                \\  'note', 'old note', 'peer', '0000000000001-0000-peer')
            , &.{ .{ .text = disk }, .{ .text = &before.hash } });
            try db.exec(
                \\INSERT INTO notes_fts (rowid, title, body, tags) VALUES (7, 'Old note', 'Archive', '');
                \\INSERT INTO note_links (src_id, target) VALUES ('note', 'retired');
                \\DELETE FROM fed_dirty;
            );
            var stale = note;
            stale.hlc = "0000000000001-0000-peer";
            try testing.expectError(error.StaleNote, apply(db, allocator, io, fixture.dir, before, .{ .replica = stale }));
            stale.origin = "other-peer";
            stale.hlc = "0000000000003-0000-other-peer";
            try testing.expectError(error.StaleNote, apply(db, allocator, io, fixture.dir, before, .{ .replica = stale }));
            try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_updates", &.{}));
            if (phase == .ordinary) {
                try fixture.dir.writeFile(io, .{ .sub_path = path, .data = "outside edit" });
                try testing.expectError(error.ReplacementConflict, apply(db, allocator, io, fixture.dir, before, .{ .replica = note }));
                try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_updates", &.{}));
                const bytes = try fixture.dir.readFileAlloc(io, path, allocator, .limited(100));
                try testing.expectEqualStrings("outside edit", bytes);
                try fixture.dir.writeFile(io, .{ .sub_path = path, .data = before_text });
                try apply(db, allocator, io, fixture.dir, before, .{ .replica = note });
            } else {
                try db.exec(
                    \\CREATE TRIGGER blocked_replica BEFORE UPDATE OF hlc ON notes
                    \\BEGIN SELECT RAISE(ABORT, 'fixture interrupted settlement'); END
                );
                try testing.expectError(error.Constraint, apply(db, allocator, io, fixture.dir, before, .{ .replica = note }));
                try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_updates WHERE committed = 0", &.{}));
                try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE seq = 7 AND updated = 1", &.{}));
                const bytes = try fixture.dir.readFileAlloc(io, path, allocator, .limited(100));
                try testing.expectEqualStrings(after_text, bytes);
            }
        }
        const db = try sqlite.Db.open(allocator, db_path);
        defer db.close();
        try db.exec("DROP TRIGGER IF EXISTS blocked_replica");
        if (phase == .stale) {
            try db.exec(
                \\UPDATE fed_state SET value = '1' WHERE key = 'applying';
                \\UPDATE notes SET hlc = '0000000000003-0000-peer' WHERE id = 'note';
                \\UPDATE fed_state SET value = '0' WHERE key = 'applying';
            );
            const intent = intent: {
                const stmt = try db.prepare("SELECT disk, note_id, staged_id, before_size, payload, payload_hash, committed FROM pending_note_updates");
                defer stmt.finalize();
                try testing.expect(try stmt.step());
                break :intent try load(allocator, stmt);
            };
            try testing.expectError(error.StaleNote, recoverOne(db, allocator, io, fixture.dir, intent));
        } else {
            try recover(db, allocator, io, fixture.dir);
            try recover(db, allocator, io, fixture.dir);
        }
        try testing.expectEqual(phase == .stale, try codes.exists(db, "SELECT 1 FROM pending_note_updates", &.{}));
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM note_writes", &.{}));
        try testing.expect(!try codes.exists(db, "SELECT 1 FROM fed_dirty", &.{}));
        try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_state WHERE key = 'applying' AND value = '0'", &.{}));
        if (phase == .stale) {
            try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE seq = 7 AND updated = 1 AND hlc = '0000000000003-0000-peer'", &.{}));
            continue;
        }
        try testing.expect(try codes.exists(db,
            \\SELECT 1 FROM notes WHERE seq = 7 AND id = 'note' AND origin_instance = 'peer' AND slug = 'note'
            \\  AND created = 1 AND updated = 2 AND hlc = ? AND hash = ?
        , &.{ .{ .text = note.hlc }, .{ .text = &after.hash } }));
        try testing.expectEqual(phase != .same_bytes, try codes.exists(db, "SELECT 1 FROM notes_fts WHERE rowid = 7 AND notes_fts MATCH 'release'", &.{}));
        try testing.expectEqual(phase != .same_bytes, try codes.exists(db, "SELECT 1 FROM note_links WHERE src_id = 'note' AND target = 'fresh'", &.{}));
        try testing.expectEqual(phase == .same_bytes, try codes.exists(db, "SELECT 1 FROM note_links WHERE src_id = 'note' AND target = 'retired'", &.{}));
        const bytes = try fixture.dir.readFileAlloc(io, path, allocator, .limited(100));
        try testing.expectEqualStrings(after_text, bytes);
    }
}

test "replicated note removal settles the tombstone and index together after interruption" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const migrate = @import("../db/migrate.zig");
    const disk = "orgs/source/projects/project/note.md";
    const path = "memory/" ++ disk;
    const bytes = "# Note\r\nRelease [[fresh]]\r\n";
    const before = Version.fromBytes(bytes);
    const note: ReplicaDelete = .{
        .id = "note",
        .disk = disk,
        .base_hash = &before.hash,
        .project_id = "project",
        .origin = "peer",
        .hlc = "0000000000002-0000-peer",
    };
    for ([_]bool{ false, true }) |interrupted| {
        var fixture = testing.tmpDir(.{});
        defer fixture.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const dir_path = try fixture.dir.realPathFileAlloc(io, ".", alloc);
        const db_path = try std.fs.path.join(alloc, &.{ dir_path, "state.sqlite" });
        try fixture.dir.createDir(io, "memory", .fromMode(0o700));
        try fixture.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try fixture.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        {
            const db = try sqlite.Db.open(alloc, db_path);
            defer db.close();
            _ = try migrate.run(db, &migrate.embedded);
            try db.exec(
                \\INSERT INTO instance (id, created_at) VALUES ('self', 1);
                \\INSERT INTO peers (id, name, url, public_key, paired_at)
                \\VALUES ('peer', 'Peer', 'https://peer.invalid', 'test-key', 1);
                \\INSERT INTO orgs (id, slug, name, created_at, home_instance, origin_instance)
                \\VALUES ('source', 'source', 'Source', 1, 'peer', 'peer'),
                \\  ('recipient', 'recipient', 'Recipient', 1, 'self', 'peer');
                \\INSERT INTO projects (id, org_id, key, name, created_at, home_instance, origin_instance)
                \\VALUES ('project', 'source', 'PR', 'Project', 1, 'peer', 'peer');
                \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at, origin_instance)
                \\VALUES ('grant', 'project', 'recipient', 'read', 'remote', 1, 'peer');
            );
            try codes.execute(db,
                \\INSERT INTO notes (seq, id, disk, scope, org_id, project_id, type, title, tags, created, updated,
                \\  hash, slug, title_key, origin_instance, hlc)
                \\VALUES (7, 'note', ?, 'project', 'source', 'project', 'fact', 'Note', '[]', 1, 1, ?,
                \\  'note', 'note', 'peer', '0000000000001-0000-peer')
            , &.{ .{ .text = disk }, .{ .text = &before.hash } });
            try db.exec(
                \\INSERT INTO notes_fts (rowid, title, body, tags) VALUES (7, 'Note', 'Release', '');
                \\INSERT INTO note_links (src_id, target) VALUES ('note', 'fresh');
                \\INSERT INTO fed_copy_tombstones (peer_id, project_id, table_name, row_id, hlc)
                \\VALUES ('peer', 'project', 'notes', 'note', '0000000000003-0000-peer');
                \\DELETE FROM fed_dirty;
            );
            try testing.expectError(error.StaleNote, apply(db, alloc, io, fixture.dir, before, .{ .replica_delete = note }));
            try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_copy_tombstones WHERE hlc = '0000000000003-0000-peer'", &.{}));
            try db.exec("UPDATE fed_copy_tombstones SET hlc = '0000000000000-0000-peer'");
            var stale = note;
            stale.hlc = "0000000000001-0000-peer";
            try testing.expectError(error.StaleNote, apply(db, alloc, io, fixture.dir, before, .{ .replica_delete = stale }));
            stale.origin = "other-peer";
            stale.hlc = "0000000000004-0000-other-peer";
            try testing.expectError(error.StaleNote, apply(db, alloc, io, fixture.dir, before, .{ .replica_delete = stale }));
            try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_updates", &.{}));
            if (interrupted) {
                try db.exec(
                    \\CREATE TRIGGER blocked_replica_tombstone BEFORE UPDATE ON fed_copy_tombstones
                    \\BEGIN SELECT RAISE(ABORT, 'fixture interrupted tombstone'); END
                );
                try testing.expectError(error.Constraint, apply(db, alloc, io, fixture.dir, before, .{ .replica_delete = note }));
                try testing.expectEqual(PendingOperation.deletion, (try pendingOperation(db, disk)).?);
                try testing.expect(try codes.exists(db, "SELECT 1 FROM notes WHERE seq = 7", &.{}));
                try testing.expect(try codes.exists(db, "SELECT 1 FROM notes_fts WHERE rowid = 7", &.{}));
                try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_copy_tombstones WHERE hlc = '0000000000000-0000-peer'", &.{}));
            } else {
                try fixture.dir.writeFile(io, .{ .sub_path = path, .data = "outside edit" });
                try testing.expectError(error.ReplacementConflict, apply(db, alloc, io, fixture.dir, before, .{ .replica_delete = note }));
                try testing.expectEqualStrings("outside edit", try fixture.dir.readFileAlloc(io, path, alloc, .limited(200)));
                try testing.expect(!try codes.exists(db, "SELECT 1 FROM pending_note_updates", &.{}));
                try fixture.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
                try apply(db, alloc, io, fixture.dir, before, .{ .replica_delete = note });
            }
            try testing.expectError(error.FileNotFound, fixture.dir.statFile(io, path, .{ .follow_symlinks = false }));
        }
        const db = try sqlite.Db.open(alloc, db_path);
        defer db.close();
        if (interrupted) {
            try db.exec("DROP TRIGGER blocked_replica_tombstone; UPDATE peers SET revoked_at = 3 WHERE id = 'peer'");
            const intent = intent: {
                const stmt = try db.prepare("SELECT disk, note_id, staged_id, before_size, payload, payload_hash, committed FROM pending_note_updates");
                defer stmt.finalize();
                try testing.expect(try stmt.step());
                break :intent try load(alloc, stmt);
            };
            const sibling = try replacement.siblingName(intent.staged_id);
            const sibling_path = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(path).?, &sibling });
            try testing.expectEqualStrings(bytes, try fixture.dir.readFileAlloc(io, sibling_path, alloc, .limited(200)));
            try testing.expectError(error.StaleNote, recoverOne(db, alloc, io, fixture.dir, intent));
            try testing.expect(try codes.exists(db, "SELECT 1 FROM pending_note_updates WHERE committed = 0", &.{}));
            try db.exec("UPDATE peers SET revoked_at = NULL WHERE id = 'peer'");
            try recover(db, alloc, io, fixture.dir);
            try testing.expectError(error.FileNotFound, fixture.dir.statFile(io, sibling_path, .{ .follow_symlinks = false }));
        }
        try recover(db, alloc, io, fixture.dir);
        try testing.expect(!try codes.exists(db,
            \\SELECT 1 FROM notes UNION ALL SELECT 1 FROM notes_fts UNION ALL SELECT 1 FROM note_links
            \\UNION ALL SELECT 1 FROM note_writes UNION ALL SELECT 1 FROM fed_dirty
            \\UNION ALL SELECT 1 FROM pending_note_updates
        , &.{}));
        try testing.expect(try codes.exists(db, "SELECT 1 FROM fed_state WHERE key = 'applying' AND value = '0'", &.{}));
        try testing.expect(try codes.exists(db,
            \\SELECT 1 FROM fed_copy_tombstones
            \\WHERE peer_id = 'peer' AND project_id = 'project' AND table_name = 'notes' AND row_id = 'note' AND hlc = ?
        , &.{.{ .text = note.hlc }}));
        try testing.expectError(error.FileNotFound, fixture.dir.statFile(io, path, .{ .follow_symlinks = false }));
    }
}
