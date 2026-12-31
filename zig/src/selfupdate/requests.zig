const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const parity = @import("../parity.zig");

const Allocator = std.mem.Allocator;
pub const Update = struct {
    id: []const u8,
    repo: []const u8,
    branch: []const u8,
    commitSha: []const u8,
    status: []const u8,
    reason: ?[]const u8,
    flaggedPaths: []const []const u8,
    createdBy: []const u8,
    createdAt: i64,
    decidedBy: ?[]const u8,
    decidedAt: ?i64,
    log: []const u8,
};

const columns = "id, repo, branch, commit_sha, status, reason, flagged_paths, created_by, created_at, decided_by, decided_at, log";

fn str(stmt: sqlite.Stmt, arena: Allocator, col: c_int) ![]const u8 {
    return (try stmt.textAlloc(arena, col)) orelse error.CorruptRow;
}

fn decode(stmt: sqlite.Stmt, arena: Allocator) !Update {
    const flagged = (try stmt.text(6)) orelse return error.CorruptRow;
    return .{
        .id = try str(stmt, arena, 0),
        .repo = try str(stmt, arena, 1),
        .branch = try str(stmt, arena, 2),
        .commitSha = try str(stmt, arena, 3),
        .status = try str(stmt, arena, 4),
        .reason = try stmt.textAlloc(arena, 5),
        .flaggedPaths = try std.json.parseFromSliceLeaky([]const []const u8, arena, flagged, .{ .allocate = .alloc_always }),
        .createdBy = try str(stmt, arena, 7),
        .createdAt = stmt.int(8),
        .decidedBy = try stmt.textAlloc(arena, 9),
        .decidedAt = if (stmt.isNull(10)) null else stmt.int(10),
        .log = try str(stmt, arena, 11),
    };
}

pub const Record = struct { update: Update, swapping_at: ?i64 };
pub const CreateInput = struct {
    id: []const u8,
    repo: []const u8,
    branch: []const u8,
    commitSha: []const u8,
    createdBy: []const u8,
    now: i64,
};
pub const swap_busy_ms: i64 = 15 * 60 * 1000;
pub const log_cap: usize = 20_000;
const busy_where = "(status IN ('queued','checking','building','verifying') OR (status = 'swapping' AND swapping_at > ?))";
const insert = "INSERT INTO update_requests (id, repo, branch, commit_sha, status, created_by, created_at) SELECT ?, ?, ?, ?, 'queued', ?, ?";

pub fn getRequest(db: sqlite.Db, arena: Allocator, id: []const u8) !?Update {
    const record = try getRecord(db, arena, id) orelse return null;
    return record.update;
}

pub fn getRecord(db: sqlite.Db, arena: Allocator, id: []const u8) !?Record {
    const stmt = try codes.prepared(db, "SELECT " ++ columns ++ ", swapping_at FROM update_requests WHERE id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{ .update = try decode(stmt, arena), .swapping_at = if (stmt.isNull(12)) null else stmt.int(12) };
}

pub fn createRequest(db: sqlite.Db, arena: Allocator, input: CreateInput) !Update {
    try codes.execute(db, insert, &.{ .{ .text = input.id }, .{ .text = input.repo }, .{ .text = input.branch }, .{ .text = input.commitSha }, .{ .text = input.createdBy }, .{ .int = input.now } });
    return (try getRequest(db, arena, input.id)) orelse error.CorruptRow;
}

pub fn createIfIdle(db: sqlite.Db, arena: Allocator, input: CreateInput) !?Update {
    const n = try codes.touched(db, insert ++ " WHERE NOT EXISTS (SELECT 1 FROM update_requests WHERE " ++ busy_where ++ ") RETURNING id", &.{ .{ .text = input.id }, .{ .text = input.repo }, .{ .text = input.branch }, .{ .text = input.commitSha }, .{ .text = input.createdBy }, .{ .int = input.now }, .{ .int = input.now - swap_busy_ms } });
    if (n == 0) return null;
    return getRequest(db, arena, input.id);
}

pub fn hasBusyRequest(db: sqlite.Db, now: i64) !bool {
    return codes.exists(db, "SELECT 1 FROM update_requests WHERE " ++ busy_where, &.{.{ .int = now - swap_busy_ms }});
}

pub fn setStatus(db: sqlite.Db, id: []const u8, status: []const u8, reason: ?[]const u8, now: i64) !void {
    try codes.execute(db, "UPDATE update_requests SET status = ?, reason = COALESCE(?, reason), swapping_at = COALESCE(?, swapping_at) WHERE id = ?", &.{ .{ .text = status }, codes.Param.opt(reason), if (std.mem.eql(u8, status, "swapping")) .{ .int = now } else .none, .{ .text = id } });
}

pub fn setFlagged(db: sqlite.Db, arena: Allocator, id: []const u8, paths: []const []const u8) !void {
    const json = try std.json.Stringify.valueAlloc(arena, paths, .{});
    defer arena.free(json);
    try codes.execute(db, "UPDATE update_requests SET flagged_paths = ? WHERE id = ?", &.{ .{ .text = json }, .{ .text = id } });
}

pub fn deny(db: sqlite.Db, arena: Allocator, id: []const u8, user_id: []const u8, now: i64) !Update {
    const stmt = try codes.prepared(db, "UPDATE update_requests SET status = 'denied', decided_by = ?, decided_at = ? WHERE id = ? AND status = 'awaiting_approval' RETURNING " ++ columns, &.{ .{ .text = user_id }, .{ .int = now }, .{ .text = id } });
    defer stmt.finalize();
    if (!try stmt.step()) return error.NotAwaitingApproval;
    const update = try decode(stmt, arena);
    if (try stmt.step()) return error.CorruptRow;
    return update;
}

pub fn approve(db: sqlite.Db, arena: Allocator, id: []const u8, resolved_commit: ?[]const u8, user_id: []const u8, now: i64) !Update {
    const stmt = try codes.prepared(db, "UPDATE update_requests SET status = 'queued', decided_by = ?, decided_at = ? WHERE id = ? AND status = 'awaiting_approval' AND commit_sha = ? AND NOT EXISTS (SELECT 1 FROM update_requests WHERE " ++ busy_where ++ ") RETURNING " ++ columns, &.{ .{ .text = user_id }, .{ .int = now }, .{ .text = id }, codes.Param.opt(resolved_commit), .{ .int = now - swap_busy_ms } });
    defer stmt.finalize();
    if (try stmt.step()) {
        const update = try decode(stmt, arena);
        if (try stmt.step()) return error.CorruptRow;
        return update;
    }
    const update = try getRequest(db, arena, id) orelse return error.NotFound;
    if (!std.mem.eql(u8, update.status, "awaiting_approval")) return error.NotAwaitingApproval;
    if (resolved_commit == null or !std.mem.eql(u8, update.commitSha, resolved_commit.?)) return error.BranchMoved;
    return error.UpdateInProgress;
}

fn logTail(arena: Allocator, previous: []const u8, text: []const u8) ![]const u8 {
    const joined = try std.mem.concat(arena, u8, &.{ previous, text, "\n" });
    defer arena.free(joined);
    const units = try parity.utf16Len(joined);
    if (units <= log_cap) return arena.dupe(u8, joined);
    var skip = units - log_cap;
    var iterator = (try std.unicode.Utf8View.init(joined)).iterator();
    while (iterator.nextCodepointSlice()) |bytes| {
        const width: usize = if (bytes.len == 4) 2 else 1;
        if (skip < width) return std.mem.concat(arena, u8, &.{ "\xef\xbf\xbd", joined[iterator.i..] });
        skip -= width;
        if (skip == 0) return arena.dupe(u8, joined[iterator.i..]);
    }
    unreachable;
}

pub fn appendLog(db: sqlite.Db, arena: Allocator, id: []const u8, text: []const u8) !void {
    const own_transaction = !db.inTransaction();
    if (own_transaction) try db.begin();
    errdefer if (own_transaction) db.rollback() catch {};
    const stmt = try codes.prepared(db, "SELECT log FROM update_requests WHERE id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (try stmt.step()) {
        const tail = try logTail(arena, (try stmt.text(0)) orelse return error.CorruptRow, text);
        defer arena.free(tail);
        try codes.execute(db, "UPDATE update_requests SET log = ? WHERE id = ?", &.{ .{ .text = tail }, .{ .text = id } });
    }
    if (own_transaction) try db.commit();
}

pub fn failInterrupted(db: sqlite.Db) !void {
    try codes.execute(db, "UPDATE update_requests SET status = 'failed', reason = 'server stopped during the pipeline' WHERE status IN ('queued','checking','building','verifying')", &.{});
}

pub fn swappingIds(db: sqlite.Db, arena: Allocator) codes.Error![]const []const u8 {
    const stmt = try db.prepare("SELECT id FROM update_requests WHERE status = 'swapping'");
    defer stmt.finalize();
    var found: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) try found.append(arena, try str(stmt, arena, 0));
    return found.toOwnedSlice(arena);
}

pub fn failSwap(db: sqlite.Db, id: []const u8) !void {
    try codes.execute(db, "UPDATE update_requests SET status = 'failed', reason = 'swap_interrupted' WHERE id = ? AND status = 'swapping'", &.{.{ .text = id }});
}

const testing = std.testing;
const test_schema = "CREATE TABLE update_requests (id TEXT PRIMARY KEY, repo TEXT NOT NULL, branch TEXT NOT NULL, commit_sha TEXT NOT NULL, status TEXT NOT NULL, reason TEXT, flagged_paths TEXT NOT NULL DEFAULT '[]', created_by TEXT NOT NULL, created_at INTEGER NOT NULL, decided_by TEXT, decided_at INTEGER, swapping_at INTEGER, log TEXT NOT NULL DEFAULT '') STRICT";
fn testDb() !sqlite.Db {
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec(test_schema);
    return db;
}
fn testInput(id: []const u8) CreateInput {
    return .{ .id = id, .repo = "/repo", .branch = "main", .commitSha = "pinned", .createdBy = "admin", .now = 1_000_000 };
}

test "selfupdate requests: atomic idle claims and swap busy boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = try testDb();
    defer db.close();
    try testing.expect((try createIfIdle(db, a, testInput("first"))) != null);
    try testing.expect((try createIfIdle(db, a, testInput("second"))) == null);
    try setStatus(db, "first", "swapping", "retained", 100_000);
    try testing.expect(try hasBusyRequest(db, 100_000 + swap_busy_ms - 1));
    try testing.expect(!try hasBusyRequest(db, 100_000 + swap_busy_ms));
    try testing.expectEqual(@as(?i64, 100_000), (try getRecord(db, a, "first")).?.swapping_at);
    try setStatus(db, "first", "awaiting_approval", null, 2_000_000);
    try testing.expectEqualStrings("retained", (try getRequest(db, a, "first")).?.reason.?);
    try testing.expect((try createIfIdle(db, a, testInput("second"))) != null);
    try testing.expect((try getRequest(db, a, "missing")) == null);
}

test "selfupdate requests: approval pin idle and decision replay" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = try testDb();
    defer db.close();
    _ = try createRequest(db, a, testInput("approval"));
    try setStatus(db, "approval", "awaiting_approval", null, 0);
    try testing.expectError(error.BranchMoved, approve(db, a, "approval", "moved", "reviewer", 10));
    try testing.expectError(error.BranchMoved, approve(db, a, "approval", null, "reviewer", 10));
    _ = try createRequest(db, a, testInput("busy"));
    try testing.expectError(error.UpdateInProgress, approve(db, a, "approval", "pinned", "reviewer", 10));
    try setStatus(db, "busy", "done", null, 0);
    const queued = try approve(db, a, "approval", "pinned", "reviewer", 12);
    try testing.expectEqualStrings("queued", queued.status);
    try testing.expectEqualStrings("reviewer", queued.decidedBy.?);
    try testing.expectEqual(@as(?i64, 12), queued.decidedAt);
    try testing.expectError(error.NotAwaitingApproval, approve(db, a, "approval", "pinned", "other", 13));
    try testing.expectError(error.NotAwaitingApproval, deny(db, a, "approval", "other", 13));
    try testing.expectError(error.NotFound, approve(db, a, "missing", "pinned", "other", 13));
    try setStatus(db, "approval", "awaiting_approval", null, 0);
    const denied = try deny(db, a, "approval", "denier", 14);
    try testing.expectEqualStrings("denied", denied.status);
    try testing.expectEqualStrings("denier", denied.decidedBy.?);
    try testing.expectError(error.NotAwaitingApproval, deny(db, a, "approval", "other", 15));
}

test "selfupdate requests: rollback flagged paths recovery and logs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = try testDb();
    defer db.close();
    try db.begin();
    _ = try createIfIdle(db, a, testInput("rolled"));
    try db.rollback();
    try testing.expect((try getRequest(db, a, "rolled")) == null);
    _ = try createRequest(db, a, testInput("request"));
    try setFlagged(db, a, "request", &.{ "auth/\"quoted", "\u{1f600}" });
    try appendLog(db, a, "request", "first");
    try db.begin();
    try appendLog(db, a, "request", "rollback");
    try db.rollback();
    var row = (try getRequest(db, a, "request")).?;
    try testing.expectEqualStrings("first\n", row.log);
    try testing.expectEqualStrings("auth/\"quoted", row.flaggedPaths[0]);
    try testing.expectEqualStrings("\u{1f600}", row.flaggedPaths[1]);
    try appendLog(db, a, "missing", "ignored");
    try failInterrupted(db);
    row = (try getRequest(db, a, "request")).?;
    try testing.expectEqualStrings("failed", row.status);
    try testing.expectEqualStrings("server stopped during the pipeline", row.reason.?);
    try setStatus(db, "request", "swapping", null, 20);
    try failInterrupted(db);
    const swaps = try swappingIds(db, a);
    try testing.expectEqual(@as(usize, 1), swaps.len);
    try testing.expectEqualStrings("request", swaps[0]);
    try failSwap(db, "request");
    try testing.expectEqualStrings("swap_interrupted", (try getRequest(db, a, "request")).?.reason.?);
    try setStatus(db, "request", "done", "kept", 30);
    try failSwap(db, "request");
    try testing.expectEqualStrings("done", (try getRequest(db, a, "request")).?.status);
}

test "selfupdate requests: log cap counts UTF16 and replaces sliced surrogate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ascii = try a.alloc(u8, log_cap + 20);
    @memset(ascii, 'x');
    const tail = try logTail(a, "old", ascii);
    try testing.expectEqual(@as(usize, log_cap), try parity.utf16Len(tail));
    try testing.expectEqual(@as(u8, '\n'), tail[tail.len - 1]);
    const suffix = try a.alloc(u8, log_cap - 2);
    @memset(suffix, 'z');
    const split = try logTail(a, "\u{1f600}", suffix);
    try testing.expect(std.mem.startsWith(u8, split, "\xef\xbf\xbd"));
    try testing.expectEqual(@as(usize, log_cap), try parity.utf16Len(split));
    const whole_suffix = try a.alloc(u8, log_cap - 3);
    @memset(whole_suffix, 'z');
    const whole = try logTail(a, "a\u{1f600}", whole_suffix);
    try testing.expect(std.mem.startsWith(u8, whole, "\u{1f600}"));
    try testing.expectEqual(@as(usize, log_cap), try parity.utf16Len(whole));
    try testing.expectError(error.InvalidUtf8, logTail(a, "", "\xff"));
    const db = try testDb();
    defer db.close();
    _ = try createRequest(db, a, testInput("unicode"));
    try appendLog(db, a, "unicode", try std.mem.concat(a, u8, &.{ "\u{1f600}", suffix }));
    try testing.expectEqualStrings(split, (try getRequest(db, a, "unicode")).?.log);
    try testing.expectError(error.InvalidUtf8, appendLog(db, a, "unicode", "\xff"));
    try testing.expect(!db.inTransaction());
}

test "selfupdate requests: concurrent connections claim one idle slot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &path_buf);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/requests.db", .{path_buf[0..dir_len]});
    defer testing.allocator.free(path);
    const db = try sqlite.Db.open(testing.allocator, path);
    defer db.close();
    try db.exec(test_schema);
    const Racer = struct {
        connection: sqlite.Db,
        id: []const u8,
        ready: *std.atomic.Value(usize),
        start: *std.atomic.Value(bool),
        claimed: bool = false,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            _ = self.ready.fetchAdd(1, .release);
            while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
            const claim = createIfIdle(self.connection, arena.allocator(), testInput(self.id)) catch |err| {
                self.failure = err;
                return;
            };
            self.claimed = claim != null;
        }
    };
    var ready = std.atomic.Value(usize).init(0);
    var start = std.atomic.Value(bool).init(false);
    const db2 = try sqlite.Db.open(testing.allocator, path);
    defer db2.close();
    var racers = [_]Racer{
        .{ .connection = db, .id = "first", .ready = &ready, .start = &start },
        .{ .connection = db2, .id = "second", .ready = &ready, .start = &start },
    };
    const first = try std.Thread.spawn(.{}, Racer.run, .{&racers[0]});
    const second = std.Thread.spawn(.{}, Racer.run, .{&racers[1]}) catch |err| {
        start.store(true, .release);
        first.join();
        return err;
    };
    while (ready.load(.acquire) != 2) std.atomic.spinLoopHint();
    start.store(true, .release);
    first.join();
    second.join();
    for (racers) |racer| try testing.expect(racer.failure == null);
    try testing.expect(racers[0].claimed != racers[1].claimed);
}
