//! Read side of the board routes. IDs and task numbers are kept separate, as in board/repo.ts.
const std = @import("std");
const codes = @import("../auth/codes.zig");
const orgs = @import("../orgs/repo.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;
const Error = codes.Error || orgs.Error;

pub const PersonRef = struct { handle: []const u8, displayName: []const u8, kind: orgs.Kind };
pub const TaskView = struct {
    id: []const u8,
    orgId: []const u8,
    projectId: []const u8,
    number: i64,
    parentId: ?[]const u8,
    title: []const u8,
    description: []const u8,
    status: []const u8,
    rank: f64,
    assigneeId: ?[]const u8,
    holderId: ?[]const u8,
    assignee: ?PersonRef,
    holder: ?PersonRef,
    checkedOutAt: ?i64,
    estimateMinutes: ?i64,
    createdBy: []const u8,
    createdAt: i64,
    updatedAt: i64,
};
pub const CommentView = struct {
    id: []const u8,
    taskId: []const u8,
    authorId: ?[]const u8,
    author: ?PersonRef,
    body: []const u8,
    createdAt: i64,
};
pub const TaskDetail = struct { task: TaskView, deps: []TaskView, subtasks: []TaskView, comments: []CommentView };
pub const ProjectMemberView = struct {
    id: []const u8,
    handle: []const u8,
    displayName: []const u8,
    kind: orgs.Kind,
    orgName: []const u8,
};
pub const Dependency = struct { taskId: []const u8, dependsOn: []const u8 };

fn str(stmt: sqlite.Stmt, arena: Allocator, column: c_int) Error![]const u8 {
    return try stmt.textAlloc(arena, column) orelse error.CorruptRow;
}
fn optStr(stmt: sqlite.Stmt, arena: Allocator, column: c_int) Error!?[]const u8 {
    return try stmt.textAlloc(arena, column);
}
fn optInt(stmt: sqlite.Stmt, column: c_int) ?i64 {
    return if (stmt.isNull(column)) null else stmt.int(column);
}
fn person(member: ?orgs.MemberRow) ?PersonRef {
    const m = member orelse return null;
    return .{ .handle = m.handle, .displayName = m.displayName, .kind = m.kind };
}

fn readTask(stmt: sqlite.Stmt, db: sqlite.Db, arena: Allocator) Error!TaskView {
    const assignee_id = try optStr(stmt, arena, 9);
    const holder_id = try optStr(stmt, arena, 10);
    const assignee = if (assignee_id) |id| try orgs.memberById(db, arena, id) else null;
    const holder = if (holder_id) |id| try orgs.memberById(db, arena, id) else null;
    return .{
        .id = try str(stmt, arena, 0),
        .orgId = try str(stmt, arena, 1),
        .projectId = try str(stmt, arena, 2),
        .number = stmt.int(3),
        .parentId = try optStr(stmt, arena, 4),
        .title = try str(stmt, arena, 5),
        .description = try str(stmt, arena, 6),
        .status = try str(stmt, arena, 7),
        .rank = stmt.real(8),
        .assigneeId = assignee_id,
        .holderId = holder_id,
        .assignee = person(assignee),
        .holder = person(holder),
        .checkedOutAt = optInt(stmt, 11),
        .estimateMinutes = optInt(stmt, 12),
        .createdBy = try str(stmt, arena, 13),
        .createdAt = stmt.int(14),
        .updatedAt = stmt.int(15),
    };
}

fn oneTask(db: sqlite.Db, arena: Allocator, id: []const u8) Error!?TaskView {
    const stmt = try codes.prepared(db, "SELECT id, org_id, project_id, number, parent_id, title, description, status, rank, assignee_id, holder_id, checked_out_at, estimate_minutes, created_by, created_at, updated_at FROM tasks WHERE id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return try readTask(stmt, db, arena);
}

pub fn task(db: sqlite.Db, arena: Allocator, id: []const u8) Error!?TaskView {
    return oneTask(db, arena, id);
}

pub fn tasks(db: sqlite.Db, arena: Allocator, project_id: []const u8, status: ?[]const u8, assignee_id: ?[]const u8) Error![]TaskView {
    const stmt = try codes.prepared(
        db,
        "SELECT id, org_id, project_id, number, parent_id, title, description, status, rank, assignee_id, holder_id, checked_out_at, estimate_minutes, created_by, created_at, updated_at FROM tasks WHERE project_id = ? AND (? IS NULL OR status = ?) AND (? IS NULL OR assignee_id = ?) ORDER BY status, rank, number",
        &.{ .{ .text = project_id }, codes.Param.opt(status), codes.Param.opt(status), codes.Param.opt(assignee_id), codes.Param.opt(assignee_id) },
    );
    defer stmt.finalize();
    var rows: std.ArrayList(TaskView) = .empty;
    while (try stmt.step()) try rows.append(arena, try readTask(stmt, db, arena));
    return rows.items;
}

pub fn dependencies(db: sqlite.Db, arena: Allocator, project_id: []const u8) Error![]Dependency {
    const stmt = try codes.prepared(db, "SELECT d.task_id, d.depends_on FROM task_deps d JOIN tasks t ON t.id = d.task_id WHERE t.project_id = ?", &.{.{ .text = project_id }});
    defer stmt.finalize();
    var rows: std.ArrayList(Dependency) = .empty;
    while (try stmt.step()) try rows.append(arena, .{ .taskId = try str(stmt, arena, 0), .dependsOn = try str(stmt, arena, 1) });
    return rows.items;
}

fn taskList(db: sqlite.Db, arena: Allocator, sql: []const u8, id: []const u8) Error![]TaskView {
    const stmt = try codes.prepared(db, sql, &.{.{ .text = id }});
    defer stmt.finalize();
    var rows: std.ArrayList(TaskView) = .empty;
    while (try stmt.step()) try rows.append(arena, try readTask(stmt, db, arena));
    return rows.items;
}

fn readComment(stmt: sqlite.Stmt, db: sqlite.Db, arena: Allocator) Error!CommentView {
    const author_id = try optStr(stmt, arena, 2);
    const author = if (author_id) |id| try orgs.memberById(db, arena, id) else null;
    return .{
        .id = try str(stmt, arena, 0),
        .taskId = try str(stmt, arena, 1),
        .authorId = author_id,
        .author = person(author),
        .body = try str(stmt, arena, 3),
        .createdAt = stmt.int(4),
    };
}

pub fn detail(db: sqlite.Db, arena: Allocator, id: []const u8) Error!?TaskDetail {
    const main = try oneTask(db, arena, id) orelse return null;
    const deps = try taskList(db, arena, "SELECT t.id, t.org_id, t.project_id, t.number, t.parent_id, t.title, t.description, t.status, t.rank, t.assignee_id, t.holder_id, t.checked_out_at, t.estimate_minutes, t.created_by, t.created_at, t.updated_at FROM tasks t JOIN task_deps d ON d.depends_on = t.id WHERE d.task_id = ? ORDER BY t.number", id);
    const subtasks = try taskList(db, arena, "SELECT id, org_id, project_id, number, parent_id, title, description, status, rank, assignee_id, holder_id, checked_out_at, estimate_minutes, created_by, created_at, updated_at FROM tasks WHERE parent_id = ? ORDER BY rank, number", id);
    const stmt = try codes.prepared(db, "SELECT id, task_id, author_id, body, created_at FROM comments WHERE task_id = ? ORDER BY created_at, id", &.{.{ .text = id }});
    defer stmt.finalize();
    var comments: std.ArrayList(CommentView) = .empty;
    while (try stmt.step()) try comments.append(arena, try readComment(stmt, db, arena));
    return .{ .task = main, .deps = deps, .subtasks = subtasks, .comments = comments.items };
}

fn writable(role: orgs.Role) bool {
    return role != .viewer;
}
fn writerForProject(db: sqlite.Db, arena: Allocator, project: orgs.ProjectRow, member: orgs.MemberRow) Error!bool {
    if (std.mem.eql(u8, project.orgId, member.orgId)) return writable(member.role);
    const stmt = try codes.prepared(db, "SELECT permission FROM grants WHERE project_id = ? AND org_id = ?", &.{ .{ .text = project.id }, .{ .text = member.orgId } });
    defer stmt.finalize();
    if (!try stmt.step()) return false;
    const permission = try str(stmt, arena, 0);
    return writable(member.role) and std.mem.eql(u8, permission, "write");
}

pub fn projectWriters(db: sqlite.Db, arena: Allocator, project_id: []const u8) Error![]ProjectMemberView {
    const project = try orgs.projectById(db, arena, project_id) orelse return &.{};
    const stmt = try codes.prepared(db, "SELECT id, name FROM orgs WHERE id = ? UNION ALL SELECT o.id, o.name FROM grants g JOIN orgs o ON o.id = g.org_id WHERE g.project_id = ?", &.{ .{ .text = project.orgId }, .{ .text = project.id } });
    defer stmt.finalize();
    var out: std.ArrayList(ProjectMemberView) = .empty;
    while (try stmt.step()) {
        const org_id = try str(stmt, arena, 0);
        const org_name = try str(stmt, arena, 1);
        const members = try orgs.members(db, arena, org_id);
        for (members) |member| {
            if (!try writerForProject(db, arena, project, member)) continue;
            try out.append(arena, .{ .id = member.id, .handle = member.handle, .displayName = member.displayName, .kind = member.kind, .orgName = org_name });
        }
    }
    return out.items;
}

test {
    _ = @import("routes.zig");
}
