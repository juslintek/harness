const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const triage_mod = @import("../router/triage.zig");
const board = @import("../board/repo.zig");

pub const Kind = enum { planner, reviewer };
pub const Source = enum { agent, human };

pub fn addAgentInTransaction(db: sqlite.Db, io: std.Io, task_id: []const u8, member_id: []const u8, kind: Kind, minutes: i64, rationale: ?[]const u8) sqlite.Error!void {
    return addInTransaction(db, io, task_id, member_id, kind, minutes, rationale, .agent);
}

pub fn addInTransaction(db: sqlite.Db, io: std.Io, task_id: []const u8, member_id: []const u8, kind: Kind, minutes: i64, rationale: ?[]const u8, source: Source) sqlite.Error!void {
    const id = ids.uuidV7(io);
    const insert = try db.prepare("INSERT INTO task_estimates (id, task_id, kind, minutes, source, by_member, rationale, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)");
    defer insert.finalize();
    try insert.bindText(1, &id);
    try insert.bindText(2, task_id);
    try insert.bindText(3, @tagName(kind));
    try insert.bindInt(4, minutes);
    try insert.bindText(5, @tagName(source));
    try insert.bindText(6, member_id);
    if (rationale) |text| try insert.bindText(7, text) else try insert.bindNull(7);
    try insert.bindInt(8, ids.nowMs(io));
    _ = try insert.step();

    if (kind == .planner) {
        const update = try db.prepare("UPDATE tasks SET estimate_minutes = ?1 WHERE id = ?2");
        defer update.finalize();
        try update.bindInt(1, minutes);
        try update.bindText(2, task_id);
        _ = try update.step();
    }
}

const SeedCtx = struct {
    io: std.Io,
    task_id: []const u8,
    size: triage_mod.Size,
    now_ms: i64,
};

pub fn priorMinutes(size: triage_mod.Size) i64 {
    return switch (size) {
        .xs => 15,
        .s => 60,
        .m => 240,
        .l => 960,
        .xl => 2880,
    };
}

fn seedTransaction(ctx: SeedCtx, db: sqlite.Db) (sqlite.Error || error{NotFound})!void {
    const task = try db.prepare("SELECT estimate_minutes FROM tasks WHERE id = ?1");
    defer task.finalize();
    try task.bindText(1, ctx.task_id);
    if (!try task.step()) return error.NotFound;
    if (!task.isNull(0)) return;

    const planner = try db.prepare("SELECT 1 FROM task_estimates WHERE task_id = ?1 AND kind = 'planner' LIMIT 1");
    defer planner.finalize();
    try planner.bindText(1, ctx.task_id);
    if (try planner.step()) return;

    const id = ids.uuidV7(ctx.io);
    const insert = try db.prepare(
        "INSERT INTO task_estimates (id, task_id, kind, minutes, source, by_member, rationale, created_at) VALUES (?1, ?2, 'planner', ?3, 'laya_prior', NULL, 'size bucket prior', ?4)",
    );
    defer insert.finalize();
    try insert.bindText(1, &id);
    try insert.bindText(2, ctx.task_id);
    try insert.bindInt(3, priorMinutes(ctx.size));
    try insert.bindInt(4, ctx.now_ms);
    _ = try insert.step();

    const update = try db.prepare("UPDATE tasks SET estimate_minutes = ?1 WHERE id = ?2 AND estimate_minutes IS NULL");
    defer update.finalize();
    try update.bindInt(1, priorMinutes(ctx.size));
    try update.bindText(2, ctx.task_id);
    _ = try update.step();
}

pub fn seedPriorLocked(io: std.Io, db: sqlite.Db, task_id: []const u8, size: triage_mod.Size, now_ms: i64) (sqlite.Error || error{NotFound})!void {
    try db.transaction(SeedCtx{ .io = io, .task_id = task_id, .size = size, .now_ms = now_ms }, seedTransaction);
}

fn testDb() !sqlite.Db {
    const db = try sqlite.Db.open(std.testing.allocator, ":memory:");
    errdefer db.close();
    try db.exec("PRAGMA foreign_keys = ON");
    try db.exec(
        \\CREATE TABLE tasks (id TEXT PRIMARY KEY, estimate_minutes INTEGER, updated_at INTEGER NOT NULL);
        \\CREATE TABLE task_triage (task_id TEXT PRIMARY KEY REFERENCES tasks(id) ON DELETE CASCADE, difficulty TEXT NOT NULL, task_type TEXT NOT NULL, specialty TEXT, size TEXT NOT NULL, source TEXT NOT NULL, detail TEXT NOT NULL, created_at INTEGER NOT NULL);
        \\CREATE TABLE task_estimates (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE, kind TEXT NOT NULL, minutes INTEGER NOT NULL CHECK (minutes > 0), source TEXT NOT NULL, by_member TEXT, rationale TEXT, created_at INTEGER NOT NULL);
    );
    return db;
}

fn count(db: sqlite.Db, sql: [:0]const u8, task_id: []const u8) !i64 {
    const stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, task_id);
    if (!try stmt.step()) return error.Step;
    return stmt.int(0);
}

fn estimate(db: sqlite.Db, task_id: []const u8) !?i64 {
    const stmt = try db.prepare("SELECT estimate_minutes FROM tasks WHERE id = ?1");
    defer stmt.finalize();
    try stmt.bindText(1, task_id);
    if (!try stmt.step()) return null;
    if (stmt.isNull(0)) return null;
    return stmt.int(0);
}

fn insertTask(db: sqlite.Db, task_id: []const u8, minutes: ?i64) !void {
    const stmt = try db.prepare("INSERT INTO tasks (id, estimate_minutes, updated_at) VALUES (?1, ?2, 1)");
    defer stmt.finalize();
    try stmt.bindText(1, task_id);
    if (minutes) |value| try stmt.bindInt(2, value) else try stmt.bindNull(2);
    _ = try stmt.step();
}

fn taskView(task_id: []const u8, estimate_minutes: ?i64) board.TaskView {
    return .{
        .id = task_id,
        .orgId = "org",
        .projectId = "project",
        .number = 1,
        .parentId = null,
        .title = "title",
        .description = "description",
        .status = "todo",
        .rank = 1,
        .assigneeId = null,
        .holderId = null,
        .assignee = null,
        .holder = null,
        .checkedOutAt = null,
        .estimateMinutes = estimate_minutes,
        .createdBy = "member",
        .createdAt = 1,
        .updatedAt = 1,
    };
}

test "tracking prior records triage and seeds each size once" {
    const db = try testDb();
    defer db.close();
    const sizes = [_]triage_mod.Size{ .xs, .s, .m, .l, .xl };
    const minutes = [_]i64{ 15, 60, 240, 960, 2880 };
    for (sizes, 0..) |size, i| {
        const task_id = try std.fmt.allocPrint(std.testing.allocator, "task-{d}", .{i});
        defer std.testing.allocator.free(task_id);
        try insertTask(db, task_id, null);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const triage: triage_mod.TaskTriage = .{
            .source = .laya,
            .difficulty = .hard,
            .taskType = .bugfix,
            .specialty = null,
            .size = size,
            .p = .{ .difficulty = 0.8, .taskType = 0.7 },
        };
        try triage_mod.storeLocked(db, arena.allocator(), task_id, triage, 20 + @as(i64, @intCast(i)));
        if (i == 0) {
            const row = try db.prepare("SELECT difficulty, task_type, specialty, size, source, detail, created_at FROM task_triage WHERE task_id = ?1");
            defer row.finalize();
            try row.bindText(1, task_id);
            try std.testing.expect(try row.step());
            try std.testing.expectEqualStrings("hard", (try row.text(0)).?);
            try std.testing.expectEqualStrings("bugfix", (try row.text(1)).?);
            try std.testing.expect(row.isNull(2));
            try std.testing.expectEqualStrings("xs", (try row.text(3)).?);
            try std.testing.expectEqualStrings("laya", (try row.text(4)).?);
            try std.testing.expectEqualStrings("{\"difficulty\":0.8,\"taskType\":0.7}", (try row.text(5)).?);
            try std.testing.expectEqual(@as(i64, 20), row.int(6));
        }
        var hash_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer hash_arena.deinit();
        const before_hash = try board.editHash(hash_arena.allocator(), taskView(task_id, try estimate(db, task_id)));
        try seedPriorLocked(std.testing.io, db, task_id, size, 30 + @as(i64, @intCast(i)));
        try seedPriorLocked(std.testing.io, db, task_id, size, 40 + @as(i64, @intCast(i)));
        try std.testing.expectEqual(@as(?i64, minutes[i]), try estimate(db, task_id));
        if (i == 0) {
            const after_hash = try board.editHash(hash_arena.allocator(), taskView(task_id, try estimate(db, task_id)));
            try std.testing.expect(!std.mem.eql(u8, &before_hash, &after_hash));
        }
        try std.testing.expectEqual(@as(i64, 1), try count(db, "SELECT count(*) FROM task_estimates WHERE task_id = ?1", task_id));
        try std.testing.expectEqual(@as(i64, 1), try count(db, "SELECT count(*) FROM task_triage WHERE task_id = ?1", task_id));
    }
}

test "tracking prior respects explicit zero and an existing planner estimate" {
    const db = try testDb();
    defer db.close();
    try insertTask(db, "zero", 0);
    try insertTask(db, "planner", null);
    try db.exec("INSERT INTO task_estimates (id, task_id, kind, minutes, source, created_at) VALUES ('planner-row', 'planner', 'planner', 90, 'agent', 1)");
    try seedPriorLocked(std.testing.io, db, "zero", .m, 1);
    try seedPriorLocked(std.testing.io, db, "planner", .m, 2);
    try std.testing.expectEqual(@as(?i64, 0), try estimate(db, "zero"));
    try std.testing.expectEqual(@as(?i64, null), try estimate(db, "planner"));
    try std.testing.expectEqual(@as(i64, 0), try count(db, "SELECT count(*) FROM task_estimates WHERE task_id = ?1", "zero"));
    try std.testing.expectEqual(@as(i64, 1), try count(db, "SELECT count(*) FROM task_estimates WHERE task_id = ?1", "planner"));
}

test "tracking prior failure leaves committed triage and no partial estimate" {
    const db = try testDb();
    defer db.close();
    try insertTask(db, "task", null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try triage_mod.storeLocked(db, arena.allocator(), "task", .{
        .source = .fallback,
        .difficulty = .medium,
        .taskType = .feature,
        .specialty = null,
        .size = .m,
        .p = .{},
    }, 1);
    try db.exec("CREATE TRIGGER reject_prior BEFORE INSERT ON task_estimates BEGIN SELECT RAISE(ABORT, 'prior rejected'); END");
    try std.testing.expectError(error.Constraint, seedPriorLocked(std.testing.io, db, "task", .m, 2));
    try std.testing.expectEqual(@as(i64, 1), try count(db, "SELECT count(*) FROM task_triage WHERE task_id = ?1", "task"));
    try std.testing.expectEqual(@as(i64, 0), try count(db, "SELECT count(*) FROM task_estimates WHERE task_id = ?1", "task"));
    try std.testing.expectEqual(@as(?i64, null), try estimate(db, "task"));
    try std.testing.expectError(error.NotFound, seedPriorLocked(std.testing.io, db, "missing", .m, 3));
    var missing_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer missing_arena.deinit();
    try std.testing.expectError(error.Constraint, triage_mod.storeLocked(db, missing_arena.allocator(), "missing", .{
        .source = .laya,
        .difficulty = .medium,
        .taskType = .feature,
        .specialty = null,
        .size = .m,
        .p = .{},
    }, 4));
    try std.testing.expectEqual(@as(i64, 0), try count(db, "SELECT count(*) FROM task_triage WHERE task_id = ?1", "missing"));
}

test "tracking prior waits for a concurrent planner writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/prior.db", .{base});
    defer std.testing.allocator.free(path);
    const db = try sqlite.Db.open(std.testing.allocator, path);
    defer db.close();
    try db.exec("PRAGMA foreign_keys = ON");
    try db.exec(
        \\CREATE TABLE tasks (id TEXT PRIMARY KEY, estimate_minutes INTEGER, updated_at INTEGER NOT NULL);
        \\CREATE TABLE task_estimates (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE, kind TEXT NOT NULL, minutes INTEGER NOT NULL CHECK (minutes > 0), source TEXT NOT NULL, by_member TEXT, rationale TEXT, created_at INTEGER NOT NULL);
        \\INSERT INTO tasks (id, estimate_minutes, updated_at) VALUES ('race', NULL, 1);
    );
    const planner_db = try sqlite.Db.open(std.testing.allocator, path);
    defer planner_db.close();
    const Worker = struct {
        ready: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),
        db: sqlite.Db,

        fn run(worker: *@This()) void {
            worker.ready.store(true, .release);
            seedPriorLocked(std.testing.io, worker.db, "race", .m, 3) catch {
                worker.failed.store(true, .release);
            };
        }
    };
    try db.begin();
    try db.exec("INSERT INTO task_estimates (id, task_id, kind, minutes, source, created_at) VALUES ('planner', 'race', 'planner', 180, 'agent', 2); UPDATE tasks SET estimate_minutes = 180 WHERE id = 'race'");
    var worker: Worker = .{ .db = planner_db };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (!worker.ready.load(.acquire)) std.atomic.spinLoopHint();
    try std.testing.io.sleep(.fromMilliseconds(20), .awake);
    try db.commit();
    thread.join();
    try std.testing.expect(!worker.failed.load(.acquire));
    try std.testing.expectEqual(@as(?i64, 180), try estimate(db, "race"));
    try std.testing.expectEqual(@as(i64, 1), try count(db, "SELECT count(*) FROM task_estimates WHERE task_id = ?1", "race"));
}
