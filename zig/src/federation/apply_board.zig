const std = @import("std");
const codes = @import("../auth/codes.zig");
const chat = @import("../chat/repo.zig");
const board = @import("../board/repo.zig");
const sqlite = @import("../db/sqlite.zig");
const client = @import("client.zig");
const feed_capture = @import("feed_capture.zig");

const Table = feed_capture.Table;
const Value = std.json.Value;

pub const Context = struct {
    arena: std.mem.Allocator,
    peer_id: []const u8,
    instance_id: []const u8,
    chat: ?*ChatChanges = null,
    tasks: ?*TaskChanges = null,
};

pub const TaskChanges = struct {
    arena: std.mem.Allocator,
    items: std.ArrayList(TaskChange) = .empty,
    seen: std.StringHashMapUnmanaged(std.EnumSet(TaskChangeKind)) = .empty,
};

const TaskChangeKind = enum { created, updated, commented };

pub const TaskChange = struct {
    project_id: []const u8,
    task_id: []const u8,
    kind: []const u8,
};

pub const ChatChange = struct {
    project_id: []const u8,
    channel_id: []const u8,
    message_id: ?[]const u8,
    thread_root_id: ?[]const u8,
    deleted: bool,
};

pub const ChatChanges = struct {
    arena: std.mem.Allocator,
    items: std.ArrayList(ChatChange) = .empty,
};

pub const Outcome = enum { applied, stale, rejected, missing };

pub fn tableOf(raw: []const u8) ?Table {
    const table = std.meta.stringToEnum(Table, raw) orelse return null;
    return switch (table) {
        .orgs, .members, .projects, .grants, .tasks, .task_deps, .comments, .channels, .messages => table,
        .notes => null,
    };
}

const Key = struct {
    first: []const u8,
    second: ?[]const u8,

    fn parse(comptime table: Table, raw: []const u8) ?Key {
        var parts = std.mem.splitScalar(u8, raw, ':');
        const first = parts.first();
        if (!(if (table == .channels or table == .messages) validChatId(first) else validId(first))) return null;
        const second = parts.next();
        if (table == .task_deps) {
            if (!validId(second orelse return null) or eq(first, second.?)) return null;
        } else if (second != null) return null;
        if (parts.next() != null) return null;
        return .{ .first = first, .second = second };
    }

    fn params(key: Key) [2]codes.Param {
        return .{ .{ .text = key.first }, codes.Param.opt(key.second) };
    }
};

pub fn apply(db: sqlite.Db, context: Context, change: client.Change) !Outcome {
    if (!db.inTransaction()) return error.FederationApplyRequiresTransaction;
    if (!eq(change.origin, context.peer_id) or eq(context.instance_id, context.peer_id) or
        !validId(change.projectId)) return .rejected;
    const table = tableOf(change.table) orelse return .rejected;
    return switch (table) {
        inline .orgs, .members, .projects, .grants, .tasks, .task_deps, .comments, .channels, .messages => |tag| applyRow(tag, db, context, change),
        else => unreachable,
    };
}

fn supportsDelete(comptime table: Table) bool {
    return table == .grants or table == .task_deps or table == .comments or table == .channels or table == .messages;
}

fn applyRow(comptime table: Table, db: sqlite.Db, context: Context, change: client.Change) !Outcome {
    const key = Key.parse(table, change.rowId) orelse return .rejected;
    const row = switch (change.op) {
        .put => Row.parse(table, key, change.data) orelse return .rejected,
        .del => blk: {
            if (!supportsDelete(table) or change.data != null) return .rejected;
            break :blk Row{ .data = .{} };
        },
    };
    if (!fitsLabel(table, change, key, row)) return .rejected;

    const key_params = key.params();
    const bind_key = key_params[0..if (table == .task_deps) 2 else 1];
    const stored = try codes.prepared(db, comptime storedQuery(table), bind_key);
    defer stored.finalize();
    const exists = try stored.step();
    const board_write = table == .tasks or table == .comments;
    const local_write = (board_write or table == .members or table == .messages) and try codes.exists(
        db,
        "SELECT 1 FROM projects WHERE id = ? AND home_instance IS NULL",
        &.{.{ .text = change.projectId }},
    );
    if (exists) {
        const origin = try stored.text(1);
        const from_local = matches(origin, context.instance_id);
        const origin_allowed = matches(origin, context.peer_id) or (local_write and from_local) or
            (board_write and (local_write or from_local));
        if (!origin_allowed or
            !try fitsStored(table, stored, change, row)) return .rejected;
        if (try stored.text(0)) |hlc| {
            if (!later(change.hlc, hlc)) {
                if (table == .tasks and from_local and !local_write) {
                    const outcome = try applyHomeTaskState(db, context, change, row);
                    if (outcome == .applied) try recordTask(context, change.projectId, change.rowId, .updated);
                    return outcome;
                }
                return .stale;
            }
        }
    }
    const tombstone_params = [_]codes.Param{
        .{ .text = context.peer_id }, .{ .text = change.projectId }, .{ .text = @tagName(table) }, .{ .text = change.rowId },
    };
    if (supportsDelete(table)) {
        if (board_write and try codes.exists(
            db,
            "SELECT 1 FROM fed_tombstones WHERE table_name = ? AND row_id = ? AND hlc >= ?",
            &.{ tombstone_params[2], tombstone_params[3], .{ .text = change.hlc } },
        )) return .stale;
        if (board_write and local_write and try codes.exists(
            db,
            "SELECT 1 FROM fed_copy_tombstones WHERE project_id = ? AND table_name = ? AND row_id = ? AND hlc >= ? AND peer_id IN (SELECT id FROM peers)",
            &.{ tombstone_params[1], tombstone_params[2], tombstone_params[3], .{ .text = change.hlc } },
        )) return .stale;
        const tombstone = try codes.prepared(db, "SELECT hlc FROM fed_copy_tombstones WHERE peer_id = ? AND project_id = ? AND table_name = ? AND row_id = ?", &tombstone_params);
        defer tombstone.finalize();
        if (try tombstone.step()) {
            const hlc = (try tombstone.text(0)) orelse return error.InvalidFederationTombstone;
            if (!later(change.hlc, hlc)) return .stale;
        }
    }
    if (try codes.exists(db, "SELECT 1 FROM fed_dirty WHERE table_name = ? AND row_id = ?", tombstone_params[2..])) return .rejected;
    const dependency = if (table == .messages and local_write)
        try incomingChatWrite(db, context, change, row, stored, exists)
    else if (board_write and local_write)
        try incomingBoardWrite(table, db, context, change, row, stored, exists)
    else
        try dependencies(table, db, context, change, key, row);
    if (dependency) |outcome| return outcome;

    if (change.op == .put) {
        const outcome = try put(table, db, context, change, row, stored, exists, local_write);
        if (outcome == .applied) {
            if (table == .tasks) {
                if (!local_write) try recordHomeTaskStamp(db, change);
                try recordTask(context, change.projectId, change.rowId, if (exists) .updated else .created);
            }
            if (table == .comments) try recordTask(context, change.projectId, row.string("task_id").?, .commented);
            try recordChat(table, context, change, row, stored);
        }
        return outcome;
    } else {
        if (exists) {
            try recordChat(table, context, change, row, stored);
            if (table == .comments) try recordTask(context, change.projectId, (try stored.text(2)) orelse return error.CorruptRow, .commented);
            try codes.execute(db, comptime "DELETE FROM " ++ @tagName(table) ++ " WHERE " ++ feed_capture.predicate(table), bind_key);
        }
        try codes.execute(db, "INSERT OR REPLACE INTO fed_copy_tombstones (peer_id, project_id, table_name, row_id, hlc) VALUES (?, ?, ?, ?, ?)", &(tombstone_params ++ [_]codes.Param{.{ .text = change.hlc }}));
    }
    return .applied;
}

fn recordTask(context: Context, project_id: []const u8, task_id: []const u8, kind: TaskChangeKind) !void {
    const tasks = context.tasks orelse return;
    const seen = try tasks.seen.getOrPut(tasks.arena, task_id);
    if (!seen.found_existing) {
        seen.key_ptr.* = try tasks.arena.dupe(u8, task_id);
        seen.value_ptr.* = .{};
    }
    if (seen.value_ptr.contains(kind)) return;
    seen.value_ptr.insert(kind);
    try tasks.items.append(tasks.arena, .{
        .project_id = try tasks.arena.dupe(u8, project_id),
        .task_id = seen.key_ptr.*,
        .kind = @tagName(kind),
    });
}

fn recordChat(comptime table: Table, context: Context, change: client.Change, row: Row, stored: sqlite.Stmt) !void {
    if (table != .channels and table != .messages) return;
    const changes = context.chat orelse return;
    const channel_id = if (table == .channels)
        change.rowId
    else if (change.op == .put)
        row.string("channel_id").?
    else
        (try stored.text(2)) orelse return error.CorruptRow;
    const thread = if (table != .messages) null else if (change.op == .put) row.string("thread_root_id") else try stored.text(3);
    try changes.items.append(changes.arena, .{
        .project_id = try changes.arena.dupe(u8, change.projectId),
        .channel_id = try changes.arena.dupe(u8, channel_id),
        .message_id = if (table == .messages) try changes.arena.dupe(u8, change.rowId) else null,
        .thread_root_id = if (thread) |id| try changes.arena.dupe(u8, id) else null,
        .deleted = change.op == .del,
    });
}

fn storedQuery(comptime table: Table) []const u8 {
    const scope = switch (table) {
        .orgs => ", home_instance",
        .members => ", org_id, kind, user_id, agent_id",
        .projects => ", org_id, home_instance",
        .grants => ", org_id, project_id",
        .tasks => ", org_id, project_id, parent_id, created_by, holder_id, checked_out_at, status, rank, assignee_id",
        .task_deps => "",
        .comments => ", task_id, (SELECT project_id FROM tasks WHERE id = comments.task_id), author_id",
        .channels => ", org_id, kind, project_id",
        .messages => ", channel_id, thread_root_id, (SELECT project_id FROM channels WHERE id = messages.channel_id), author_id",
        else => unreachable,
    };
    return "SELECT hlc, origin_instance" ++ scope ++ " FROM " ++ @tagName(table) ++ " WHERE " ++ feed_capture.predicate(table);
}

fn fitsLabel(comptime table: Table, change: client.Change, key: Key, row: Row) bool {
    return switch (table) {
        .projects => eq(key.first, change.projectId),
        .tasks, .grants, .channels => change.op == .del or eq(row.string("project_id").?, change.projectId),
        else => true,
    };
}

fn fitsStored(comptime table: Table, stmt: sqlite.Stmt, change: client.Change, row: Row) !bool {
    return switch (table) {
        .orgs => same(try stmt.text(2), row.string("home_instance")),
        .members => blk: {
            if (!same(try stmt.text(2), row.string("org_id")) or !same(try stmt.text(3), row.string("kind"))) break :blk false;
            const identity = try stmt.text(if (eq(row.string("kind").?, "human")) 4 else 5);
            break :blk placeholder(identity, row.string("id").?);
        },
        .projects => same(try stmt.text(2), row.string("org_id")) and same(try stmt.text(3), row.string("home_instance")),
        .grants => matches(try stmt.text(3), change.projectId) and
            (change.op == .del or same(try stmt.text(2), row.string("org_id"))),
        .tasks => same(try stmt.text(2), row.string("org_id")) and matches(try stmt.text(3), change.projectId) and
            same(try stmt.text(4), row.string("parent_id")) and same(try stmt.text(5), row.string("created_by")),
        .task_deps => true,
        .comments => matches(try stmt.text(3), change.projectId) and
            (change.op == .del or (same(try stmt.text(2), row.string("task_id")) and same(try stmt.text(4), row.string("author_id")))),
        .channels => matches(try stmt.text(3), "project") and matches(try stmt.text(4), change.projectId) and
            (change.op == .del or same(try stmt.text(2), row.string("org_id"))),
        .messages => matches(try stmt.text(4), change.projectId) and
            (change.op == .del or (same(try stmt.text(2), row.string("channel_id")) and same(try stmt.text(3), row.string("thread_root_id")))),
        else => unreachable,
    };
}

fn dependencies(comptime table: Table, db: sqlite.Db, context: Context, change: client.Change, key: Key, row: Row) !?Outcome {
    var result: ?Outcome = if (table == .projects) null else try projectDependency(table, db, context, change, row);
    if (result == .rejected) return .rejected;
    switch (table) {
        .orgs => {
            if (try codes.exists(
                db,
                "SELECT 1 FROM grants g JOIN projects p ON p.id = g.project_id WHERE g.org_id = ? AND p.home_instance IS NULL",
                &.{.{ .text = key.first }},
            )) return .rejected;
        },
        .projects => {
            if (!matches(row.string("home_instance"), context.peer_id)) return .rejected;
            return orgDependency(db, context, row.string("org_id").?, true);
        },
        .members => {},
        .grants => {
            if (change.op == .put) return merge(result, try orgDependency(db, context, row.string("org_id").?, false));
        },
        .tasks => {
            if (row.string("parent_id")) |parent| {
                if (eq(parent, key.first)) return .rejected;
                result = merge(result, try taskDependency(db, context, change.projectId, parent));
            }
            if (row.string("assignee_id")) |id| result = merge(result, try memberDependency(db, context, id, change.projectId));
            if (row.string("holder_id")) |id| result = merge(result, try memberDependency(db, context, id, change.projectId));
        },
        .task_deps => {
            result = merge(result, try taskDependency(db, context, change.projectId, key.first));
            result = merge(result, try taskDependency(db, context, change.projectId, key.second.?));
        },
        .comments => {
            if (change.op == .put) {
                result = merge(result, try taskDependency(db, context, change.projectId, row.string("task_id").?));
                if (row.string("author_id")) |id| result = merge(result, try memberDependency(db, context, id, change.projectId));
            }
        },
        .channels => {},
        .messages => {
            if (change.op == .put) {
                if (result) |pending| return pending;
                const channel_id = row.string("channel_id").?;
                if (try channelDependency(db, context, change, channel_id)) |pending| return pending;
                if (row.string("thread_root_id")) |root| {
                    if (eq(root, key.first)) return .rejected;
                    if (try rootDependency(db, context, change, channel_id, root, false)) |pending| return pending;
                }
                if (row.string("author_id")) |author| return memberDependency(db, context, author, change.projectId);
            }
        },
        else => unreachable,
    }
    return result;
}

fn projectDependency(comptime table: Table, db: sqlite.Db, context: Context, change: client.Change, row: Row) !?Outcome {
    const stmt = try codes.prepared(db, "SELECT home_instance, origin_instance, org_id FROM projects WHERE id = ?", &.{.{ .text = change.projectId }});
    defer stmt.finalize();
    if (!try stmt.step()) return switch (table) {
        .members => orgDependency(db, context, row.string("org_id").?, false),
        .orgs => null,
        else => .missing,
    };
    if (table == .members and stmt.isNull(0)) {
        const allowed = try codes.exists(
            db,
            "SELECT 1 FROM grants g JOIN orgs o ON o.id = g.org_id " ++
                "WHERE g.project_id = ? AND g.org_id = ? AND g.permission = 'write' AND o.home_instance = ?",
            &.{ .{ .text = change.projectId }, .{ .text = row.string("org_id").? }, .{ .text = context.peer_id } },
        );
        return if (allowed) null else .rejected;
    }
    if (!matches(try stmt.text(0), context.peer_id) or !matches(try stmt.text(1), context.peer_id)) return .rejected;
    if (table == .members) return orgDependency(db, context, row.string("org_id").?, false);
    if ((table == .tasks or table == .channels) and change.op == .put and
        !same(try stmt.text(2), row.string("org_id"))) return .rejected;
    return null;
}

fn merge(left: ?Outcome, right: ?Outcome) ?Outcome {
    if (left == .rejected or right == .rejected) return .rejected;
    return left orelse right;
}

fn orgDependency(db: sqlite.Db, context: Context, id: []const u8, require_home_peer: bool) !?Outcome {
    const stmt = try codes.prepared(db,
        \\SELECT home_instance, origin_instance,
        \\  EXISTS(SELECT 1 FROM grants g JOIN projects p ON p.id = g.project_id WHERE g.org_id = orgs.id AND p.home_instance IS NULL)
        \\FROM orgs WHERE id = ?
    , &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) return .missing;
    const home = (try stmt.text(0)) orelse return .rejected;
    if (!matches(try stmt.text(1), context.peer_id) or stmt.int(2) != 0) return .rejected;
    return if (require_home_peer and !eq(home, context.peer_id)) .rejected else null;
}

fn taskDependency(db: sqlite.Db, context: Context, project_id: []const u8, id: []const u8) !?Outcome {
    const stmt = try codes.prepared(db, "SELECT project_id, origin_instance FROM tasks WHERE id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) return .missing;
    const origin = try stmt.text(1);
    if (!matches(try stmt.text(0), project_id) or
        (!matches(origin, context.peer_id) and !matches(origin, context.instance_id))) return .rejected;
    return null;
}

fn homeBoardGrant(db: sqlite.Db, context: Context, project_id: []const u8) !bool {
    return codes.exists(db,
        \\SELECT 1 FROM grants g JOIN orgs o ON o.id = g.org_id
        \\WHERE g.project_id = ? AND o.home_instance = ? AND g.permission = 'write'
    , &.{ .{ .text = project_id }, .{ .text = context.peer_id } });
}

fn boardAuthor(db: sqlite.Db, context: Context, project_id: []const u8, author: ?[]const u8) !?Outcome {
    const id = author orelse return .rejected;
    const stmt = try codes.prepared(db,
        \\SELECT m.origin_instance, CASE m.kind WHEN 'human' THEN m.user_id ELSE m.agent_id END,
        \\       o.home_instance, m.role, g.permission
        \\FROM members m JOIN orgs o ON o.id = m.org_id
        \\LEFT JOIN grants g ON g.org_id = o.id AND g.project_id = ? WHERE m.id = ?
    , &.{ .{ .text = project_id }, .{ .text = id } });
    defer stmt.finalize();
    if (!try stmt.step()) return .missing;
    const origin = try stmt.text(0);
    return if ((matches(origin, context.peer_id) or matches(origin, context.instance_id)) and
        placeholder(try stmt.text(1), id) and matches(try stmt.text(2), context.peer_id) and
        !matches(try stmt.text(3), "viewer") and matches(try stmt.text(4), "write")) null else .rejected;
}

fn incomingBoardWrite(comptime table: Table, db: sqlite.Db, context: Context, change: client.Change, row: Row, stored: sqlite.Stmt, exists: bool) !?Outcome {
    if (!try homeBoardGrant(db, context, change.projectId)) return .rejected;
    if (table == .comments) {
        const author = if (change.op == .put) row.string("author_id") else if (exists) try stored.text(4) else return .rejected;
        const author_state = try boardAuthor(db, context, change.projectId, author);
        if (change.op == .del) return author_state;
        const parent = try homeTaskDependency(db, change.projectId, row.string("task_id").?);
        return merge(author_state, parent);
    }

    if (!try codes.exists(db, "SELECT 1 FROM projects WHERE id = ? AND org_id = ?", &.{
        .{ .text = change.projectId }, .{ .text = row.string("org_id").? },
    })) return .rejected;
    var pending = if (exists) null else try boardAuthor(db, context, change.projectId, row.string("created_by"));
    if (row.string("parent_id")) |id| {
        if (eq(id, change.rowId)) return .rejected;
        pending = merge(pending, try homeTaskDependency(db, change.projectId, id));
    }
    if (row.string("assignee_id")) |id| {
        if (!exists or !matches(try stored.text(10), id)) {
            if (!try codes.exists(db, "SELECT 1 FROM members WHERE id = ?", &.{.{ .text = id }})) {
                pending = merge(pending, .missing);
            } else if (!try board.canAssign(db, context.arena, change.projectId, id)) {
                return .rejected;
            }
        }
    }
    return pending;
}

fn homeTaskDependency(db: sqlite.Db, project_id: []const u8, id: []const u8) !?Outcome {
    const stmt = try codes.prepared(db, "SELECT project_id FROM tasks WHERE id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) return .missing;
    return if (matches(try stmt.text(0), project_id)) null else .rejected;
}

fn recordHomeTaskStamp(db: sqlite.Db, change: client.Change) !void {
    try codes.execute(db,
        \\INSERT INTO fed_copy_task_state (task_id, home_hlc) VALUES (?, ?)
        \\ON CONFLICT (task_id) DO UPDATE SET home_hlc = excluded.home_hlc
        \\WHERE excluded.home_hlc > fed_copy_task_state.home_hlc
    , &.{ .{ .text = change.rowId }, .{ .text = change.hlc } });
}

fn applyHomeTaskState(db: sqlite.Db, context: Context, change: client.Change, row: Row) !Outcome {
    if (try projectDependency(.tasks, db, context, change, row)) |outcome| return outcome;
    if (try codes.exists(db, "SELECT 1 FROM fed_copy_task_state WHERE task_id = ? AND home_hlc >= ?", &.{
        .{ .text = change.rowId }, .{ .text = change.hlc },
    })) return .stale;
    const holder = row.string("holder_id");
    if (holder) |id| {
        if (try memberDependency(db, context, id, change.projectId)) |outcome| return outcome;
    }
    const checked_out = row.cell("checked_out_at");
    const update = try codes.prepared(db, "UPDATE tasks SET holder_id = ?, checked_out_at = ?, status = ?, rank = ? WHERE id = ?5", &.{
        codes.Param.opt(holder),
        if (checked_out == .integer) .{ .int = checked_out.integer } else .none,
        .{ .text = row.string("status").? },
    });
    defer update.finalize();
    const rank = row.cell("rank");
    try update.bindReal(4, if (rank == .integer) @floatFromInt(rank.integer) else rank.float);
    try update.bindText(5, change.rowId);
    _ = try update.step();
    try recordHomeTaskStamp(db, change);
    return .applied;
}

fn missingParent(db: sqlite.Db, context: Context, change: client.Change, table: []const u8, id: []const u8) !Outcome {
    const obsolete = try codes.exists(
        db,
        "SELECT 1 FROM fed_copy_tombstones WHERE peer_id = ? AND project_id = ? AND table_name = ? AND row_id = ? AND hlc >= ?",
        &.{ .{ .text = context.peer_id }, .{ .text = change.projectId }, .{ .text = table }, .{ .text = id }, .{ .text = change.hlc } },
    );
    return if (obsolete) .stale else .missing;
}

fn channelDependency(db: sqlite.Db, context: Context, change: client.Change, id: []const u8) !?Outcome {
    const stmt = try codes.prepared(db, "SELECT project_id, origin_instance, kind FROM channels WHERE id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) return try missingParent(db, context, change, "channels", id);
    if (!matches(try stmt.text(0), change.projectId) or !matches(try stmt.text(1), context.peer_id) or !matches(try stmt.text(2), "project"))
        return .rejected;
    return null;
}

fn incomingChatWrite(db: sqlite.Db, context: Context, change: client.Change, row: Row, stored: sqlite.Stmt, exists: bool) !?Outcome {
    const grant_query =
        "SELECT 1 FROM grants g JOIN orgs o ON o.id = g.org_id " ++
        "WHERE g.project_id = ? AND o.home_instance = ? AND g.permission = 'write'";
    const grant_params = [_]codes.Param{ .{ .text = change.projectId }, .{ .text = context.peer_id } };
    if (change.op == .del and !exists) {
        return if (try codes.exists(db, grant_query, &grant_params)) null else .rejected;
    }
    const root_state = if (change.op == .put) try incomingChatParent(db, context, change, row) else null;
    if (root_state == .rejected or root_state == .stale) return root_state;
    const author = if (change.op == .put) row.string("author_id") else try stored.text(5);
    if (author == null or (exists and !same(try stored.text(5), author))) return .rejected;
    const member = try codes.prepared(db,
        \\SELECT m.origin_instance, CASE WHEN m.kind = 'human' THEN m.user_id ELSE m.agent_id END, EXISTS (
        \\  SELECT 1 FROM grants g JOIN orgs o ON o.id = g.org_id
        \\  WHERE g.project_id = ?1 AND o.home_instance = ?2 AND g.org_id = m.org_id AND g.permission = 'write'
        \\) FROM members m WHERE m.id = ?3
    , &(grant_params ++ [_]codes.Param{.{ .text = author.? }}));
    defer member.finalize();
    if (!try member.step()) return if (try codes.exists(db, grant_query, &grant_params)) .missing else .rejected;
    const origin = try member.text(0);
    if ((!matches(origin, context.peer_id) and !matches(origin, context.instance_id)) or
        !placeholder(try member.text(1), author.?) or member.int(2) == 0) return .rejected;
    if (change.op == .del) return if (stored.isNull(3)) .rejected else null;
    return root_state;
}

fn incomingChatParent(db: sqlite.Db, context: Context, change: client.Change, row: Row) !?Outcome {
    const channel_id = row.string("channel_id").?;
    if (!try codes.exists(db,
        \\SELECT 1 FROM channels c JOIN projects p ON p.id = c.project_id AND p.org_id = c.org_id
        \\WHERE c.id = ? AND c.project_id = ? AND c.kind = 'project'
        \\  AND (c.origin_instance IS NULL OR c.origin_instance = ?)
    , &.{ .{ .text = channel_id }, .{ .text = change.projectId }, .{ .text = context.instance_id } })) return .rejected;
    if (row.string("thread_root_id")) |id| {
        if (eq(id, change.rowId)) return .rejected;
        return rootDependency(db, context, change, channel_id, id, true);
    }
    return null;
}

fn rootDependency(db: sqlite.Db, context: Context, change: client.Change, channel_id: []const u8, id: []const u8, local_chat: bool) !?Outcome {
    const stmt = try codes.prepared(db, "SELECT channel_id, origin_instance, thread_root_id FROM messages WHERE id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) {
        if (local_chat and try codes.exists(
            db,
            "SELECT 1 FROM fed_tombstones WHERE table_name = 'messages' AND row_id = ? AND origin_instance = ? AND hlc >= ?",
            &.{ .{ .text = id }, .{ .text = context.instance_id }, .{ .text = change.hlc } },
        )) return .stale;
        return try missingParent(db, context, change, "messages", id);
    }
    if (!matches(try stmt.text(0), channel_id) or !stmt.isNull(2) or
        (!local_chat and !matches(try stmt.text(1), context.peer_id))) return .rejected;
    return null;
}

fn memberDependency(db: sqlite.Db, context: Context, id: []const u8, recipient_project: ?[]const u8) !?Outcome {
    const stmt = try codes.prepared(
        db,
        "SELECT m.origin_instance, o.origin_instance, o.home_instance, CASE WHEN m.kind = 'human' THEN m.user_id ELSE m.agent_id END, " ++
            "g.id, g.origin_instance FROM members m JOIN orgs o ON o.id = m.org_id " ++
            "LEFT JOIN grants g ON g.org_id = o.id AND g.project_id = ? WHERE m.id = ?",
        &.{ codes.Param.opt(recipient_project), .{ .text = id } },
    );
    defer stmt.finalize();
    if (!try stmt.step()) return .missing;
    const home = (try stmt.text(2)) orelse return .rejected;
    const identity = (try stmt.text(3)) orelse return .rejected;
    const origin = try stmt.text(0);
    if (!matches(try stmt.text(1), context.peer_id)) return .rejected;
    if (matches(origin, context.peer_id) and placeholder(identity, id)) return null;
    if (recipient_project == null or !eq(home, context.instance_id) or (origin != null and !matches(origin, context.instance_id)) or
        identity.len == 0 or std.mem.startsWith(u8, identity, "remote:")) return .rejected;
    if (stmt.isNull(4)) return .missing;
    return if (matches(try stmt.text(5), context.peer_id)) null else .rejected;
}

fn put(comptime table: Table, db: sqlite.Db, context: Context, change: client.Change, row: Row, stored: sqlite.Stmt, exists: bool, local_write: bool) !Outcome {
    const slug = if (table == .orgs) (try availableSlug(db, context.arena, row)) orelse return .rejected else "";
    const number = if (table == .tasks) (try taskNumber(db, row, exists)) orelse return .rejected else 0;
    const identity = if (table == .members) try std.fmt.allocPrint(context.arena, "remote:{s}", .{change.rowId}) else "";
    if (try uniqueCollision(table, db, row, identity)) return .rejected;
    const read_marks: []const ReadMark = if (table == .channels and !exists)
        (try replaceLocalEmptyChannel(db, context, change, row)) orelse return .rejected
    else
        &.{};

    const stmt = try db.prepare(comptime putQuery(table));
    defer stmt.finalize();
    const columns = comptime feed_capture.columns(table);
    for (columns, 1..) |column, i| {
        var value = row.cell(column);
        if (table == .orgs and eq(column, "slug")) value = .{ .string = slug };
        if (table == .tasks and eq(column, "number")) value = .{ .integer = number };
        if (table == .tasks and local_write) {
            if (eq(column, "holder_id")) value = if (exists) textValue(try stored.text(6)) else .null;
            if (eq(column, "checked_out_at")) value = if (exists and !stored.isNull(7)) .{ .integer = stored.int(7) } else .null;
            if (exists and eq(column, "status")) value = textValue(try stored.text(8));
            if (exists and eq(column, "rank")) value = .{ .float = stored.real(9) };
        }
        const index: c_int = @intCast(i);
        switch (value) {
            .null => try stmt.bindNull(index),
            .string => |text| try stmt.bindText(index, text),
            .integer => |n| try stmt.bindInt(index, n),
            .float => |n| try stmt.bindReal(index, n),
            else => unreachable,
        }
    }
    try stmt.bindText(columns.len + 1, change.hlc);
    try stmt.bindText(columns.len + 2, context.peer_id);
    if (table == .members) {
        const human = eq(row.string("kind").?, "human");
        const index: c_int = if (human) columns.len + 3 else columns.len + 4;
        try stmt.bindText(index, identity);
    }
    _ = try stmt.step();
    for (read_marks) |mark| try codes.execute(
        db,
        "INSERT INTO channel_members (channel_id, member_id, last_read_at) VALUES (?, ?, ?)",
        &.{ .{ .text = change.rowId }, .{ .text = mark.member_id }, .{ .int = mark.last_read_at } },
    );
    return .applied;
}

fn textValue(value: ?[]const u8) Value {
    return if (value) |s| .{ .string = s } else .null;
}

const ReadMark = struct { member_id: []const u8, last_read_at: i64 };

fn replaceLocalEmptyChannel(db: sqlite.Db, context: Context, change: client.Change, row: Row) !?[]const ReadMark {
    const old = try codes.prepared(db,
        \\SELECT c.id, c.org_id, c.origin_instance, EXISTS (SELECT 1 FROM messages m WHERE m.channel_id = c.id)
        \\FROM channels c WHERE c.project_id = ? AND c.kind = 'project'
    , &.{.{ .text = change.projectId }});
    defer old.finalize();
    if (!try old.step()) return &.{};
    const origin = try old.text(2);
    if (!same(try old.text(1), row.string("org_id")) or
        (origin != null and !matches(origin, context.instance_id)) or old.int(3) != 0) return null;
    const previous = (try old.text(0)) orelse return error.CorruptRow;
    const mark_rows = try codes.prepared(
        db,
        "SELECT member_id, last_read_at FROM channel_members WHERE channel_id = ?",
        &.{.{ .text = previous }},
    );
    defer mark_rows.finalize();
    var marks: std.ArrayList(ReadMark) = .empty;
    while (try mark_rows.step()) try marks.append(context.arena, .{
        .member_id = (try mark_rows.textAlloc(context.arena, 0)) orelse return error.CorruptRow,
        .last_read_at = mark_rows.int(1),
    });
    try codes.execute(db, "DELETE FROM channels WHERE id = ?", &.{.{ .text = previous }});
    return marks.items;
}

fn uniqueCollision(comptime table: Table, db: sqlite.Db, row: Row, identity: []const u8) !bool {
    const id = codes.Param.opt(row.string("id"));
    const org = codes.Param.opt(row.string("org_id"));
    return switch (table) {
        .members => codes.exists(
            db,
            "SELECT 1 FROM members WHERE org_id = ? AND id <> ? AND (handle = ? OR user_id = ?)",
            &.{ org, id, codes.Param.opt(row.string("handle")), codes.Param.opt(if (matches(row.string("kind"), "human")) identity else null) },
        ),
        .projects => codes.exists(db, "SELECT 1 FROM projects WHERE org_id = ? AND id <> ? AND key = ?", &.{ org, id, codes.Param.opt(row.string("key")) }),
        .grants => codes.exists(db, "SELECT 1 FROM grants WHERE org_id = ? AND id <> ? AND project_id = ?", &.{ org, id, codes.Param.opt(row.string("project_id")) }),
        else => false,
    };
}

fn putQuery(comptime table: Table) []const u8 {
    const columns = feed_capture.columns(table);
    var names: []const u8 = "";
    var values: []const u8 = "";
    var updates: []const u8 = "hlc = excluded.hlc, origin_instance = excluded.origin_instance";
    for (columns) |column| {
        names = names ++ column ++ ", ";
        values = values ++ "?, ";
        if (mutable(table, column)) updates = updates ++ ", " ++ column ++ " = excluded." ++ column;
    }
    const extra_names, const extra_values = switch (table) {
        .orgs => .{ ", created_at", ", 0" },
        .members => .{ ", created_at, user_id, agent_id, paused", ", 0, ?, ?, 1" },
        .grants => .{ ", granted_by", ", 'remote'" },
        else => .{ "", "" },
    };
    return "INSERT INTO " ++ @tagName(table) ++ " (" ++ names ++ "hlc, origin_instance" ++ extra_names ++ ") VALUES (" ++
        values ++ "?, ?" ++ extra_values ++ ") ON CONFLICT (" ++
        (if (table == .task_deps) "task_id, depends_on" else "id") ++ ") DO UPDATE SET " ++ updates;
}

fn mutable(comptime table: Table, column: []const u8) bool {
    if (eq(column, "id") or eq(column, "org_id") or eq(column, "home_instance") or eq(column, "project_id") or
        eq(column, "created_at")) return false;
    return switch (table) {
        .members => !eq(column, "kind"),
        .tasks => !eq(column, "parent_id") and !eq(column, "created_by") and !eq(column, "number"),
        .comments => !eq(column, "task_id") and !eq(column, "author_id"),
        .channels => !eq(column, "kind"),
        .messages => !eq(column, "channel_id") and !eq(column, "thread_root_id"),
        .task_deps => false,
        else => true,
    };
}

fn availableSlug(db: sqlite.Db, arena: std.mem.Allocator, row: Row) !?[]const u8 {
    const wire = row.string("slug").?;
    const id = row.string("id").?;
    const prefix = "peer-";
    const slug = if (wire.len >= prefix.len and std.ascii.eqlIgnoreCase(wire[0..prefix.len], prefix))
        try std.fmt.allocPrint(arena, "shared-{s}-{s}", .{ wire[prefix.len..], id })
    else
        wire;
    if (!try slugTaken(db, slug, id)) return slug;
    const fallback = try std.fmt.allocPrint(arena, "{s}-{s}", .{ slug, id });
    return if (try slugTaken(db, fallback, id)) null else fallback;
}

fn slugTaken(db: sqlite.Db, slug: []const u8, id: []const u8) !bool {
    return codes.exists(db, "SELECT 1 FROM orgs WHERE slug = ? AND id <> ?", &.{ .{ .text = slug }, .{ .text = id } });
}

fn taskNumber(db: sqlite.Db, row: Row, exists: bool) !?i64 {
    if (exists) {
        const stmt = try codes.prepared(db, "SELECT number FROM tasks WHERE id = ?", &.{.{ .text = row.string("id").? }});
        defer stmt.finalize();
        if (!try stmt.step()) return error.CorruptRow;
        return stmt.int(0);
    }
    const number = row.cell("number").integer;
    const org = codes.Param{ .text = row.string("org_id").? };
    if (!try codes.exists(db, "SELECT 1 FROM tasks WHERE org_id = ? AND number = ?", &.{ org, .{ .int = number } })) return number;
    const stmt = try codes.prepared(db, "SELECT COALESCE(MAX(number), 0) FROM tasks WHERE org_id = ?", &.{org});
    defer stmt.finalize();
    if (!try stmt.step()) return error.CorruptRow;
    if (stmt.int(0) >= 999_999_998) return null;
    return stmt.int(0) + 1;
}

const Row = struct {
    data: std.json.ObjectMap,

    fn parse(comptime table: Table, key: Key, value: ?Value) ?Row {
        const data = value orelse return null;
        if (data != .object) return null;
        const row: Row = .{ .data = data.object };
        for (feed_capture.columns(table)) |column| {
            if (!validCell(table, column, row.cell(column))) return null;
        }
        if (table == .task_deps) {
            if (!matches(row.string("task_id"), key.first) or !matches(row.string("depends_on"), key.second.?)) return null;
        } else if (!matches(row.string("id"), key.first)) return null;
        if (table == .members and eq(row.string("kind").?, "agent") and
            !eq(row.string("role").?, "member") and !eq(row.string("role").?, "viewer")) return null;
        return row;
    }

    fn cell(row: Row, column: []const u8) Value {
        return row.data.get(column) orelse .null;
    }

    fn string(row: Row, column: []const u8) ?[]const u8 {
        const value = row.cell(column);
        return if (value == .string) value.string else null;
    }
};

fn validCell(comptime table: Table, column: []const u8, value: Value) bool {
    const optional = oneOf(column, &.{ "parent_id", "assignee_id", "holder_id", "author_id", "checked_out_at", "estimate_minutes", "thread_root_id", "edited_at" });
    if (value == .null) return optional;
    if (eq(column, "rank")) return value == .integer or (value == .float and std.math.isFinite(value.float));
    if (eq(column, "number")) return value == .integer and value.integer >= 1 and value.integer <= 99_999_999;
    if (eq(column, "estimate_minutes")) return value == .integer and value.integer >= 0 and value.integer <= 9_007_199_254_740_991;
    if (std.mem.endsWith(u8, column, "_at")) {
        const minimum = if (table == .messages) 1 else 0;
        return value == .integer and value.integer >= minimum and value.integer <= 8_640_000_000_000_000;
    }
    if (value != .string) return false;
    const raw = value.string;
    if (table == .messages and eq(column, "body")) {
        chat.validateMessageBody(raw) catch return false;
        return true;
    }
    if ((table == .tasks and oneOf(column, &.{ "title", "description" })) or
        (table == .comments and eq(column, "body"))) return std.unicode.utf8ValidateSlice(raw);
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return false;
    if ((table == .messages or table == .channels) and oneOf(column, &.{ "id", "channel_id", "thread_root_id" })) return validChatId(raw);
    if (eq(column, "id") or std.mem.endsWith(u8, column, "_id") or oneOf(column, &.{ "depends_on", "home_instance" })) return validId(raw);
    if (eq(column, "kind")) return if (table == .channels) eq(raw, "project") else oneOf(raw, &.{ "human", "agent" });
    if (eq(column, "permission")) return oneOf(raw, &.{ "read", "write" });
    if (eq(column, "role")) return oneOf(raw, &.{ "owner", "admin", "member", "viewer" });
    if (eq(column, "status")) return oneOf(raw, &.{ "backlog", "todo", "in_progress", "in_review", "done", "blocked", "cancelled" });
    return std.unicode.utf8ValidateSlice(raw);
}

fn validChatId(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 64) return false;
    for (raw) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

fn validId(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 128) return false;
    for (raw) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

fn oneOf(value: []const u8, options: []const []const u8) bool {
    for (options) |option| if (eq(value, option)) return true;
    return false;
}

fn placeholder(value: ?[]const u8, id: []const u8) bool {
    const raw = value orelse return false;
    return std.mem.startsWith(u8, raw, "remote:") and eq(raw["remote:".len..], id);
}

fn same(left: ?[]const u8, right: ?[]const u8) bool {
    return if (right) |value| matches(left, value) else left == null;
}

fn matches(left: ?[]const u8, right: []const u8) bool {
    return if (left) |value| eq(value, right) else false;
}

fn eq(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn later(incoming: []const u8, stored: []const u8) bool {
    return std.mem.order(u8, incoming, stored) == .gt;
}

const Fixture = struct {
    db: sqlite.Db,
    context: Context,

    fn init(arena: std.mem.Allocator) !Fixture {
        const migrate = @import("../db/migrate.zig");
        const db = try sqlite.Db.open(arena, ":memory:");
        errdefer db.close();
        _ = try migrate.run(db, &migrate.embedded);
        try db.begin();
        try db.exec(
            "UPDATE fed_state SET value = '1' WHERE key = 'applying';" ++
                "INSERT INTO peers(id, name, url, public_key, paired_at) VALUES ('peer', 'Peer', 'http://localhost', 'key', 1);" ++
                "INSERT INTO orgs(id, slug, name, created_at) VALUES ('local-org', 'local', 'Local', 1);" ++
                "INSERT INTO projects(id, org_id, key, name, created_at) VALUES ('local-project', 'local-org', 'LOCAL', 'Local', 1);",
        );
        return .{ .db = db, .context = .{ .arena = arena, .peer_id = "peer", .instance_id = "self" } };
    }

    fn change(fixture: Fixture, project: []const u8, table: Table, id: []const u8, hlc: []const u8, raw: ?[]const u8) !Outcome {
        return apply(fixture.db, fixture.context, .{
            .seq = 1,
            .projectId = project,
            .table = @tagName(table),
            .rowId = id,
            .op = if (raw != null) .put else .del,
            .origin = "peer",
            .hlc = hlc,
            .data = if (raw) |json| try std.json.parseFromSliceLeaky(Value, fixture.context.arena, json, .{}) else null,
        });
    }

    fn createProject(fixture: Fixture, comptime project_id: []const u8, comptime key: []const u8) !void {
        try std.testing.expectEqual(Outcome.applied, try fixture.change(
            project_id,
            .orgs,
            "source",
            stamp1,
            "{\"id\":\"source\",\"slug\":\"source\",\"name\":\"Source\",\"home_instance\":\"peer\"}",
        ));
        try std.testing.expectEqual(Outcome.applied, try fixture.change(
            project_id,
            .projects,
            project_id,
            stamp2,
            "{\"id\":\"" ++ project_id ++ "\",\"org_id\":\"source\",\"key\":\"" ++ key ++ "\",\"name\":\"Copy\",\"home_instance\":\"peer\",\"created_at\":1}",
        ));
    }

    fn createTask(fixture: Fixture, comptime project_id: []const u8, comptime id: []const u8) !void {
        try std.testing.expectEqual(Outcome.applied, try fixture.change(
            project_id,
            .tasks,
            id,
            stamp3,
            "{\"id\":\"" ++ id ++ "\",\"org_id\":\"source\",\"project_id\":\"" ++ project_id ++ "\",\"number\":1," ++
                "\"title\":\"Task\",\"description\":\"\",\"status\":\"todo\",\"rank\":2.5,\"created_by\":\"actor\",\"created_at\":1,\"updated_at\":1}",
        ));
    }
};

const stamp1 = "0000000000001-0000-peer";
const stamp2 = "0000000000002-0000-peer";
const stamp3 = "0000000000003-0000-peer";
const stamp4 = "0000000000004-0000-peer";
const stamp5 = "0000000000005-0000-peer";
const stamp6 = "0000000000006-0000-peer";

test "project chat preserves legacy state and scopes imported threads and tombstones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    defer fixture.db.close();
    try fixture.createProject("copy", "P1");
    try fixture.db.exec(
        \\INSERT INTO channels (id, org_id, kind, name, project_id, created_at)
        \\VALUES ('legacy', 'local-org', 'project', 'Legacy', 'copy', 1);
        \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('reader', 'local-org', 'human', 'local-reader', 'reader', 'Reader', 'member', 1);
        \\INSERT INTO channel_members (channel_id, member_id, last_read_at) VALUES ('legacy', 'reader', 77);
        \\INSERT INTO messages (id, channel_id, body, created_at) VALUES ('local-msg', 'legacy', 'keep', 1);
    );
    const channel =
        \\{"id":"Shared","org_id":"source","kind":"project","name":"Shared","project_id":"copy","created_at":1}
    ;
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy", .channels, "Shared", stamp3, channel));
    try fixture.db.exec("UPDATE channels SET org_id = 'source' WHERE id = 'legacy'");
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy", .channels, "Shared", stamp3, channel));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM messages WHERE id = 'local-msg' AND body = 'keep'", &.{}));
    try fixture.db.exec("DELETE FROM messages WHERE id = 'local-msg'");
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .channels, "Shared", stamp3, channel));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM channel_members WHERE channel_id = 'Shared' AND member_id = 'reader' AND last_read_at = 77", &.{}));
    const root =
        \\{"id":"root","channel_id":"Shared","body":"root\u0000body","created_at":1}
    ;
    const reply =
        \\{"id":"reply","channel_id":"Shared","thread_root_id":"root","body":"reply","created_at":1}
    ;
    try std.testing.expectEqual(Outcome.missing, try fixture.change("copy", .messages, "reply", stamp4, reply));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .messages, "root", stamp3, root));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM messages WHERE id = 'root' AND hex(body) = '726F6F7400626F6479'", &.{}));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .messages, "reply", stamp4, reply));
    const nested =
        \\{"id":"nested","channel_id":"Shared","thread_root_id":"reply","body":"nested","created_at":1}
    ;
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy", .messages, "nested", stamp4, nested));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .channels, "Shared", stamp5, null));
    try std.testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM messages WHERE id IN ('root', 'reply')", &.{}));
    try std.testing.expectEqual(Outcome.stale, try fixture.change("copy", .messages, "root", stamp3, root));
    try std.testing.expectEqual(Outcome.stale, try fixture.change("copy", .messages, "reply", stamp4, reply));
}

test "board replica rejects a local project label and preserves an adopted member" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    defer fixture.db.close();
    const member = "{\"id\":\"seat\",\"org_id\":\"recipient\",\"kind\":\"human\",\"handle\":\"seat\",\"display_name\":\"Seat\",\"role\":\"viewer\",\"user_id\":\"local-user\"}";
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("local-project", .members, "seat", stamp1, member));
    try std.testing.expectEqual(Outcome.missing, try fixture.change("copy", .members, "seat", stamp1, member));
    try std.testing.expectEqual(Outcome.applied, try fixture.change(
        "copy",
        .orgs,
        "recipient",
        stamp2,
        "{\"id\":\"recipient\",\"slug\":\"peer-self\",\"name\":\"Recipient\",\"home_instance\":\"self\"}",
    ));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .members, "seat", stamp1, member));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM members WHERE id = 'seat' AND user_id = 'remote:seat'", &.{}));
    try fixture.db.exec("UPDATE members SET user_id = 'local-user', role = 'admin' WHERE id = 'seat'");
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy", .members, "seat", stamp3, member));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM members WHERE id = 'seat' AND user_id = 'local-user' AND kind = 'human' AND role = 'admin'", &.{}));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change(
        "copy",
        .projects,
        "copy",
        stamp3,
        "{\"id\":\"copy\",\"org_id\":\"recipient\",\"key\":\"FORGED\",\"name\":\"Copy\",\"home_instance\":\"peer\",\"created_at\":1}",
    ));
}

test "board replica scopes dependencies and tombstones to the peer project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    defer fixture.db.close();
    try fixture.createProject("copy", "P1");
    try fixture.db.exec("INSERT INTO projects(id, org_id, key, name, created_at, home_instance, origin_instance) VALUES ('copy-two', 'source', 'P2', 'Other copy', 1, 'peer', 'peer')");
    try fixture.createTask("copy", "left");
    try fixture.createTask("copy", "right");
    try fixture.createTask("copy-two", "outside");
    try std.testing.expectEqual(Outcome.rejected, try fixture.change(
        "copy",
        .task_deps,
        "left:outside",
        stamp3,
        "{\"task_id\":\"left\",\"depends_on\":\"outside\"}",
    ));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("wrong-project", .task_deps, "left:outside", stamp3, null));
    const edge = "{\"task_id\":\"left\",\"depends_on\":\"right\"}";
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .task_deps, "left:right", stamp3, edge));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .task_deps, "left:right", stamp4, null));
    try std.testing.expectEqual(Outcome.stale, try fixture.change("copy", .task_deps, "left:right", stamp3, edge));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .task_deps, "left:right", stamp5, edge));

    const comment = "{\"id\":\"comment\",\"task_id\":\"left\",\"body\":\"Hello\",\"created_at\":1}";
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy-two", .comments, "comment", stamp4, null));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .comments, "comment", stamp3, comment));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change(
        "copy",
        .comments,
        "comment",
        stamp4,
        "{\"id\":\"comment\",\"task_id\":\"right\",\"body\":\"Moved\",\"created_at\":1}",
    ));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM comments WHERE id = 'comment' AND task_id = 'left' AND body = 'Hello'", &.{}));
}

test "board replica imports inert third-instance grantees without claiming outbound stub slugs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    defer fixture.db.close();
    try fixture.createProject("copy", "P1");
    try fixture.db.exec("INSERT INTO orgs(id, slug, name, created_at, home_instance) VALUES ('local-stub', 'peer-third', 'Outbound', 1, 'third')");
    try std.testing.expectEqual(Outcome.rejected, try fixture.change(
        "copy",
        .orgs,
        "local-stub",
        stamp3,
        "{\"id\":\"local-stub\",\"slug\":\"peer-third\",\"name\":\"Forged\",\"home_instance\":\"third\"}",
    ));
    try std.testing.expectEqual(Outcome.applied, try fixture.change(
        "copy",
        .orgs,
        "grantee",
        stamp3,
        "{\"id\":\"grantee\",\"slug\":\"peer-third\",\"name\":\"Third Grantee\",\"home_instance\":\"third\"}",
    ));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM orgs WHERE id = 'local-stub' AND slug = 'peer-third' AND name = 'Outbound'", &.{}));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM orgs WHERE id = 'grantee' AND slug = 'shared-third-grantee' AND home_instance = 'third' AND origin_instance = 'peer'", &.{}));
    try std.testing.expectEqual(Outcome.applied, try fixture.change(
        "copy",
        .members,
        "third-seat",
        stamp3,
        "{\"id\":\"third-seat\",\"org_id\":\"grantee\",\"kind\":\"agent\",\"handle\":\"third-seat\",\"display_name\":\"Third Seat\",\"role\":\"member\"}",
    ));
    try std.testing.expectEqual(Outcome.applied, try fixture.change(
        "copy",
        .grants,
        "third-grant",
        stamp3,
        "{\"id\":\"third-grant\",\"org_id\":\"grantee\",\"project_id\":\"copy\",\"permission\":\"read\",\"created_at\":1}",
    ));
    try std.testing.expectEqual(Outcome.applied, try fixture.change(
        "copy",
        .tasks,
        "task",
        stamp4,
        "{\"id\":\"task\",\"org_id\":\"source\",\"project_id\":\"copy\",\"number\":1,\"title\":\"Task\",\"description\":\"\",\"status\":\"todo\",\"rank\":2.5," ++
            "\"assignee_id\":\"third-seat\",\"holder_id\":\"third-seat\",\"checked_out_at\":2,\"created_by\":\"actor\",\"created_at\":1,\"updated_at\":2}",
    ));
    try std.testing.expectEqual(Outcome.applied, try fixture.change(
        "copy",
        .comments,
        "comment",
        stamp4,
        "{\"id\":\"comment\",\"task_id\":\"task\",\"author_id\":\"third-seat\",\"body\":\"Hello\",\"created_at\":1}",
    ));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM members WHERE id = 'third-seat' AND user_id IS NULL AND agent_id = 'remote:third-seat' AND paused = 1", &.{}));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change(
        "copy",
        .grants,
        "duplicate",
        stamp5,
        "{\"id\":\"duplicate\",\"org_id\":\"grantee\",\"project_id\":\"copy\",\"permission\":\"write\",\"created_at\":1}",
    ));
    try fixture.db.exec("CREATE TRIGGER reject_comment_write BEFORE INSERT ON comments BEGIN SELECT RAISE(ABORT, 'fixture failure'); END");
    try std.testing.expectError(error.Constraint, fixture.change(
        "copy",
        .comments,
        "failure",
        stamp5,
        "{\"id\":\"failure\",\"task_id\":\"task\",\"author_id\":\"third-seat\",\"body\":\"Hello\",\"created_at\":1}",
    ));
}

test "board replica accepts reverse member rows only under a local project write grant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    defer fixture.db.close();
    try fixture.db.exec(
        \\INSERT INTO orgs(id, slug, name, created_at, home_instance, origin_instance)
        \\VALUES ('peer-stub', 'peer-peer', 'Peer', 1, 'peer', 'self'), ('other-stub', 'peer-other', 'Other', 1, 'other', 'self');
        \\INSERT INTO grants(id, project_id, org_id, permission, granted_by, created_at)
        \\VALUES ('own-grant', 'local-project', 'peer-stub', 'read', 'self', 1), ('other-grant', 'local-project', 'other-stub', 'write', 'self', 1);
        \\INSERT INTO members(id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('local-seat', 'peer-stub', 'human', 'local-user', 'local', 'Local', 'admin', 1);
    );
    const member = "{\"id\":\"reverse\",\"org_id\":\"peer-stub\",\"kind\":\"human\",\"handle\":\"reverse\",\"display_name\":\"Reverse\",\"role\":\"admin\",\"user_id\":\"local-user\"}";
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("local-project", .members, "reverse", stamp1, member));
    try fixture.db.exec("UPDATE grants SET permission = 'write' WHERE id = 'own-grant'");
    try std.testing.expectEqual(Outcome.rejected, try fixture.change(
        "local-project",
        .members,
        "reverse",
        stamp2,
        "{\"id\":\"reverse\",\"org_id\":\"other-stub\",\"kind\":\"human\",\"handle\":\"reverse\",\"display_name\":\"Reverse\",\"role\":\"admin\"}",
    ));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change(
        "local-project",
        .members,
        "local-seat",
        stamp2,
        "{\"id\":\"local-seat\",\"org_id\":\"peer-stub\",\"kind\":\"human\",\"handle\":\"reverse\",\"display_name\":\"Reverse\",\"role\":\"viewer\"}",
    ));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("local-project", .members, "reverse", stamp2, member));
    try std.testing.expect(try codes.exists(
        fixture.db,
        "SELECT 1 FROM members WHERE id = 'reverse' AND org_id = 'peer-stub' AND user_id = 'remote:reverse' AND paused = 1 AND origin_instance = 'peer'",
        &.{},
    ));
}

test "board replica needs the peer grant to apply adopted recipient board references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    defer fixture.db.close();
    try fixture.createProject("copy", "P1");
    try fixture.createTask("copy", "task");
    try fixture.db.exec(
        \\INSERT INTO orgs(id, slug, name, created_at, home_instance, origin_instance) VALUES ('recipient', 'shared-self-recipient', 'Recipient', 1, 'self', 'peer');
        \\INSERT INTO users(id, email, name, created_at) VALUES ('local-user', 'local@example.test', 'Local User', 1);
        \\INSERT INTO members(id, org_id, kind, user_id, handle, display_name, role, created_at)
        \\VALUES ('recipient-seat', 'recipient', 'human', 'local-user', 'local', 'Local', 'admin', 1);
    );
    const task = "{\"id\":\"task\",\"org_id\":\"source\",\"project_id\":\"copy\",\"number\":1," ++
        "\"title\":\"Task\",\"description\":\"\",\"status\":\"todo\",\"rank\":2.5,\"created_by\":\"actor\",\"created_at\":1,\"updated_at\":2";
    const held = task ++ ",\"holder_id\":\"recipient-seat\",\"checked_out_at\":2}";
    const assigned = task ++ ",\"assignee_id\":\"recipient-seat\"}";
    const comment = "{\"id\":\"comment\",\"task_id\":\"task\",\"author_id\":\"recipient-seat\",\"body\":\"Hello\",\"created_at\":1}";
    try std.testing.expectEqual(Outcome.missing, try fixture.change("copy", .tasks, "task", stamp4, held));
    try fixture.db.exec("INSERT INTO grants(id, project_id, org_id, permission, granted_by, created_at, origin_instance) VALUES ('recipient-grant', 'copy', 'recipient', 'write', 'remote', 1, 'other')");
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy", .tasks, "task", stamp4, held));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy", .tasks, "task", stamp4, assigned));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy", .comments, "comment", stamp4, comment));
    try fixture.db.exec("UPDATE grants SET origin_instance = 'peer' WHERE id = 'recipient-grant'");
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .tasks, "task", stamp4, assigned));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .comments, "comment", stamp4, comment));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .tasks, "task", stamp5, held));
    try fixture.db.exec("UPDATE members SET origin_instance = 'self' WHERE id = 'recipient-seat'");
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .tasks, "task", stamp6, held));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM tasks WHERE id = 'task' AND holder_id = 'recipient-seat' AND checked_out_at = 2", &.{}));

    try fixture.db.exec("UPDATE tasks SET title = 'Copy edit', hlc = '0000000000009-0000-self', origin_instance = 'self' WHERE id = 'task'");
    const released = "{\"id\":\"task\",\"org_id\":\"source\",\"project_id\":\"copy\",\"number\":1," ++
        "\"title\":\"Older home title\",\"description\":\"\",\"status\":\"in_review\",\"rank\":4.5,\"created_by\":\"actor\",\"created_at\":1,\"updated_at\":2}";
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .tasks, "task", "0000000000007-0000-peer", released));
    try std.testing.expectEqual(Outcome.stale, try fixture.change("copy", .tasks, "task", stamp6, held));
    try std.testing.expect(try codes.exists(fixture.db,
        \\SELECT 1 FROM tasks WHERE id = 'task' AND title = 'Copy edit' AND origin_instance = 'self'
        \\  AND hlc = '0000000000009-0000-self' AND holder_id IS NULL AND checked_out_at IS NULL
        \\  AND status = 'in_review' AND rank = 4.5
    , &.{}));
}

test "board replica applies grant tombstones to the exact home-authored grant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try Fixture.init(arena.allocator());
    defer fixture.db.close();
    try fixture.createProject("copy", "P1");
    try fixture.db.exec(
        \\INSERT INTO projects(id, org_id, key, name, created_at, home_instance, origin_instance)
        \\VALUES ('copy-two', 'source', 'P2', 'Other copy', 1, 'peer', 'peer');
        \\INSERT INTO orgs(id, slug, name, created_at, home_instance, origin_instance)
        \\VALUES ('recipient', 'recipient', 'Recipient', 1, 'self', 'peer'), ('grantee', 'grantee', 'Grantee', 1, 'third', 'peer');
        \\INSERT INTO grants(id, project_id, org_id, permission, granted_by, created_at, origin_instance)
        \\VALUES ('retained', 'copy', 'recipient', 'write', 'remote', 1, 'peer'), ('unrelated', 'copy-two', 'grantee', 'write', 'local', 1, 'self');
    );
    const grant = "{\"id\":\"revoked\",\"org_id\":\"grantee\",\"project_id\":\"copy\",\"permission\":\"write\",\"created_at\":1}";
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .grants, "already-removed", stamp4, null));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM fed_copy_tombstones WHERE peer_id='peer' AND project_id='copy' AND table_name='grants' AND row_id='already-removed'", &.{}));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .grants, "revoked", stamp3, grant));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy-two", .grants, "revoked", stamp4, null));
    try std.testing.expectEqual(Outcome.rejected, try fixture.change("copy-two", .grants, "unrelated", stamp4, null));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .grants, "revoked", stamp4, null));
    try std.testing.expectEqual(Outcome.stale, try fixture.change("copy", .grants, "revoked", stamp3, grant));
    try std.testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM grants WHERE id = 'revoked'", &.{}));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM grants WHERE id = 'retained' AND project_id = 'copy' AND permission = 'write'", &.{}));
    try std.testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM grants WHERE id = 'unrelated' AND project_id = 'copy-two' AND permission = 'write'", &.{}));
    try std.testing.expectEqual(Outcome.applied, try fixture.change("copy", .grants, "revoked", stamp5, grant));
}
