const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;
pub const Status = enum { pending, accepted, rejected };

const Task = struct {
    number: i64,
    projectId: []const u8,
    title: []const u8,
};

pub const View = struct {
    id: []const u8,
    taskId: []const u8,
    orgId: []const u8,
    projectId: ?[]const u8,
    authorId: ?[]const u8,
    authorHandle: []const u8,
    body: []const u8,
    scope: []const u8,
    type: []const u8 = "lesson",
    status: []const u8,
    reviewerId: ?[]const u8,
    reason: ?[]const u8,
    noteId: ?[]const u8,
    createdAt: i64,
    decidedAt: ?i64,
    task: ?Task,
};

const query =
    \\SELECT l.id, l.task_id, l.org_id, l.project_id, l.author_id, l.author_handle,
    \\       l.body, l.scope, l.status, l.reviewer_id, l.reason, l.note_id, l.created_at,
    \\       l.decided_at, t.number, t.project_id, t.title
    \\FROM lessons l LEFT JOIN tasks t ON t.id = l.task_id
    \\WHERE l.org_id = ?1 AND (?2 IS NULL OR l.status = ?2)
    \\    AND (l.project_id IS NULL OR EXISTS (
    \\        SELECT 1 FROM projects p WHERE p.org_id = ?1 AND p.id = l.project_id
    \\    ))
    \\ORDER BY l.created_at, l.id
;

fn text(stmt: sqlite.Stmt, arena: Allocator, column: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, column) orelse error.CorruptRow;
}

fn read(stmt: sqlite.Stmt, arena: Allocator) !View {
    return .{
        .id = try text(stmt, arena, 0),
        .taskId = try text(stmt, arena, 1),
        .orgId = try text(stmt, arena, 2),
        .projectId = try stmt.textAlloc(arena, 3),
        .authorId = try stmt.textAlloc(arena, 4),
        .authorHandle = try text(stmt, arena, 5),
        .body = try text(stmt, arena, 6),
        .scope = try text(stmt, arena, 7),
        .status = try text(stmt, arena, 8),
        .reviewerId = try stmt.textAlloc(arena, 9),
        .reason = try stmt.textAlloc(arena, 10),
        .noteId = try stmt.textAlloc(arena, 11),
        .createdAt = stmt.int(12),
        .decidedAt = if (stmt.isNull(13)) null else stmt.int(13),
        .task = if (stmt.isNull(14)) null else .{
            .number = stmt.int(14),
            .projectId = try text(stmt, arena, 15),
            .title = try text(stmt, arena, 16),
        },
    };
}

pub fn list(db: sqlite.Db, arena: Allocator, org: []const u8, status: ?Status) ![]View {
    const stmt = try codes.prepared(db, query, &.{
        .{ .text = org },
        .opt(if (status) |value| @tagName(value) else null),
    });
    defer stmt.finalize();
    var items: std.ArrayList(View) = .empty;
    while (try stmt.step()) try items.append(arena, try read(stmt, arena));
    return items.items;
}
