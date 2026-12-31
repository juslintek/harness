const std = @import("std");
const board = @import("../board/repo.zig");
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const triage = @import("../router/triage.zig");
const tracking = @import("../tracking/estimates.zig");

const Allocator = std.mem.Allocator;

pub const CompactTask = struct {
    id: []const u8,
    number: i64,
    title: []const u8,
    status: []const u8,
    assignee: ?[]const u8,
    holder: ?[]const u8,
    estimateMinutes: ?i64,

    pub fn fromRow(row: board.TaskView) CompactTask {
        return .{
            .id = row.id,
            .number = row.number,
            .title = row.title,
            .status = row.status,
            .assignee = if (row.assignee) |member| member.handle else null,
            .holder = if (row.holder) |member| member.handle else null,
            .estimateMinutes = row.estimateMinutes,
        };
    }
};

fn taskIdByNumber(db: sqlite.Db, arena: Allocator, org_id: []const u8, number: f64, project_id: ?[]const u8) !?[]const u8 {
    const stmt = try db.prepare("SELECT id FROM tasks WHERE org_id = ?1 AND number = ?2 AND (?3 IS NULL OR project_id = ?3)");
    defer stmt.finalize();
    try stmt.bindText(1, org_id);
    try stmt.bindReal(2, number);
    if (project_id) |id| try stmt.bindText(3, id);
    if (!try stmt.step()) return null;
    return stmt.textAlloc(arena, 0);
}

pub fn byNumber(db: sqlite.Db, arena: Allocator, member_id: []const u8, org_id: []const u8, number: f64) !?[]const u8 {
    if (try taskIdByNumber(db, arena, org_id, number, null)) |id| return id;
    var match: ?[]const u8 = null;
    for (try orgs.projects(db, arena, org_id)) |project| {
        if (std.mem.eql(u8, org_id, project.orgId)) continue;
        const id = try taskIdByNumber(db, arena, project.orgId, number, project.id) orelse continue;
        if (try access.projectAccess(db, arena, .{ .member = member_id }, project.id) == .none) continue;
        if (match != null) return error.AmbiguousTask;
        match = id;
    }
    return match;
}

fn writeTracking(db: sqlite.Db, arena: Allocator, task_id: []const u8, jw: *std.json.Stringify) !void {
    const classification = try db.prepare("SELECT difficulty, task_type, specialty, size FROM task_triage WHERE task_id = ?");
    defer classification.finalize();
    try classification.bindText(1, task_id);
    if (try classification.step()) {
        const size = try classification.textAlloc(arena, 3) orelse return error.CorruptRow;
        try jw.objectField("triage");
        try jw.write(.{
            .difficulty = try classification.textAlloc(arena, 0),
            .type = try classification.textAlloc(arena, 1),
            .specialty = try classification.textAlloc(arena, 2),
            .size = size,
        });
        const prior = if (std.meta.stringToEnum(triage.Size, size)) |known|
            try std.fmt.allocPrint(arena, "{d} min", .{tracking.priorMinutes(known)})
        else
            "undefined min";
        try jw.objectField("prior");
        try jw.write(prior);
    }

    const estimates = try db.prepare("SELECT kind, minutes, source, rationale FROM task_estimates WHERE task_id = ? ORDER BY created_at, rowid");
    defer estimates.finalize();
    try estimates.bindText(1, task_id);
    try jw.objectField("estimates");
    try jw.beginArray();
    while (try estimates.step()) try jw.write(.{
        .kind = try estimates.textAlloc(arena, 0),
        .minutes = estimates.int(1),
        .source = try estimates.textAlloc(arena, 2),
        .rationale = try estimates.textAlloc(arena, 3),
    });
    try jw.endArray();
}

pub fn detail(db: sqlite.Db, arena: Allocator, task: board.TaskView) ![]const u8 {
    const full = try board.detail(db, arena, task.id) orelse return error.CorruptRow;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try jw.beginObject();
    const compact = CompactTask.fromRow(task);
    inline for (@typeInfo(CompactTask).@"struct".field_names) |field| {
        try jw.objectField(field);
        try jw.write(@field(compact, field));
    }
    try writeTracking(db, arena, task.id, &jw);
    try jw.objectField("description");
    try jw.write(task.description);
    try jw.objectField("deps");
    try jw.beginArray();
    for (full.deps) |row| {
        if (std.mem.eql(u8, task.projectId, row.projectId)) try jw.write(CompactTask.fromRow(row));
    }
    try jw.endArray();
    try jw.objectField("subtasks");
    try jw.beginArray();
    for (full.subtasks) |row| {
        if (std.mem.eql(u8, task.projectId, row.projectId)) try jw.write(CompactTask.fromRow(row));
    }
    try jw.endArray();
    try jw.objectField("comments");
    try jw.beginArray();
    for (full.comments) |comment| try jw.write(.{
        .author = if (comment.author) |member| member.handle else null,
        .body = comment.body,
        .created_at = comment.createdAt,
    });
    try jw.endArray();
    try jw.endObject();
    return out.written();
}
