const std = @import("std");
const codes = @import("../auth/codes.zig");
const orgs = @import("../orgs/repo.zig");
const access = @import("../orgs/access.zig");
const sqlite = @import("../db/sqlite.zig");
const migrate = @import("../db/migrate.zig");

const Allocator = std.mem.Allocator;
pub const Error = codes.Error || orgs.Error;

pub const Kind = enum { org, team, project, group, dm };
pub const ChannelView = struct {
    id: []const u8,
    orgId: []const u8,
    kind: Kind,
    name: []const u8,
    teamId: ?[]const u8,
    projectId: ?[]const u8,
    createdAt: i64,
    unread: i64 = 0,
};
pub const ChatMember = struct {
    id: []const u8,
    handle: []const u8,
    displayName: []const u8,
    kind: orgs.Kind,
    orgName: ?[]const u8 = null,

    pub fn jsonStringify(self: ChatMember, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("handle");
        try jw.write(self.handle);
        try jw.objectField("displayName");
        try jw.write(self.displayName);
        try jw.objectField("kind");
        try jw.write(self.kind);
        if (self.orgName) |name| {
            try jw.objectField("orgName");
            try jw.write(name);
        }
        try jw.endObject();
    }
};
pub const TaskLink = struct { number: f64, projectId: []const u8 };
pub const MessageView = struct {
    id: []const u8,
    channelId: []const u8,
    threadRootId: ?[]const u8,
    authorId: ?[]const u8,
    author: ?Person,
    body: []const u8,
    createdAt: i64,
    editedAt: ?i64,
    replyCount: i64,
    mentions: []const []const u8,
    taskIds: []const []const u8,
    tasks: []const TaskLink,
};
pub const Person = struct { handle: []const u8, displayName: []const u8, kind: orgs.Kind };
pub const Permission = enum { none, read, write };
pub const MessageQuery = struct { before: ?i64 = null, before_id: ?[]const u8 = null, thread: ?[]const u8 = null, limit: i64 = 50 };

fn str(stmt: sqlite.Stmt, arena: Allocator, col: c_int) Error![]const u8 {
    return try stmt.textAlloc(arena, col) orelse error.CorruptRow;
}
fn optStr(stmt: sqlite.Stmt, arena: Allocator, col: c_int) Error!?[]const u8 {
    return try stmt.textAlloc(arena, col);
}
fn optInt(stmt: sqlite.Stmt, col: c_int) ?i64 {
    return if (stmt.isNull(col)) null else stmt.int(col);
}
fn readChannel(stmt: sqlite.Stmt, arena: Allocator) Error!ChannelView {
    return .{
        .id = try str(stmt, arena, 0),
        .orgId = try str(stmt, arena, 1),
        .kind = std.meta.stringToEnum(Kind, try str(stmt, arena, 2)) orelse return error.CorruptRow,
        .name = try str(stmt, arena, 3),
        .teamId = try optStr(stmt, arena, 4),
        .projectId = try optStr(stmt, arena, 5),
        .createdAt = stmt.int(6),
    };
}
fn readChannels(db: sqlite.Db, arena: Allocator, sql: []const u8, params: []const codes.Param) Error![]ChannelView {
    const stmt = try codes.prepared(db, sql, params);
    defer stmt.finalize();
    var rows: std.ArrayList(ChannelView) = .empty;
    while (try stmt.step()) try rows.append(arena, try readChannel(stmt, arena));
    return rows.items;
}

pub fn getChannel(db: sqlite.Db, arena: Allocator, id: []const u8) Error!?ChannelView {
    const rows = try readChannels(db, arena, "SELECT id, org_id, kind, name, team_id, project_id, created_at FROM channels WHERE id = ?", &.{.{ .text = id }});
    return if (rows.len == 0) null else rows[0];
}

pub fn channelAccess(db: sqlite.Db, arena: Allocator, member_id: []const u8, channel_id: []const u8) Error!Permission {
    const channel = try getChannel(db, arena, channel_id) orelse return .none;
    const member = try orgs.memberById(db, arena, member_id) orelse return .none;
    switch (channel.kind) {
        .org, .team => {
            if (!std.mem.eql(u8, member.orgId, channel.orgId)) return .none;
            return if (member.role == .viewer) .read else .write;
        },
        .project => {
            const project_id = channel.projectId orelse return error.CorruptRow;
            const level = try access.projectAccess(db, arena, .{ .member = member_id }, project_id);
            return switch (level) {
                .none => .none,
                .read => .read,
                .write, .admin => .write,
            };
        },
        .group, .dm => {
            if (!try codes.exists(db, "SELECT 1 FROM channel_members WHERE channel_id = ? AND member_id = ?", &.{ .{ .text = channel_id }, .{ .text = member_id } })) return .none;
            return if (member.role == .viewer) .read else .write;
        },
    }
}

pub fn setLastRead(db: sqlite.Db, channel_id: []const u8, member_id: []const u8, timestamp: i64) Error!void {
    const stmt = try codes.prepared(
        db,
        "INSERT INTO channel_members (channel_id, member_id, last_read_at) VALUES (?, ?, ?) ON CONFLICT (channel_id, member_id) DO UPDATE SET last_read_at = excluded.last_read_at",
        &.{ .{ .text = channel_id }, .{ .text = member_id }, .{ .int = timestamp } },
    );
    defer stmt.finalize();
    _ = try stmt.step();
}

fn unread(db: sqlite.Db, channel_id: []const u8, member_id: []const u8) Error!i64 {
    const stmt = try codes.prepared(
        db,
        "SELECT COUNT(*) FROM messages WHERE channel_id = ? AND (author_id IS NULL OR author_id <> ?) AND created_at > COALESCE((SELECT last_read_at FROM channel_members WHERE channel_id = ? AND member_id = ?), 0)",
        &.{ .{ .text = channel_id }, .{ .text = member_id }, .{ .text = channel_id }, .{ .text = member_id } },
    );
    defer stmt.finalize();
    if (!try stmt.step()) return error.CorruptRow;
    return stmt.int(0);
}

pub fn listChannels(db: sqlite.Db, arena: Allocator, user_id: []const u8, org_id: []const u8) Error!?[]ChannelView {
    const member = try orgs.memberForUser(db, arena, org_id, user_id) orelse return null;
    const rows = try readChannels(
        db,
        arena,
        "SELECT id, org_id, kind, name, team_id, project_id, created_at FROM channels WHERE org_id = ? OR project_id IN (SELECT project_id FROM grants WHERE org_id = ?) OR id IN (SELECT channel_id FROM channel_members WHERE member_id = ?) ORDER BY created_at, id",
        &.{ .{ .text = org_id }, .{ .text = org_id }, .{ .text = member.id } },
    );
    var visible: std.ArrayList(ChannelView) = .empty;
    for (rows) |row| {
        if (try channelAccess(db, arena, member.id, row.id) == .none) continue;
        var item = row;
        item.unread = try unread(db, row.id, member.id);
        try visible.append(arena, item);
    }
    return visible.items;
}

fn appendMembers(db: sqlite.Db, arena: Allocator, out: *std.ArrayList(ChatMember), channel: ChannelView, org_id: []const u8) Error!void {
    const members = try orgs.members(db, arena, org_id);
    for (members) |member| {
        if (try channelAccess(db, arena, member.id, channel.id) == .none) continue;
        const org = try orgs.orgById(db, arena, member.orgId) orelse return error.CorruptRow;
        try out.append(arena, .{ .id = member.id, .handle = member.handle, .displayName = member.displayName, .kind = member.kind, .orgName = org.name });
    }
}

pub fn channelMembers(db: sqlite.Db, arena: Allocator, channel_id: []const u8) Error!?[]ChatMember {
    const channel = try getChannel(db, arena, channel_id) orelse return null;
    var members: std.ArrayList(ChatMember) = .empty;
    try appendMembers(db, arena, &members, channel, channel.orgId);
    if (channel.kind == .project) {
        const stmt = try codes.prepared(db, "SELECT org_id FROM grants WHERE project_id = ?", &.{.{ .text = channel.projectId.? }});
        defer stmt.finalize();
        while (try stmt.step()) {
            const org_id = try str(stmt, arena, 0);
            try appendMembers(db, arena, &members, channel, org_id);
        }
    }
    for (members.items, 0..) |*member, index| {
        var duplicates = false;
        for (members.items[0..index]) |previous| if (std.mem.eql(u8, previous.handle, member.handle)) {
            duplicates = true;
            break;
        };
        if (!duplicates) for (members.items[index + 1 ..]) |next| if (std.mem.eql(u8, next.handle, member.handle)) {
            duplicates = true;
            break;
        };
        if (!duplicates) member.orgName = null;
    }
    return members.items;
}

const RawMessage = struct { id: []const u8, channel_id: []const u8, thread_id: ?[]const u8, author_id: ?[]const u8, body: []const u8, created_at: i64, edited_at: ?i64, reply_count: i64 };
fn readMessage(stmt: sqlite.Stmt, arena: Allocator) Error!RawMessage {
    return .{ .id = try str(stmt, arena, 0), .channel_id = try str(stmt, arena, 1), .thread_id = try optStr(stmt, arena, 2), .author_id = try optStr(stmt, arena, 3), .body = try str(stmt, arena, 4), .created_at = stmt.int(5), .edited_at = optInt(stmt, 6), .reply_count = stmt.int(7) };
}
fn stringsFor(db: sqlite.Db, arena: Allocator, table: []const u8, column: []const u8, message_id: []const u8) Error![][]const u8 {
    const sql = try std.fmt.allocPrint(arena, "SELECT {s} FROM {s} WHERE message_id = ?", .{ column, table });
    const stmt = try codes.prepared(db, sql, &.{.{ .text = message_id }});
    defer stmt.finalize();
    var values: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) try values.append(arena, try str(stmt, arena, 0));
    return values.items;
}
fn person(db: sqlite.Db, arena: Allocator, member_id: ?[]const u8) Error!?Person {
    const id = member_id orelse return null;
    const member = try orgs.memberById(db, arena, id) orelse return null;
    return .{ .handle = member.handle, .displayName = member.displayName, .kind = member.kind };
}
const TaskAssoc = struct { id: []const u8, link: TaskLink };
fn taskLinks(db: sqlite.Db, arena: Allocator, message_id: []const u8, reader_id: []const u8) Error![]TaskAssoc {
    if (!try codes.exists(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'tasks'", &.{})) return &.{};
    const task_ids = try stringsFor(db, arena, "message_tasks", "task_id", message_id);
    var links: std.ArrayList(TaskAssoc) = .empty;
    const lookup = try codes.prepared(db, "SELECT number, project_id FROM tasks WHERE id = ?", &.{.{ .text = "" }});
    defer lookup.finalize();
    for (task_ids) |task_id| {
        try lookup.bindText(1, task_id);
        if (try lookup.step()) {
            const project_id = try str(lookup, arena, 1);
            const level = try access.projectAccess(db, arena, .{ .member = reader_id }, project_id);
            if (level != .none) try links.append(arena, .{ .id = task_id, .link = .{ .number = @floatFromInt(lookup.int(0)), .projectId = project_id } });
        }
        try lookup.reset();
    }
    return links.items;
}
fn hydrate(db: sqlite.Db, arena: Allocator, raw: []const RawMessage, reader_id: []const u8) Error![]MessageView {
    var messages: std.ArrayList(MessageView) = .empty;
    for (raw) |row| {
        const links = try taskLinks(db, arena, row.id, reader_id);
        const task_ids = try arena.alloc([]const u8, links.len);
        const tasks = try arena.alloc(TaskLink, links.len);
        for (links, 0..) |link, index| {
            task_ids[index] = link.id;
            tasks[index] = link.link;
        }
        try messages.append(arena, .{
            .id = row.id,
            .channelId = row.channel_id,
            .threadRootId = row.thread_id,
            .authorId = row.author_id,
            .author = try person(db, arena, row.author_id),
            .body = row.body,
            .createdAt = row.created_at,
            .editedAt = row.edited_at,
            .replyCount = row.reply_count,
            .mentions = try stringsFor(db, arena, "message_mentions", "member_id", row.id),
            .taskIds = task_ids,
            .tasks = tasks,
        });
    }
    return messages.items;
}

pub fn queryMessages(db: sqlite.Db, arena: Allocator, channel_id: []const u8, reader_id: []const u8, query: MessageQuery) Error![]MessageView {
    const cursor = query.before orelse 9007199254740991;
    const cursor_id = query.before_id orelse "";
    const stmt = try codes.prepared(
        db,
        "SELECT m.id, m.channel_id, m.thread_root_id, m.author_id, m.body, m.created_at, m.edited_at, (SELECT COUNT(*) FROM messages r WHERE r.thread_root_id = m.id) FROM messages m WHERE m.channel_id = ? AND m.thread_root_id IS ? AND (m.created_at, m.id) < (?, ?) ORDER BY m.created_at DESC, m.id DESC LIMIT ?",
        &.{ .{ .text = channel_id }, codes.Param.opt(query.thread), .{ .int = cursor }, .{ .text = cursor_id }, .{ .int = query.limit } },
    );
    defer stmt.finalize();
    var rows: std.ArrayList(RawMessage) = .empty;
    while (try stmt.step()) try rows.append(arena, try readMessage(stmt, arena));
    std.mem.reverse(RawMessage, rows.items);
    return hydrate(db, arena, rows.items, reader_id);
}

test "chat repo: last-read upsert inserts and updates only the acting member" {
    const testing = std.testing;
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec("INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1); INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('reader', 'org', 'human', 'reader', 'reader', 'Reader', 'viewer', 1), ('other', 'org', 'human', 'other', 'other', 'Other', 'member', 1); INSERT INTO channels (id, org_id, kind, name, created_at) VALUES ('channel', 'org', 'org', 'general', 1); INSERT INTO channel_members (channel_id, member_id, last_read_at) VALUES ('channel', 'other', 100)");

    try setLastRead(db, "channel", "reader", 200);
    try setLastRead(db, "channel", "reader", 300);

    const stmt = try codes.prepared(db, "SELECT member_id, last_read_at FROM channel_members ORDER BY member_id", &.{});
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("other", (try stmt.text(0)).?);
    try testing.expectEqual(@as(i64, 100), stmt.int(1));
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("reader", (try stmt.text(0)).?);
    try testing.expectEqual(@as(i64, 300), stmt.int(1));
    try testing.expect(!try stmt.step());
}

test {
    _ = @import("channels.zig");
    _ = @import("routes.zig");
}
