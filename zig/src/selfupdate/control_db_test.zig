const std = @import("std");
const control = @import("control_db.zig");
const sqlite = @import("../db/sqlite.zig");
const c = @import("../db/c.zig");
const wire = @import("update_wire.zig");
const testing = std.testing;
const schema = "CREATE TABLE update_requests (id TEXT PRIMARY KEY, repo TEXT NOT NULL, branch TEXT NOT NULL, commit_sha TEXT NOT NULL, status TEXT NOT NULL CHECK (status IN ('queued','awaiting_approval','checking','building','verifying','swapping','done','rolled_back','failed','denied')), reason TEXT, flagged_paths TEXT NOT NULL DEFAULT '[]', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT NOT NULL DEFAULT '') STRICT";
const seed = "INSERT INTO update_requests VALUES('update','/repo','main','0123456789012345678901234567890123456789','swapping','diagnostic','[ \"é\", \"quoted\\\\path\" ]','admin',100,'reviewer',200,300,'retained log');" ++
    "INSERT INTO update_requests VALUES('unrelated','/other','other','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','done',NULL,'[]','other',10,NULL,NULL,20,'other log')";

fn fixture() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec(schema);
    try db.exec(seed);
    try db.exec("PRAGMA synchronous = FULL");
    return db;
}

fn scalar(db: sqlite.Db, sql: []const u8) !i64 {
    const query = try db.prepare(sql);
    defer query.finalize();
    if (!try query.step()) return error.MissingFixtureValue;
    return query.int(0);
}

test "update control db: rollback-only ABI probes preserve exact rows and audit effects" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try testing.expectEqualStrings("[ \"é\", \"quoted\\\\path\" ]", pin.flaggedPathsJson);
    try db.exec("CREATE TABLE control_audit(status TEXT); CREATE TRIGGER observe_terminal AFTER UPDATE ON update_requests BEGIN INSERT INTO control_audit VALUES(new.status); END");
    try control.probeABI(db, testing.allocator, pin, 300);
    try control.requirePin(db, testing.allocator, pin, "swapping", 300);
    try testing.expectEqual(@as(i64, 0), try scalar(db, "SELECT count(*) FROM control_audit"));
    try testing.expectEqual(@as(i64, 2), try scalar(db, "SELECT count(*) FROM update_requests"));
    try testing.expect(!db.inTransaction());
}

test "update control db: terminal commit reads back both outcomes and is not replayable" {
    inline for (.{ wire.Outcome.done, wire.Outcome.rolled_back }) |outcome| {
        const db = try fixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        try control.commitTerminal(db, testing.allocator, pin, 300, outcome);
        try control.requirePin(db, testing.allocator, pin, @tagName(outcome), 300);
        try testing.expectError(error.PinChanged, control.commitTerminal(db, testing.allocator, pin, 300, outcome));
        try control.requirePin(db, testing.allocator, pin, @tagName(outcome), 300);
        try testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM update_requests WHERE id = 'unrelated' AND log = 'other log' AND status = 'done'"));
    }
}

test "update control db: every frozen pin field and accepted timestamp fence completion" {
    inline for (.{
        "UPDATE update_requests SET repo = '/changed' WHERE id = 'update'",
        "UPDATE update_requests SET branch = 'changed' WHERE id = 'update'",
        "UPDATE update_requests SET commit_sha = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' WHERE id = 'update'",
        "UPDATE update_requests SET created_by = 'changed' WHERE id = 'update'",
        "UPDATE update_requests SET created_at = 101 WHERE id = 'update'",
        "UPDATE update_requests SET decided_by = 'changed' WHERE id = 'update'",
        "UPDATE update_requests SET decided_at = 201 WHERE id = 'update'",
        "UPDATE update_requests SET decided_by = NULL, decided_at = NULL WHERE id = 'update'",
        "UPDATE update_requests SET flagged_paths = '[\"é\",\"quoted\\\\path\"]' WHERE id = 'update'",
        "UPDATE update_requests SET swapping_at = 301 WHERE id = 'update'",
        "UPDATE update_requests SET status = 'verifying' WHERE id = 'update'",
        "DELETE FROM update_requests WHERE id = 'update'",
        "UPDATE update_requests SET id = 'changed' WHERE id = 'update'",
    }) |mutation| {
        const db = try fixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        try db.exec(mutation);
        try testing.expectError(error.PinChanged, control.commitTerminal(db, testing.allocator, pin, 300, .done));
        try testing.expectEqual(@as(i64, 0), try scalar(db, "SELECT count(*) FROM update_requests WHERE id = 'update' AND status = 'done'"));
        try testing.expect(!db.inTransaction());
    }
}

test "update control db: canonical Unicode and SQL collation cannot substitute pin bytes" {
    const db = try fixture();
    defer db.close();
    try db.exec("UPDATE update_requests SET flagged_paths = '[\"é\"]' WHERE id = 'update'");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var pin = try control.readPin(db, arena.allocator(), "update");
    pin.flaggedPathsJson = "[\"é\"]";
    try testing.expectError(error.PinChanged, control.commitTerminal(db, testing.allocator, pin, 300, .done));
    pin = try control.readPin(db, arena.allocator(), "update");
    pin.repo = "/REPO";
    try testing.expectError(error.PinChanged, control.commitTerminal(db, testing.allocator, pin, 300, .done));
    try testing.expectError(error.PinChanged, control.readPin(db, arena.allocator(), "UPDATE"));
}

test "update control db: null decisions are frozen and timestamps remain canonical integers" {
    const db = try fixture();
    defer db.close();
    try db.exec("UPDATE update_requests SET decided_by = NULL, decided_at = NULL WHERE id = 'update'");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try control.probeABI(db, testing.allocator, pin, 300);
    try testing.expectError(error.InvalidSwappingAt, control.requirePin(db, testing.allocator, pin, "swapping", 0));
    try testing.expectError(error.InvalidSwappingAt, control.requirePin(db, testing.allocator, pin, "swapping", wire.max_integer + 1));
    try db.exec("UPDATE update_requests SET decided_by = 'unpaired' WHERE id = 'update'");
    try testing.expectError(error.InvalidValue, control.readPin(db, arena.allocator(), "update"));
    try db.exec("UPDATE update_requests SET decided_by = NULL, created_at = -1 WHERE id = 'update'");
    try testing.expectError(error.IncompatibleControlABI, control.readPin(db, arena.allocator(), "update"));
}

test "update control db: additive ordinary columns survive probes and terminal completion" {
    const db = try fixture();
    defer db.close();
    try db.exec("ALTER TABLE update_requests ADD COLUMN attachment BLOB; ALTER TABLE update_requests ADD COLUMN rating REAL; UPDATE update_requests SET attachment = X'00FF10', rating = 1.25");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try control.probeABI(db, testing.allocator, pin, 300);
    try control.commitTerminal(db, testing.allocator, pin, 300, .done);
    try testing.expectEqual(@as(i64, 2), try scalar(db, "SELECT count(*) FROM update_requests WHERE hex(attachment) = '00FF10' AND rating = 1.25"));
}

test "update control db: incompatible column type missing primary key or generated field fails ABI" {
    inline for (.{
        "ALTER TABLE update_requests RENAME COLUMN log TO wrong_log",
        "ALTER TABLE update_requests ADD COLUMN dependent TEXT GENERATED ALWAYS AS (status) VIRTUAL",
        "CREATE TABLE replacement AS SELECT * FROM update_requests; DROP TABLE update_requests; ALTER TABLE replacement RENAME TO update_requests",
    }) |migration| {
        const db = try fixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        try db.exec(migration);
        try testing.expectError(error.IncompatibleControlABI, control.probeABI(db, testing.allocator, pin, 300));
        try testing.expect(!db.inTransaction());
    }
}

test "update control db: status constraints must continue accepting every ABI status" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try db.exec("CREATE TRIGGER forbid_queued BEFORE UPDATE ON update_requests WHEN new.status = 'queued' BEGIN SELECT RAISE(ABORT, 'blocked'); END");
    try testing.expectError(error.Constraint, control.probeABI(db, testing.allocator, pin, 300));
    try control.requirePin(db, testing.allocator, pin, "swapping", 300);
}

test "update control db: triggers changing frozen target state block terminal readback" {
    inline for (.{
        "CREATE TRIGGER changed AFTER UPDATE ON update_requests WHEN new.id = 'update' BEGIN UPDATE update_requests SET repo = '/changed' WHERE id = 'update'; END",
        "CREATE TRIGGER changed AFTER UPDATE ON update_requests WHEN new.id = 'update' BEGIN UPDATE update_requests SET swapping_at = 301 WHERE id = 'update'; END",
        "CREATE TRIGGER changed AFTER UPDATE ON update_requests WHEN new.id = 'update' BEGIN UPDATE update_requests SET status = 'failed' WHERE id = 'update'; END",
    }) |trigger| {
        const db = try fixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        try db.exec(trigger);
        try testing.expectError(error.PinChanged, control.commitTerminal(db, testing.allocator, pin, 300, .done));
        try control.requirePin(db, testing.allocator, pin, "swapping", 300);
    }
}

test "update control db: unrelated and diagnostic trigger changes roll back before commit" {
    inline for (.{
        "CREATE TRIGGER changed AFTER UPDATE ON update_requests WHEN new.id = 'update' BEGIN UPDATE update_requests SET log = 'changed' WHERE id = 'unrelated'; END",
        "CREATE TRIGGER changed AFTER UPDATE ON update_requests WHEN new.id = 'update' BEGIN DELETE FROM update_requests WHERE id = 'unrelated'; END",
        "CREATE TRIGGER changed AFTER UPDATE ON update_requests WHEN new.id = 'update' BEGIN UPDATE update_requests SET reason = 'changed' WHERE id = 'update'; END",
        "CREATE TRIGGER changed AFTER UPDATE ON update_requests WHEN new.id = 'update' BEGIN UPDATE update_requests SET log = 'changed' WHERE id = 'update'; END",
    }) |trigger| {
        const db = try fixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        try db.exec(trigger);
        try testing.expectError(error.ControlRowsChanged, control.probeABI(db, testing.allocator, pin, 300));
        try testing.expectError(error.ControlRowsChanged, control.commitTerminal(db, testing.allocator, pin, 300, .done));
        try testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM update_requests WHERE id = 'unrelated' AND log = 'other log'"));
        try control.requirePin(db, testing.allocator, pin, "swapping", 300);
    }
}

test "update control db: ignore and forced rollback never become successful probes" {
    inline for (.{ "IGNORE", "ROLLBACK, 'forced'" }) |action| {
        const db = try fixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        try db.exec("CREATE TRIGGER reject_update BEFORE UPDATE ON update_requests BEGIN SELECT RAISE(" ++ action ++ "); END");
        if (comptime std.mem.eql(u8, action, "IGNORE")) {
            try testing.expectError(error.PinChanged, control.probeABI(db, testing.allocator, pin, 300));
        } else {
            try testing.expectError(error.RollbackUnconfirmed, control.probeABI(db, testing.allocator, pin, 300));
        }
        try control.requirePin(db, testing.allocator, pin, "swapping", 300);
        try testing.expect(!db.inTransaction());
    }
}

test "update control db: outer transaction and nondurable terminal connection are refused" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try db.begin();
    try db.exec("UPDATE update_requests SET log = 'uncommitted' WHERE id = 'unrelated'");
    try testing.expectError(error.UnexpectedTransaction, control.probeABI(db, testing.allocator, pin, 300));
    try testing.expectError(error.UnexpectedTransaction, control.commitTerminal(db, testing.allocator, pin, 300, .done));
    try testing.expect(db.inTransaction());
    try db.rollback();
    try db.exec("PRAGMA synchronous = NORMAL");
    try testing.expectError(error.DurableConnectionRequired, control.commitTerminal(db, testing.allocator, pin, 300, .done));
    try control.requirePin(db, testing.allocator, pin, "swapping", 300);
}

test "update control db: deferred foreign key violations cannot pass rollback-only probes" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    try db.exec("CREATE TABLE parents(id INTEGER PRIMARY KEY); CREATE TABLE deferred_audit(parent INTEGER REFERENCES parents(id) DEFERRABLE INITIALLY DEFERRED); CREATE TRIGGER deferred_violation AFTER UPDATE ON update_requests BEGIN INSERT INTO deferred_audit VALUES(999); END");
    try testing.expectError(error.IncompatibleControlABI, control.probeABI(db, testing.allocator, pin, 300));
    try testing.expectError(error.IncompatibleControlABI, control.commitTerminal(db, testing.allocator, pin, 300, .done));
    try testing.expectEqual(@as(i64, 0), try scalar(db, "SELECT count(*) FROM deferred_audit"));
    try control.requirePin(db, testing.allocator, pin, "swapping", 300);
    try testing.expect(!db.inTransaction());
}

extern fn sqlite3_commit_hook(db: *c.Db, callback: ?*const fn (?*anyopaque) callconv(.c) c_int, context: ?*anyopaque) ?*anyopaque;

fn rejectCommit(context: ?*anyopaque) callconv(.c) c_int {
    const calls: *usize = @ptrCast(@alignCast(context.?));
    calls.* += 1;
    return 1;
}

test "update control db: SQLite commit rejection cannot acknowledge a terminal write" {
    const db = try fixture();
    defer db.close();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pin = try control.readPin(db, arena.allocator(), "update");
    var calls: usize = 0;
    _ = sqlite3_commit_hook(db.handle, rejectCommit, &calls);
    defer _ = sqlite3_commit_hook(db.handle, null, null);
    try control.probeABI(db, testing.allocator, pin, 300);
    try testing.expectEqual(@as(usize, 0), calls);
    try testing.expectError(error.CommitUnconfirmed, control.commitTerminal(db, testing.allocator, pin, 300, .done));
    try testing.expectEqual(@as(usize, 1), calls);
    try control.requirePin(db, testing.allocator, pin, "swapping", 300);
    try testing.expect(!db.inTransaction());
}

const PreparedChange = struct {
    pin: wire.Pin,
    swapping_at: ?u64 = null,

    fn run(change: PreparedChange, db: sqlite.Db) !void {
        if (change.swapping_at) |timestamp| return control.beginEmbeddedSwap(db, testing.allocator, change.pin, timestamp);
        return control.failPrecommit(db, testing.allocator, change.pin, "native precommit refused");
    }
};

fn preparedFixture() !sqlite.Db {
    const db = try fixture();
    errdefer db.close();
    try db.exec("UPDATE update_requests SET status='verifying', swapping_at=NULL WHERE id='update'");
    return db;
}

test "update control db: embedded transitions require a transaction and exact accepted state" {
    inline for (.{ false, true }) |swapping| {
        const db = try preparedFixture();
        defer db.close();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const pin = try control.readPin(db, arena.allocator(), "update");
        const change: PreparedChange = .{ .pin = pin, .swapping_at = if (swapping) 400 else null };
        try testing.expectError(error.TransactionRequired, PreparedChange.run(change, db));
        try control.requirePreparedPin(db, testing.allocator, pin);
        try db.transaction(change, PreparedChange.run);
        if (swapping) {
            try control.requirePin(db, testing.allocator, pin, "swapping", 400);
        } else {
            try testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM update_requests WHERE id='update' AND status='failed' AND swapping_at IS NULL AND reason='native precommit refused'"));
        }
        try testing.expectError(error.PinChanged, db.transaction(change, PreparedChange.run));
        try testing.expect(!db.inTransaction());
    }
}

test "update control db: embedded transitions fence every full pin field and null swapping timestamp" {
    inline for (.{
        "UPDATE update_requests SET id='changed' WHERE id='update'",
        "UPDATE update_requests SET repo='/changed' WHERE id='update'",
        "UPDATE update_requests SET branch='changed' WHERE id='update'",
        "UPDATE update_requests SET commit_sha='bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' WHERE id='update'",
        "UPDATE update_requests SET created_by='changed' WHERE id='update'",
        "UPDATE update_requests SET created_at=101 WHERE id='update'",
        "UPDATE update_requests SET decided_by='changed' WHERE id='update'",
        "UPDATE update_requests SET decided_at=201 WHERE id='update'",
        "UPDATE update_requests SET flagged_paths='[]' WHERE id='update'",
        "UPDATE update_requests SET status='swapping' WHERE id='update'",
        "UPDATE update_requests SET swapping_at=400 WHERE id='update'",
    }) |mutation| {
        inline for (.{ false, true }) |swapping| {
            const db = try preparedFixture();
            defer db.close();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const pin = try control.readPin(db, arena.allocator(), "update");
            try db.exec(mutation);
            try testing.expectError(error.PinChanged, db.transaction(PreparedChange{ .pin = pin, .swapping_at = if (swapping) 400 else null }, PreparedChange.run));
            try testing.expectEqual(@as(i64, 0), try scalar(db, "SELECT count(*) FROM update_requests WHERE reason='native precommit refused' OR swapping_at=400 AND status='swapping'"));
            try testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM update_requests WHERE id='unrelated' AND log='other log' AND status='done'"));
            try testing.expect(!db.inTransaction());
        }
    }
}

test "update control db: ignored and rewritten embedded updates roll back without successful state" {
    inline for (.{ false, true }) |swapping| {
        inline for (.{
            "CREATE TRIGGER alter_embedded BEFORE UPDATE ON update_requests WHEN NEW.status='{s}' BEGIN SELECT RAISE(IGNORE); END",
            "CREATE TRIGGER alter_embedded AFTER UPDATE ON update_requests WHEN NEW.status='{s}' BEGIN UPDATE update_requests SET status='denied' WHERE id=NEW.id; END",
            "CREATE TRIGGER alter_embedded AFTER UPDATE ON update_requests WHEN NEW.status='{s}' BEGIN UPDATE update_requests SET branch='changed' WHERE id=NEW.id; END",
            "CREATE TRIGGER alter_embedded AFTER UPDATE ON update_requests WHEN NEW.status='{s}' BEGIN UPDATE update_requests SET swapping_at=999 WHERE id=NEW.id; END",
        }) |trigger| {
            const db = try preparedFixture();
            defer db.close();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const pin = try control.readPin(db, arena.allocator(), "update");
            const sql = try std.fmt.allocPrintSentinel(arena.allocator(), trigger, .{if (swapping) "swapping" else "failed"}, 0);
            try db.exec(sql);
            try testing.expectError(error.PinChanged, db.transaction(PreparedChange{ .pin = pin, .swapping_at = if (swapping) 400 else null }, PreparedChange.run));
            try control.requirePreparedPin(db, testing.allocator, pin);
            try testing.expectEqual(@as(i64, 1), try scalar(db, "SELECT count(*) FROM update_requests WHERE id='update' AND reason='diagnostic'"));
            try testing.expect(!db.inTransaction());
        }
    }
}
