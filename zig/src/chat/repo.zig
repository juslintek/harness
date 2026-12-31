const std = @import("std");
const codes = @import("../auth/codes.zig");
const orgs = @import("../orgs/repo.zig");
const access = @import("../orgs/access.zig");
const sqlite = @import("../db/sqlite.zig");
const migrate = @import("../db/migrate.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const parse = @import("parse.zig");

const Allocator = std.mem.Allocator;
pub const Error = codes.Error || orgs.Error || error{ BadGroupName, MemberNotInOrg, DmNeedsTwoMembers, MembersDifferentOrgs, BadMessageBody, ChannelNotFound, NoWriteAccess, BadThreadRoot, ReplyToReply, NotInTransaction };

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
pub const MessagePosted = struct { message: MessageView, channel: ChannelView };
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

pub fn findDm(db: sqlite.Db, arena: Allocator, dm_key: []const u8) Error!?ChannelView {
    const rows = try readChannels(db, arena, "SELECT id, org_id, kind, name, team_id, project_id, created_at FROM channels WHERE dm_key = ?", &.{.{ .text = dm_key }});
    return if (rows.len == 0) null else rows[0];
}

pub fn validateGroup(db: sqlite.Db, arena: Allocator, org_id: []const u8, name: []const u8, member_ids: []const []const u8, actor_id: []const u8) Error!void {
    const title = parity.jsTrim(name);
    const points = parity.codePoints(title) catch return error.BadGroupName;
    const units = parity.utf16Len(title) catch return error.BadGroupName;
    if (points == 0 or points > 80 or units > 80) return error.BadGroupName;

    var everyone: std.ArrayList([]const u8) = .empty;
    try everyone.append(arena, actor_id);
    for (member_ids) |member_id| {
        var found = false;
        for (everyone.items) |existing| if (std.mem.eql(u8, existing, member_id)) {
            found = true;
            break;
        };
        if (!found) try everyone.append(arena, member_id);
    }
    for (everyone.items) |member_id| {
        const member = try orgs.memberById(db, arena, member_id) orelse return error.MemberNotInOrg;
        if (!std.mem.eql(u8, member.orgId, org_id)) return error.MemberNotInOrg;
    }
}

pub fn existingDm(db: sqlite.Db, arena: Allocator, first_id: []const u8, second_id: []const u8) Error!?ChannelView {
    if (std.mem.eql(u8, first_id, second_id)) return error.DmNeedsTwoMembers;
    const first = try orgs.memberById(db, arena, first_id) orelse return error.DmNeedsTwoMembers;
    const second = try orgs.memberById(db, arena, second_id) orelse return error.DmNeedsTwoMembers;
    if (!std.mem.eql(u8, first.orgId, second.orgId)) return error.MembersDifferentOrgs;
    const first_units = try utf16Units(arena, first_id);
    const second_units = try utf16Units(arena, second_id);
    const ordered = std.mem.order(u16, first_units, second_units);
    const dm_key = if (ordered == .lt) try std.fmt.allocPrint(arena, "{s}:{s}", .{ first_id, second_id }) else try std.fmt.allocPrint(arena, "{s}:{s}", .{ second_id, first_id });
    return findDm(db, arena, dm_key);
}

fn insertChannel(db: sqlite.Db, io: std.Io, arena: Allocator, org_id: []const u8, kind: Kind, name: []const u8, dm_key: ?[]const u8) Error!ChannelView {
    const id = ids.uuidV7(io);
    try codes.execute(db, "INSERT INTO channels (id, org_id, kind, name, team_id, project_id, dm_key, created_at) VALUES (?, ?, ?, ?, NULL, NULL, ?, ?)", &.{ .{ .text = &id }, .{ .text = org_id }, .{ .text = @tagName(kind) }, .{ .text = name }, codes.Param.opt(dm_key), .{ .int = ids.nowMs(io) } });
    return (try getChannel(db, arena, &id)) orelse error.CorruptRow;
}

fn addMember(db: sqlite.Db, channel_id: []const u8, member_id: []const u8) Error!void {
    try codes.execute(db, "INSERT INTO channel_members (channel_id, member_id) VALUES (?, ?)", &.{ .{ .text = channel_id }, .{ .text = member_id } });
}

pub fn createGroup(db: sqlite.Db, io: std.Io, arena: Allocator, org_id: []const u8, name: []const u8, member_ids: []const []const u8, actor_id: []const u8) Error!ChannelView {
    const title = parity.jsTrim(name);
    try validateGroup(db, arena, org_id, title, member_ids, actor_id);

    var everyone: std.ArrayList([]const u8) = .empty;
    try everyone.append(arena, actor_id);
    for (member_ids) |member_id| {
        var found = false;
        for (everyone.items) |existing| if (std.mem.eql(u8, existing, member_id)) {
            found = true;
            break;
        };
        if (!found) try everyone.append(arena, member_id);
    }
    const channel = try insertChannel(db, io, arena, org_id, .group, title, null);
    for (everyone.items) |member_id| try addMember(db, channel.id, member_id);
    return channel;
}

fn utf16Units(arena: Allocator, text: []const u8) Error![]u16 {
    const length = parity.utf16Len(text) catch return error.Invalid;
    const units = try arena.alloc(u16, length);
    var index: usize = 0;
    var iterator = (std.unicode.Utf8View.init(text) catch return error.Invalid).iterator();
    while (iterator.nextCodepointSlice()) |slice| {
        var codepoint: u21 = std.unicode.utf8Decode(slice) catch return error.Invalid;
        if (codepoint < 0x10000) {
            units[index] = @intCast(codepoint);
            index += 1;
        } else {
            codepoint -= 0x10000;
            units[index] = @intCast(0xd800 + (codepoint >> 10));
            units[index + 1] = @intCast(0xdc00 + (codepoint & 0x3ff));
            index += 2;
        }
    }
    return units;
}

pub fn openDm(db: sqlite.Db, io: std.Io, arena: Allocator, first_id: []const u8, second_id: []const u8) Error!ChannelView {
    if (std.mem.eql(u8, first_id, second_id)) return error.DmNeedsTwoMembers;
    const first = try orgs.memberById(db, arena, first_id) orelse return error.DmNeedsTwoMembers;
    const second = try orgs.memberById(db, arena, second_id) orelse return error.DmNeedsTwoMembers;
    if (!std.mem.eql(u8, first.orgId, second.orgId)) return error.MembersDifferentOrgs;
    const ordered = std.mem.order(u16, try utf16Units(arena, first_id), try utf16Units(arena, second_id));
    const dm_key = if (ordered == .lt) try std.fmt.allocPrint(arena, "{s}:{s}", .{ first_id, second_id }) else try std.fmt.allocPrint(arena, "{s}:{s}", .{ second_id, first_id });
    if (try findDm(db, arena, dm_key)) |channel| return channel;
    const name = try std.fmt.allocPrint(arena, "{s}, {s}", .{ first.handle, second.handle });
    const channel = try insertChannel(db, io, arena, first.orgId, .dm, name, dm_key);
    try addMember(db, channel.id, first_id);
    try addMember(db, channel.id, second_id);
    return channel;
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
            const level = try access.projectChatAccess(db, arena, member, project_id);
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
    return try listChannelsForMember(db, arena, member);
}

pub fn listChannelsForMember(db: sqlite.Db, arena: Allocator, member: orgs.MemberRow) Error![]ChannelView {
    const rows = try readChannels(
        db,
        arena,
        "SELECT id, org_id, kind, name, team_id, project_id, created_at FROM channels WHERE org_id = ? OR project_id IN (SELECT project_id FROM grants WHERE org_id = ?) OR id IN (SELECT channel_id FROM channel_members WHERE member_id = ?) ORDER BY created_at, id",
        &.{ .{ .text = member.orgId }, .{ .text = member.orgId }, .{ .text = member.id } },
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

fn oneMessage(db: sqlite.Db, arena: Allocator, id: []const u8) Error!?RawMessage {
    const stmt = try codes.prepared(db, "SELECT m.id, m.channel_id, m.thread_root_id, m.author_id, m.body, m.created_at, m.edited_at, (SELECT COUNT(*) FROM messages r WHERE r.thread_root_id = m.id) FROM messages m WHERE m.id = ?", &.{.{ .text = id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return try readMessage(stmt, arena);
}

pub fn getMessage(db: sqlite.Db, arena: Allocator, id: []const u8, reader_id: []const u8) Error!?MessageView {
    const raw = try oneMessage(db, arena, id) orelse return null;
    const messages = try hydrate(db, arena, &.{raw}, reader_id);
    return messages[0];
}

pub const PostMessage = struct { channel_id: []const u8, author_id: []const u8, body: []const u8, thread_root_id: ?[]const u8 = null };

pub fn validateMessageBody(body: []const u8) Error!void {
    const length = parity.codePoints(body) catch return error.BadMessageBody;
    if (length == 0 or length > 8000) return error.BadMessageBody;
}

pub fn validatePost(db: sqlite.Db, arena: Allocator, input: PostMessage) Error!ChannelView {
    try validateMessageBody(input.body);
    const channel = try getChannel(db, arena, input.channel_id) orelse return error.ChannelNotFound;
    if (try channelAccess(db, arena, input.author_id, channel.id) != .write) return error.NoWriteAccess;
    if (input.thread_root_id) |root_id| {
        const root = try oneMessage(db, arena, root_id) orelse return error.BadThreadRoot;
        if (!std.mem.eql(u8, root.channel_id, channel.id)) return error.BadThreadRoot;
        if (root.thread_id != null) return error.ReplyToReply;
    }
    return channel;
}

fn resolveMentions(db: sqlite.Db, arena: Allocator, channel_id: []const u8, handles: []const []const u8) Error![]const []const u8 {
    if (handles.len == 0) return &.{};
    const candidates = try codes.prepared(db, "SELECT id FROM members WHERE handle = ?", &.{.{ .text = "" }});
    defer candidates.finalize();
    var resolved: std.ArrayList([]const u8) = .empty;
    for (handles) |handle| {
        try candidates.bindText(1, handle);
        var match: ?[]const u8 = null;
        while (try candidates.step()) {
            const member_id = try str(candidates, arena, 0);
            if (try channelAccess(db, arena, member_id, channel_id) == .none) continue;
            if (match != null) {
                match = null;
                break;
            }
            match = member_id;
        }
        try candidates.reset();
        if (match) |member_id| try resolved.append(arena, member_id);
    }
    return resolved.items;
}

fn resolveTasks(db: sqlite.Db, arena: Allocator, channel: ChannelView, numbers: []const i64) Error![]const []const u8 {
    if (numbers.len == 0 or !try codes.exists(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'tasks'", &.{})) return &.{};
    var task_ids: std.ArrayList([]const u8) = .empty;
    const lookup = try codes.prepared(db, "SELECT id FROM tasks WHERE org_id = ? AND (? IS NULL OR project_id = ?) AND number = ?", &.{ .{ .text = channel.orgId }, codes.Param.opt(channel.projectId), codes.Param.opt(channel.projectId), .{ .int = 0 } });
    defer lookup.finalize();
    for (numbers) |number| {
        try lookup.bindInt(4, number);
        while (try lookup.step()) try task_ids.append(arena, try str(lookup, arena, 0));
        try lookup.reset();
    }
    return task_ids.items;
}

fn insertReferences(db: sqlite.Db, arena: Allocator, channel: ChannelView, id: []const u8, body: []const u8) Error!void {
    const parsed = try parse.parseMessage(arena, body);
    const mentions = try resolveMentions(db, arena, channel.id, parsed.handles);
    const task_ids = try resolveTasks(db, arena, channel, parsed.task_numbers);
    for (mentions) |member_id| try codes.execute(db, "INSERT INTO message_mentions (message_id, member_id) VALUES (?, ?)", &.{ .{ .text = id }, .{ .text = member_id } });
    for (task_ids) |task_id| try codes.execute(db, "INSERT INTO message_tasks (message_id, task_id) VALUES (?, ?)", &.{ .{ .text = id }, .{ .text = task_id } });
}

pub fn postMessageInTx(db: sqlite.Db, io: std.Io, arena: Allocator, input: PostMessage) Error!MessageView {
    if (!db.inTransaction()) return error.NotInTransaction;
    const channel = try validatePost(db, arena, input);
    const id = ids.uuidV7(io);
    try codes.execute(db, "INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at) VALUES (?, ?, ?, ?, ?, ?)", &.{ .{ .text = &id }, .{ .text = channel.id }, codes.Param.opt(input.thread_root_id), .{ .text = input.author_id }, .{ .text = input.body }, .{ .int = ids.nowMs(io) } });
    try insertReferences(db, arena, channel, &id, input.body);
    return (try getMessage(db, arena, &id, input.author_id)) orelse error.CorruptRow;
}

pub const EditAccess = enum { missing, forbidden, allowed };

pub fn messageEditAccess(db: sqlite.Db, channel_id: []const u8, id: []const u8, member_id: []const u8) Error!EditAccess {
    if (!db.inTransaction()) return error.NotInTransaction;
    const stmt = try codes.prepared(db, "SELECT author_id = ? AND (origin_instance IS NULL OR origin_instance = (SELECT id FROM instance LIMIT 1)) FROM messages WHERE channel_id = ? AND id = ?", &.{ .{ .text = member_id }, .{ .text = channel_id }, .{ .text = id } });
    defer stmt.finalize();
    if (!try stmt.step()) return .missing;
    return if (stmt.int(0) == 1) .allowed else .forbidden;
}

pub fn updateMessageInTx(db: sqlite.Db, arena: Allocator, channel: ChannelView, id: []const u8, member_id: []const u8, body: []const u8, now: i64) Error!MessageView {
    if (!db.inTransaction()) return error.NotInTransaction;
    try codes.execute(db, "UPDATE messages SET body = ?, edited_at = ? WHERE id = ?", &.{ .{ .text = body }, .{ .int = now }, .{ .text = id } });
    try codes.execute(db, "DELETE FROM message_mentions WHERE message_id = ?", &.{.{ .text = id }});
    try codes.execute(db, "DELETE FROM message_tasks WHERE message_id = ?", &.{.{ .text = id }});
    try insertReferences(db, arena, channel, id, body);
    return (try getMessage(db, arena, id, member_id)) orelse error.CorruptRow;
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

test "chat repo: conversation writes are atomic and direct messages keep the first identity" {
    const testing = std.testing;
    const db = try sqlite.Db.open(testing.allocator, ":memory:");
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec("INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1), ('other_org', 'other', 'Other', 2); INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('a', 'org', 'human', 'a', 'alpha', 'Alpha', 'member', 1), ('b', 'org', 'human', 'b', 'beta', 'Beta', 'member', 1), ('outsider', 'other_org', 'human', 'x', 'xray', 'Xray', 'member', 1), ('😀', 'org', 'human', 'emoji', 'emoji', 'Emoji', 'member', 1), ('\u{e000}', 'org', 'human', 'bmp', 'bmp', 'BMP', 'member', 1)");
    try db.exec("CREATE TRIGGER fail_second_group_member BEFORE INSERT ON channel_members WHEN NEW.member_id = 'b' AND (SELECT name FROM channels WHERE id = NEW.channel_id) = 'Rollback' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Context = struct {
        arena: Allocator,
        io: std.Io,
        member_ids: []const []const u8,
        fn create(ctx: @This(), transaction_db: sqlite.Db) Error!ChannelView {
            return createGroup(transaction_db, ctx.io, ctx.arena, "org", "Planning", ctx.member_ids, "a");
        }
        fn open(ctx: @This(), transaction_db: sqlite.Db) Error!ChannelView {
            return openDm(transaction_db, ctx.io, ctx.arena, ctx.member_ids[0], ctx.member_ids[1]);
        }
    };
    try testing.expectError(error.MemberNotInOrg, db.transaction(Context{ .arena = arena, .io = testing.io, .member_ids = &.{"outsider"} }, Context.create));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM channels WHERE kind = 'group'", &.{}));
    try testing.expectError(error.Constraint, db.transaction(Context{ .arena = arena, .io = testing.io, .member_ids = &.{"b"} }, struct {
        fn create(ctx: Context, transaction_db: sqlite.Db) Error!ChannelView {
            return createGroup(transaction_db, ctx.io, ctx.arena, "org", "Rollback", ctx.member_ids, "a");
        }
    }.create));
    try testing.expect(!try codes.exists(db, "SELECT 1 FROM channels WHERE name = 'Rollback'", &.{}));
    const group = try db.transaction(Context{ .arena = arena, .io = testing.io, .member_ids = &.{ "a", "b", "b" } }, Context.create);
    try testing.expectEqual(@as(i64, 2), blk: {
        const count = try codes.prepared(db, "SELECT COUNT(*) FROM channel_members WHERE channel_id = ?", &.{.{ .text = group.id }});
        defer count.finalize();
        if (!try count.step()) return error.CorruptRow;
        break :blk count.int(0);
    });
    const first = try db.transaction(Context{ .arena = arena, .io = testing.io, .member_ids = &.{ "a", "b" } }, Context.open);
    const reversed = try db.transaction(Context{ .arena = arena, .io = testing.io, .member_ids = &.{ "b", "a" } }, Context.open);
    try testing.expectEqualStrings(first.id, reversed.id);
    try testing.expectEqualStrings("alpha, beta", reversed.name);
    const unicode = try db.transaction(Context{ .arena = arena, .io = testing.io, .member_ids = &.{ "\u{e000}", "😀" } }, Context.open);
    const key = try codes.prepared(db, "SELECT dm_key FROM channels WHERE id = ?", &.{.{ .text = unicode.id }});
    defer key.finalize();
    try testing.expect(try key.step());
    try testing.expectEqualStrings("😀:\u{e000}", (try key.text(0)).?);
}

test "chat repo: message posts validate, link eligible members and tasks, hydrate threads, and roll back associations" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &path_buf);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/chat.db", .{path_buf[0..dir_len]});
    defer testing.allocator.free(path);
    const db = try sqlite.Db.open(testing.allocator, path);
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec("INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1), ('grantee', 'grantee', 'Grantee', 2), ('outside', 'outside', 'Outside', 3); INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('author', 'org', 'human', 'same_user', 'author', 'Author', 'member', 1), ('alpha', 'org', 'human', 'alpha', 'alpha', 'Alpha', 'member', 1), ('own_dup', 'org', 'human', 'own_dup', 'dup', 'Own duplicate', 'viewer', 1), ('grant_reader', 'grantee', 'human', 'grant_reader', 'reader', 'Grant reader', 'viewer', 1), ('grant_dup', 'grantee', 'human', 'grant_dup', 'dup', 'Grant duplicate', 'member', 1), ('outsider', 'outside', 'human', 'same_user', 'outsider', 'Outsider', 'member', 1); UPDATE members SET paused = 1 WHERE id = 'grant_reader'; INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('p', 'org', 'P', 'Project P', 1), ('p2', 'org', 'P2', 'Project P2', 2), ('gp', 'grantee', 'GP', 'Grantee project', 3); INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES ('grant', 'p', 'grantee', 'read', 'author', 1); INSERT INTO channels (id, org_id, kind, name, project_id, created_at) VALUES ('channel', 'org', 'project', 'Project channel', 'p', 1), ('foreign', 'org', 'org', 'Other channel', NULL, 1); INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at) VALUES ('task_p', 'org', 'p', 1, 'Task P', 'todo', 1, 'author', 1, 1), ('task_p2', 'org', 'p2', 2, 'Task P2', 'todo', 2, 'author', 1, 1), ('task_grantee', 'grantee', 'gp', 1, 'Grantee task', 'todo', 3, 'grant_reader', 1, 1)");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Counts = struct {
        messages: i64,
        mentions: i64,
        tasks: i64,
        fn read(count_db: sqlite.Db) !@This() {
            const stmt = try count_db.prepare("SELECT (SELECT COUNT(*) FROM messages), (SELECT COUNT(*) FROM message_mentions), (SELECT COUNT(*) FROM message_tasks)");
            defer stmt.finalize();
            if (!try stmt.step()) return error.Step;
            return .{ .messages = stmt.int(0), .mentions = stmt.int(1), .tasks = stmt.int(2) };
        }
    };
    const Context = struct {
        arena: Allocator,
        io: std.Io,
        channel_id: []const u8,
        body: []const u8,
        thread_root_id: ?[]const u8 = null,
        author_id: []const u8 = "author",
        fn post(ctx: @This(), transaction_db: sqlite.Db) Error!MessageView {
            return postMessageInTx(transaction_db, ctx.io, ctx.arena, .{ .channel_id = ctx.channel_id, .author_id = ctx.author_id, .body = ctx.body, .thread_root_id = ctx.thread_root_id });
        }
        fn postWithDeferredFailure(ctx: @This(), transaction_db: sqlite.Db) Error!MessageView {
            const message = try post(ctx, transaction_db);
            try transaction_db.exec("INSERT INTO commit_fixture_child (parent_id) VALUES ('missing')");
            return message;
        }
    };

    const root = try db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "channel", .body = "@reader @dup #1 #2" }, Context.post);
    try testing.expectEqual(@as(i64, 0), root.replyCount);
    try testing.expectEqual(@as(usize, 1), root.mentions.len);
    try testing.expectEqualStrings("grant_reader", root.mentions[0]);
    try testing.expectEqual(@as(usize, 1), root.taskIds.len);
    try testing.expectEqualStrings("task_p", root.taskIds[0]);
    try testing.expectEqual(@as(i64, 1), root.tasks[0].number);
    try testing.expectEqualStrings("p", root.tasks[0].projectId);
    const hidden = (try getMessage(db, arena, root.id, "outsider")).?;
    try testing.expectEqualStrings(root.id, hidden.id);
    try testing.expectEqualStrings(root.authorId.?, hidden.authorId.?);
    try testing.expectEqual(@as(usize, 0), hidden.taskIds.len);
    try testing.expectEqual(@as(usize, 1), hidden.mentions.len);
    try testing.expectEqualStrings("grant_reader", hidden.mentions[0]);

    const writer_db = try sqlite.Db.open(testing.allocator, path);
    defer writer_db.close();
    try writer_db.begin();
    try testing.expectError(error.NoWriteAccess, validatePost(db, arena, .{ .channel_id = "channel", .author_id = "grant_reader", .body = "bad" }));
    try writer_db.rollback();

    const reply = try db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "channel", .body = "reply", .thread_root_id = root.id }, Context.post);
    try testing.expectEqualStrings(root.id, reply.threadRootId.?);
    try testing.expectEqual(@as(i64, 1), (try getMessage(db, arena, root.id, "author")).?.replyCount);
    try testing.expectError(error.BadThreadRoot, db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "channel", .body = "bad", .thread_root_id = "missing" }, Context.post));
    try testing.expectError(error.BadThreadRoot, db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "foreign", .body = "bad", .thread_root_id = root.id }, Context.post));
    try testing.expectError(error.ReplyToReply, db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "channel", .body = "bad", .thread_root_id = reply.id }, Context.post));
    try testing.expectError(error.NoWriteAccess, db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "channel", .body = "bad", .author_id = "grant_reader" }, Context.post));
    try testing.expectError(error.NotInTransaction, postMessageInTx(db, testing.io, arena, .{ .channel_id = "channel", .author_id = "author", .body = "bad" }));

    try db.exec("CREATE TRIGGER fail_second_chat_mention BEFORE INSERT ON message_mentions WHEN NEW.member_id = 'grant_reader' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END");
    const before_association_failure = try Counts.read(db);
    try testing.expectError(error.Constraint, db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "channel", .body = "rollback @alpha @reader" }, Context.post));
    try testing.expectEqualDeep(before_association_failure, try Counts.read(db));

    try db.exec("CREATE TABLE commit_fixture_parent (id TEXT PRIMARY KEY) STRICT; CREATE TABLE commit_fixture_child (parent_id TEXT REFERENCES commit_fixture_parent(id) DEFERRABLE INITIALLY DEFERRED) STRICT");
    const before_commit_failure = try Counts.read(db);
    try testing.expectError(error.Constraint, db.transaction(Context{ .arena = arena, .io = testing.io, .channel_id = "channel", .body = "commit failure @alpha #1" }, Context.postWithDeferredFailure));
    try testing.expectEqualDeep(before_commit_failure, try Counts.read(db));

    try validateMessageBody("🙂");
    const exact_limit = try arena.alloc(u8, 8000);
    @memset(exact_limit, 'a');
    try validateMessageBody(exact_limit);
    try testing.expectError(error.BadMessageBody, validateMessageBody(""));
    const too_long = try arena.alloc(u8, 8001 * 4);
    var cursor: usize = 0;
    for (0..8001) |_| {
        @memcpy(too_long[cursor .. cursor + 4], "🙂");
        cursor += 4;
    }
    try testing.expectError(error.BadMessageBody, validateMessageBody(too_long));
}

test {
    _ = @import("parse.zig");
    _ = @import("channels.zig");
    _ = @import("routes.zig");
}
