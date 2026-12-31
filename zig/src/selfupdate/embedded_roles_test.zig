const std = @import("std");
const roles = @import("embedded_roles.zig");
const sqlite = @import("../db/sqlite.zig");
const control = @import("control_db.zig");
const wire = @import("update_wire.zig");
const testing = std.testing;

fn fixture() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec("CREATE TABLE update_requests (id TEXT PRIMARY KEY, repo TEXT NOT NULL, branch TEXT NOT NULL, commit_sha TEXT NOT NULL, status TEXT NOT NULL CHECK (status IN ('queued','awaiting_approval','checking','building','verifying','swapping','done','rolled_back','failed','denied')), reason TEXT, flagged_paths TEXT NOT NULL DEFAULT '[]', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT NOT NULL DEFAULT '') STRICT");
    try db.exec("INSERT INTO update_requests VALUES('update','/repo','main','0123456789012345678901234567890123456789','swapping',NULL,'[]','admin',100,NULL,NULL,300,''); CREATE TABLE instance(id TEXT NOT NULL); INSERT INTO instance VALUES('11111111-1111-4111-8111-111111111111'); PRAGMA synchronous=FULL");
    return db;
}

fn plan(pin: wire.Pin) wire.Plan {
    const release: wire.Release = .{ .ref = "release", .version = "1", .commit = pin.commitSha, .directoryId = .{ .device = "1", .inode = "2" } };
    return .{ .pin = pin, .previous = release, .candidate = release, .homeId = .{ .device = "1", .inode = "2" }, .instanceId = "11111111-1111-4111-8111-111111111111", .port = 1, .snapshotDirectoryId = .{ .device = "1", .inode = "2" }, .updateRequestsABI = 1 };
}

test "embedded role effects: gated database validation retains exact pin and accepted timestamp" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try roles.validateDatabase(db, testing.allocator, plan(pin), 300);
    try testing.expect(!db.inTransaction());
    try testing.expectError(error.PinChanged, roles.validateDatabase(db, testing.allocator, plan(pin), 301));
    try db.exec("UPDATE update_requests SET branch='changed' WHERE id='update'");
    try testing.expectError(error.PinChanged, roles.validateDatabase(db, testing.allocator, plan(pin), 300));
}

test "embedded role effects: gated database validation rejects missing duplicate or changed instance" {
    inline for (.{ "DELETE FROM instance", "UPDATE instance SET id='22222222-2222-4222-8222-222222222222'", "INSERT INTO instance SELECT id FROM instance" }) |mutation| {
        const db = try fixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        try db.exec(mutation);
        try testing.expectError(error.InstanceMismatch, roles.validateDatabase(db, testing.allocator, plan(pin), 300));
        try control.requirePin(db, testing.allocator, pin, "swapping", 300);
    }
}

test "embedded role effects: live terminal probes never commit terminal state or unrelated writes" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try db.exec("CREATE TABLE activity(status TEXT); CREATE TRIGGER observe_control AFTER UPDATE ON update_requests BEGIN INSERT INTO activity VALUES(new.status); END");
    try roles.validateDatabase(db, testing.allocator, plan(pin), 300);
    const query = try db.prepare("SELECT count(*) FROM activity");
    defer query.finalize();
    try testing.expect(try query.step());
    try testing.expectEqual(@as(i64, 0), query.int(0));
    try control.requirePin(db, testing.allocator, pin, "swapping", 300);
}

test "embedded role effects: handler effects are compiled" {
    std.testing.refAllDecls(roles.Handler);
}

test "embedded role effects: migration-only preparation transfers the real held lock without an App" {
    const boot = @import("../http/boot.zig");
    const home_lock = @import("../db/lock.zig");
    const migrate = @import("../db/migrate.zig");
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const home_path = try directory.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home_path);
    const database_path = try std.fs.path.join(testing.allocator, &.{ home_path, "harness.db" });
    defer testing.allocator.free(database_path);
    const db = try sqlite.Db.open(testing.allocator, database_path);
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec("INSERT INTO instance(id,created_at) VALUES('11111111-1111-4111-8111-111111111111',1)");
    try db.closeChecked();
    var occupied: home_lock.Held = .{};
    var owner = try home_lock.acquire(testing.io, directory.dir, &occupied);
    defer owner.release();
    var prepared = try boot.PreparedHome.openWithHeld(testing.allocator, testing.io, home_path, &owner);
    defer prepared.close();
    try testing.expect(owner.released);
    const resources = &prepared.resources.?;
    try resources.home_lock.assertDirectory(directory.dir);
    try testing.expect(resources.schema_version > 0);
    try testing.expect(!resources.db.inTransaction());
    try testing.expectError(error.AlreadyLocked, home_lock.acquire(testing.io, directory.dir, &occupied));
    var closed = try prepared.closeDatabaseRetainingLock();
    defer closed.close();
    try testing.expect(prepared.resources == null);
    try closed.resources.?.home_lock.assertDirectory(directory.dir);
    try testing.expectError(error.AlreadyLocked, home_lock.acquire(testing.io, directory.dir, &occupied));
}

test "embedded role effects: migration fence preserves unrelated rows and exact stored diagnostic bytes" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try db.exec("INSERT INTO update_requests SELECT 'unrelated',repo,branch,commit_sha,'done',reason,flagged_paths,created_by,created_at,decided_by,decided_at,swapping_at,log FROM update_requests");
    const before = try roles.controlRowsDigest(db);
    try db.exec("ALTER TABLE update_requests ADD COLUMN optional_extension TEXT");
    try roles.validateMigration(db, testing.allocator, plan(pin), 300, before);
    try db.exec("UPDATE update_requests SET log='modified by migration' WHERE id='unrelated'");
    try testing.expectError(error.ControlRowsChanged, roles.validateMigration(db, testing.allocator, plan(pin), 300, before));
    try control.requirePin(db, testing.allocator, pin, "swapping", 300);
}

test "embedded role effects: serialized binding on an unobserved connection cannot open the home database" {
    const transport_module = @import("update_transport.zig");
    const epoch = "0123456789abcdef0123456789abcdef";
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const home_path = try directory.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home_path);
    var transport = transport_module.Transport{
        .connection = .{ .io = testing.io, .gpa = testing.allocator, .fd = -1, .parent = 1, .identity = undefined, .epoch = epoch.*, .generation = 1, .state = .closed },
        .mode = .coordinator,
        .session = try wire.Session.init(epoch, 1, .coordinator),
    };
    defer transport.deinit();
    const handler = try roles.Handler.create(testing.allocator, testing.io, &transport, home_path, "1", "0123456789012345678901234567890123456789");
    defer handler.destroy() catch unreachable;
    const pin: wire.Pin = .{ .id = "update", .repo = "/repo", .branch = "main", .commitSha = "0123456789012345678901234567890123456789", .createdBy = "admin", .createdAt = 100, .decidedBy = null, .decidedAt = null, .flaggedPathsJson = "[]" };
    const binding: wire.Envelope = .{ .op = .BIND, .epoch = epoch, .tx = "11111111111111111111111111111111", .generation = 1, .seq = 1, .body = .{ .BIND = .{ .role = .coordinator, .plan = plan(pin) } } };
    try testing.expectError(error.Closed, handler.received(binding));
    const retired: wire.Envelope = .{ .op = .RETIRED, .epoch = epoch, .tx = binding.tx, .generation = 1, .seq = 2, .body = .{ .RETIRED = .{} } };
    try testing.expectError(error.Unavailable, handler.received(retired));
    try testing.expect(handler.controller == null);
    try testing.expect(handler.prepared == null);
    try testing.expect(handler.active_home == null);
    try testing.expectError(error.FileNotFound, directory.dir.access(testing.io, "harness.db", .{}));
}

test "embedded role effects: fixed snapshot restoration holds the real lock and refuses a missing live pin" {
    const home_lock = @import("../db/lock.zig");
    const snapshot = @import("snapshot.zig");
    const swap = @import("swap.zig");
    const transaction = "11111111111111111111111111111111";
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const home_path = try directory.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home_path);
    const database_path = try std.fs.path.join(testing.allocator, &.{ home_path, "harness.db" });
    defer testing.allocator.free(database_path);
    const snapshot_path = try std.fs.path.join(testing.allocator, &.{ home_path, ".embedded-update", transaction, "rollback.db" });
    defer testing.allocator.free(snapshot_path);
    try directory.dir.createDir(testing.io, ".embedded-update", .fromMode(0o700));
    const parent = try directory.dir.openDir(testing.io, ".embedded-update", .{});
    defer parent.close(testing.io);
    try parent.createDir(testing.io, transaction, .fromMode(0o700));
    const seed = try fixture();
    defer seed.close();
    try seed.exec("CREATE TABLE retained_content(value TEXT); INSERT INTO retained_content VALUES('final old writer value')");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(seed, arena.allocator(), "update");
    const db = try sqlite.Db.open(testing.allocator, database_path);
    try db.copyFrom(seed);
    try db.closeChecked();
    var occupied: home_lock.Held = .{};
    var owner = try home_lock.acquire(testing.io, directory.dir, &occupied);
    defer owner.release();
    try snapshot.copy(testing.allocator, testing.io, database_path, snapshot_path);
    const migrated = try sqlite.Db.openExisting(testing.allocator, database_path);
    try migrated.exec("UPDATE retained_content SET value='candidate migration value'");
    try migrated.closeChecked();
    try swap.restorePinnedSnapshotWithHeld(testing.allocator, testing.io, home_path, transaction, &owner, pin, 300);
    try owner.assertDirectory(directory.dir);
    try testing.expectError(error.AlreadyLocked, home_lock.acquire(testing.io, directory.dir, &occupied));
    const restored = try sqlite.Db.openExisting(testing.allocator, database_path);
    defer restored.close();
    try roles.validateDatabase(restored, testing.allocator, plan(pin), 300);
    const content = try restored.prepare("SELECT value FROM retained_content");
    defer content.finalize();
    try testing.expect(try content.step());
    try testing.expectEqualStrings("final old writer value", (try content.text(0)).?);
    try content.reset();
    try restored.exec("DELETE FROM update_requests WHERE id='update'; UPDATE retained_content SET value='must remain unchanged'");
    try testing.expectError(error.PinChanged, swap.restorePinnedSnapshotWithHeld(testing.allocator, testing.io, home_path, transaction, &owner, pin, 300));
    try testing.expect(try content.step());
    try testing.expectEqualStrings("must remain unchanged", (try content.text(0)).?);
    try owner.assertDirectory(directory.dir);
}
