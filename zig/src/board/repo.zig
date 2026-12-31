const std = @import("std");
const codes = @import("../auth/codes.zig");
const orgs = @import("../orgs/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");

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
pub const TaskDetail = struct { task: TaskView, editHash: [64]u8, deps: []TaskView, subtasks: []TaskView, comments: []CommentView };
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

pub const Status = enum { backlog, todo, in_progress, in_review, done, blocked, cancelled };
pub const Move = struct { to: Status, beforeId: ?[]const u8 = null };
pub const Transition = union(enum) { checkout, release, move: Move };
pub const TransitionResult = union(enum) {
    task: TaskView,
    not_found,
    held: []const u8,
    deps_open: []const i64,
    children_open: []const i64,
};

const open_status = "status NOT IN ('done', 'cancelled')";
const open_deps =
    "FROM task_deps d JOIN tasks t ON t.id = d.depends_on WHERE d.task_id = ";

fn openNumbers(db: sqlite.Db, arena: Allocator, sql: []const u8, id: []const u8) Error![]const i64 {
    const stmt = try codes.prepared(db, sql, &.{.{ .text = id }});
    defer stmt.finalize();
    var numbers: std.ArrayList(i64) = .empty;
    while (try stmt.step()) try numbers.append(arena, stmt.int(0));
    return numbers.items;
}

fn checkoutLocked(db: sqlite.Db, arena: Allocator, current: TaskView, member_id: []const u8, now: i64) Error!?TransitionResult {
    const touched = try codes.touched(db, "UPDATE tasks SET checked_out_at = CASE WHEN holder_id = ?1 THEN checked_out_at ELSE ?2 END, " ++
        "holder_id = ?1, status = 'in_progress', updated_at = ?2 " ++
        "WHERE id = ?3 AND (holder_id IS NULL OR holder_id = ?1) AND " ++ open_status ++
        " AND NOT EXISTS (SELECT 1 " ++ open_deps ++ "?3 AND t." ++ open_status ++ ") RETURNING id", &.{ .{ .text = member_id }, .{ .int = now }, .{ .text = current.id } });
    if (touched == 1) return null;
    if (std.mem.eql(u8, current.status, "done") or std.mem.eql(u8, current.status, "cancelled")) return .not_found;
    if (current.holderId) |holder| {
        if (!std.mem.eql(u8, holder, member_id)) return .{ .held = holder };
    }
    return .{ .deps_open = try openNumbers(db, arena, "SELECT t.number " ++ open_deps ++ "? AND t." ++ open_status ++ " ORDER BY t.number", current.id) };
}

fn nextRank(db: sqlite.Db, project_id: []const u8, status: []const u8) Error!f64 {
    const stmt = try codes.prepared(db, "SELECT COALESCE(MAX(rank), 0) + 1 FROM tasks WHERE project_id = ? AND status = ?", &.{ .{ .text = project_id }, .{ .text = status } });
    defer stmt.finalize();
    if (!try stmt.step()) return error.CorruptRow;
    return stmt.real(0);
}

fn predecessorRank(db: sqlite.Db, current: TaskView, before: TaskView) Error!?f64 {
    const stmt = try codes.prepared(db, "SELECT MAX(rank) FROM tasks WHERE project_id = ? AND status = ? AND id <> ? AND rank < ?", &.{ .{ .text = current.projectId }, .{ .text = before.status }, .{ .text = current.id } });
    defer stmt.finalize();
    try stmt.bindReal(4, before.rank);
    if (!try stmt.step()) return error.CorruptRow;
    return if (stmt.isNull(0)) null else stmt.real(0);
}

fn rankFor(db: sqlite.Db, arena: Allocator, current: TaskView, status: []const u8, before_id: ?[]const u8) Error!f64 {
    const id = before_id orelse return nextRank(db, current.projectId, status);
    const before = try oneTask(db, arena, id) orelse return nextRank(db, current.projectId, status);
    if (!std.mem.eql(u8, before.projectId, current.projectId) or !std.mem.eql(u8, before.status, status)) {
        return nextRank(db, current.projectId, status);
    }

    const lo = try predecessorRank(db, current, before) orelse return before.rank - 1;
    const midpoint = (lo + before.rank) / 2;
    if (midpoint > lo and midpoint < before.rank) return midpoint;

    try codes.execute(db,
        \\UPDATE tasks SET rank = r.n FROM (
        \\ SELECT id, ROW_NUMBER() OVER (ORDER BY rank, number) AS n FROM tasks
        \\ WHERE project_id = ? AND status = ?) r
        \\WHERE tasks.id = r.id
    , &.{ .{ .text = current.projectId }, .{ .text = status } });
    const normalized = (try oneTask(db, arena, id)) orelse return error.CorruptRow;
    const new_lo = try predecessorRank(db, current, normalized) orelse return normalized.rank - 1;
    return (new_lo + normalized.rank) / 2;
}

fn keepsCheckout(to: Status) bool {
    return to == .in_review or to == .blocked or to == .in_progress;
}

fn applyMove(db: sqlite.Db, arena: Allocator, current: TaskView, move: Move, now: i64) Error!void {
    const rank = try rankFor(db, arena, current, @tagName(move.to), move.beforeId);
    const keep = keepsCheckout(move.to);
    const stmt = try codes.prepared(db,
        \\UPDATE tasks SET status = ?1, updated_at = ?2,
        \\ holder_id = CASE WHEN ?3 THEN holder_id END,
        \\ checked_out_at = CASE WHEN ?3 THEN checked_out_at END,
        \\ rank = ?5 WHERE id = ?4
    , &.{ .{ .text = @tagName(move.to) }, .{ .int = now }, .{ .int = @intFromBool(keep) }, .{ .text = current.id } });
    defer stmt.finalize();
    try stmt.bindReal(5, rank);
    _ = try stmt.step();
}

fn requireLocalLease(db: sqlite.Db, project_id: []const u8) (Error || error{RemoteLeaseUnavailable})!void {
    if (try codes.exists(db, "SELECT 1 FROM projects WHERE id = ? AND home_instance <> ''", &.{.{ .text = project_id }})) {
        return error.RemoteLeaseUnavailable;
    }
}

pub fn releaseHeldBy(db: sqlite.Db, arena: Allocator, project_id: []const u8, org_id: []const u8, now: i64) Error![]const []const u8 {
    const stmt = try codes.prepared(db,
        \\UPDATE tasks SET holder_id = NULL, checked_out_at = NULL, updated_at = ?
        \\WHERE project_id = ? AND holder_id IN (SELECT id FROM members WHERE org_id = ?)
        \\RETURNING id
    , &.{ .{ .int = now }, .{ .text = project_id }, .{ .text = org_id } });
    defer stmt.finalize();
    var changed: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) try changed.append(arena, (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow);
    return changed.items;
}

pub fn transitionLocked(
    db: sqlite.Db,
    arena: Allocator,
    current: TaskView,
    member_id: []const u8,
    action: Transition,
    now: i64,
) (Error || error{RemoteLeaseUnavailable})!TransitionResult {
    switch (action) {
        .checkout => {
            try requireLocalLease(db, current.projectId);
            if (try checkoutLocked(db, arena, current, member_id, now)) |refusal| return refusal;
        },
        .release => {
            try requireLocalLease(db, current.projectId);
            const touched = try codes.touched(db, "UPDATE tasks SET holder_id = NULL, checked_out_at = NULL, updated_at = ? WHERE id = ? AND holder_id = ? RETURNING id", &.{ .{ .int = now }, .{ .text = current.id }, .{ .text = member_id } });
            if (touched == 0) return .{ .held = current.holderId orelse "" };
        },
        .move => |move| {
            if (current.holderId) |holder| {
                if (!std.mem.eql(u8, holder, member_id)) return .{ .held = holder };
            }
            if (move.to == .in_progress or (!keepsCheckout(move.to) and (current.holderId != null or current.checkedOutAt != null))) {
                try requireLocalLease(db, current.projectId);
            }
            if (move.to == .in_progress) {
                if (try checkoutLocked(db, arena, current, member_id, now)) |refusal| return refusal;
            } else if (move.to == .done) {
                const open = try openNumbers(db, arena, "SELECT number FROM tasks WHERE parent_id = ? AND " ++ open_status ++ " ORDER BY number", current.id);
                if (open.len != 0) return .{ .children_open = open };
            }
            try applyMove(db, arena, current, move, now);
        },
    }
    return .{ .task = (try oneTask(db, arena, current.id)) orelse return error.CorruptRow };
}

pub fn editHash(arena: Allocator, row: TaskView) Error![64]u8 {
    const estimate: ?f64 = if (row.estimateMinutes) |minutes| @floatFromInt(minutes) else null;
    const bytes = try std.json.Stringify.valueAlloc(arena, .{ row.id, row.title, row.description, estimate, row.assigneeId }, .{});
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "board edit hashes stringify persisted minutes as JavaScript numbers" {
    const cases = [_]struct { ?i64, []const u8 }{
        .{ null, "e4e9ea53ab3e6714ff121af7411203c292603eeea3586bf6b5c297c34fe0bfc7" },
        .{ 0, "dd06d5fc13303814d9c58aaf65d19f9e8f4fe3320b371c9e60a2e6740d808cf0" },
        .{ 20, "a71417484068add2f0a67d8d39a751be5fef378c6bd96eba0faa9b730a3f5a8c" },
        .{ 525600, "64168341a1594c47e60e7541601acd922e3fed4d422a8fb99a624092226ec30d" },
        .{ 9007199254740993, "2aaa70d229b4a366940fcd2de1ebe8e3291649226747ea1dd41f0aed5a97e150" },
        .{ std.math.maxInt(i64), "74a939ffcf482422a854728e2630e99bec829b3f62fed265dcda2b5e02fdb46c" },
        .{ std.math.minInt(i64), "5d75b16e13b82059657de82523520c9d3cb78f1f2d733bb3cba8b82b880b3d41" },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var row: TaskView = undefined;
    row.id = "task_seed";
    row.title = "title";
    row.description = "description";
    row.assigneeId = null;
    for (cases) |case| {
        row.estimateMinutes = case[0];
        try std.testing.expectEqualStrings(case[1], &(try editHash(arena.allocator(), row)));
    }
}

pub const NewTask = struct {
    id: []const u8,
    projectId: []const u8,
    parentId: ?[]const u8,
    title: []const u8,
    description: []const u8,
    status: []const u8,
    assigneeId: ?[]const u8,
    estimateMinutes: ?i64,
    createdBy: []const u8,
    now: i64,
};

pub fn createTask(db: sqlite.Db, arena: Allocator, input: NewTask) Error!TaskView {
    const project = try orgs.projectById(db, arena, input.projectId) orelse return error.NotFound;
    if (input.parentId) |parent_id| {
        const parent = try oneTask(db, arena, parent_id) orelse return error.Invalid;
        if (!std.mem.eql(u8, parent.projectId, input.projectId)) return error.Invalid;
    }
    try codes.execute(db,
        \\INSERT INTO tasks (id, org_id, project_id, number, parent_id, title, description, status, rank, assignee_id, estimate_minutes, created_by, created_at, updated_at)
        \\VALUES (?, ?, ?, (SELECT COALESCE(MAX(number), 0) + 1 FROM tasks WHERE org_id = ?), ?, ?, ?, ?,
        \\(SELECT COALESCE(MAX(rank), 0) + 1 FROM tasks WHERE project_id = ? AND status = ?), ?, ?, ?, ?, ?)
    , &.{
        .{ .text = input.id },           .{ .text = project.orgId }, .{ .text = input.projectId },      .{ .text = project.orgId },
        codes.Param.opt(input.parentId), .{ .text = input.title },   .{ .text = input.description },    .{ .text = input.status },
        .{ .text = input.projectId },    .{ .text = input.status },  codes.Param.opt(input.assigneeId), if (input.estimateMinutes) |n| .{ .int = n } else .none,
        .{ .text = input.createdBy },    .{ .int = input.now },      .{ .int = input.now },
    });
    return (try oneTask(db, arena, input.id)) orelse error.CorruptRow;
}

pub const Patch = struct {
    title: ?[]const u8,
    description: ?[]const u8,
    estimateMinutes: orgs.Opt(i64),
    assigneeId: orgs.Opt([]const u8),
};

pub fn updateTask(db: sqlite.Db, arena: Allocator, id: []const u8, patch: Patch, now: i64) Error!?TaskView {
    const current = try oneTask(db, arena, id) orelse return null;
    const estimate = switch (patch.estimateMinutes) {
        .unset => current.estimateMinutes,
        .clear => null,
        .set => |n| n,
    };
    const assignee = switch (patch.assigneeId) {
        .unset => current.assigneeId,
        .clear => null,
        .set => |value| value,
    };
    try codes.execute(db,
        \\UPDATE tasks SET title = ?, description = ?, estimate_minutes = ?, assignee_id = ?, updated_at = ? WHERE id = ?
    , &.{
        .{ .text = patch.title orelse current.title }, .{ .text = patch.description orelse current.description },
        if (estimate) |n| .{ .int = n } else .none,    codes.Param.opt(assignee),
        .{ .int = now },                               .{ .text = id },
    });
    return try oneTask(db, arena, id);
}

pub fn addComment(db: sqlite.Db, arena: Allocator, io: std.Io, task_id: []const u8, author_id: []const u8, body: []const u8, now: i64) Error!CommentView {
    const id = ids.uuidV7(io);
    try codes.execute(db, "INSERT INTO comments (id, task_id, author_id, body, created_at) VALUES (?, ?, ?, ?, ?)", &.{ .{ .text = &id }, .{ .text = task_id }, .{ .text = author_id }, .{ .text = body }, .{ .int = now } });
    const stmt = try codes.prepared(db, "SELECT id, task_id, author_id, body, created_at FROM comments WHERE id = ?", &.{.{ .text = &id }});
    defer stmt.finalize();
    if (!try stmt.step()) return error.CorruptRow;
    return try readComment(stmt, db, arena);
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

pub const DependencyChange = enum { different_project, cycle, ok };

pub fn changeDependency(db: sqlite.Db, source: TaskView, other: TaskView, add: bool) Error!DependencyChange {
    if (!std.mem.eql(u8, source.projectId, other.projectId)) return .different_project;

    const params: []const codes.Param = &.{ .{ .text = source.id }, .{ .text = other.id } };
    if (add) {
        const reach = try codes.prepared(db,
            \\WITH RECURSIVE reach(id) AS (
            \\    SELECT ?2 UNION SELECT d.depends_on FROM task_deps d JOIN reach r ON d.task_id = r.id
            \\) SELECT 1 FROM reach WHERE id = ?1
        , params);
        defer reach.finalize();
        if (try reach.step()) return .cycle;
        try codes.execute(db, "INSERT OR IGNORE INTO task_deps (task_id, depends_on) VALUES (?, ?)", params);
    } else {
        try codes.execute(db, "DELETE FROM task_deps WHERE task_id = ? AND depends_on = ?", params);
    }
    return .ok;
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
    return .{ .task = main, .editHash = try editHash(arena, main), .deps = deps, .subtasks = subtasks, .comments = comments.items };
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

pub fn canAssign(db: sqlite.Db, arena: Allocator, project_id: []const u8, member_id: []const u8) Error!bool {
    const project = try orgs.projectById(db, arena, project_id) orelse return false;
    const member = try orgs.memberById(db, arena, member_id) orelse return false;
    return writerForProject(db, arena, project, member);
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
