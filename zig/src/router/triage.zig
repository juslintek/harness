const std = @import("std");
const sqlite = @import("../db/sqlite.zig");

pub const Source = enum { laya, fallback };
pub const Difficulty = enum { easy, medium, hard };
pub const TaskType = enum { feature, bugfix, refactor, @"test", docs, review, ops, research };
pub const Specialty = enum { frontend, backend, database, devops, security, writing, mobile };
pub const Size = enum { xs, s, m, l, xl };

pub const Confidence = struct {
    difficulty: ?f64 = null,
    taskType: ?f64 = null,
    specialty: ?f64 = null,
    size: ?f64 = null,
};

pub const TaskTriage = struct {
    source: Source,
    difficulty: Difficulty,
    taskType: TaskType,
    specialty: ?Specialty,
    size: Size,
    p: Confidence,
};

const Detail = struct {
    p: Confidence,

    pub fn jsonStringify(self: Detail, jw: anytype) !void {
        try jw.beginObject();
        if (self.p.difficulty) |v| {
            try jw.objectField("difficulty");
            try jw.write(v);
        }
        if (self.p.taskType) |v| {
            try jw.objectField("taskType");
            try jw.write(v);
        }
        if (self.p.specialty) |v| {
            try jw.objectField("specialty");
            try jw.write(v);
        }
        if (self.p.size) |v| {
            try jw.objectField("size");
            try jw.write(v);
        }
        try jw.endObject();
    }
};

pub fn storeLocked(db: sqlite.Db, arena: std.mem.Allocator, task_id: []const u8, triage: TaskTriage, now_ms: i64) (sqlite.Error || std.mem.Allocator.Error)!void {
    const detail = try std.json.Stringify.valueAlloc(arena, Detail{ .p = triage.p }, .{});
    const stmt = try db.prepare(
        "INSERT OR REPLACE INTO task_triage (task_id, difficulty, task_type, specialty, size, source, detail, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
    );
    defer stmt.finalize();
    try stmt.bindText(1, task_id);
    try stmt.bindText(2, @tagName(triage.difficulty));
    try stmt.bindText(3, @tagName(triage.taskType));
    if (triage.specialty) |specialty| try stmt.bindText(4, @tagName(specialty)) else try stmt.bindNull(4);
    try stmt.bindText(5, @tagName(triage.size));
    try stmt.bindText(6, @tagName(triage.source));
    try stmt.bindText(7, detail);
    try stmt.bindInt(8, now_ms);
    _ = try stmt.step();
}
