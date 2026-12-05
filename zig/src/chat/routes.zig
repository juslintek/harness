const std = @import("std");
const httpz = @import("httpz");
const repo = @import("repo.zig");
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const parity = @import("../parity.zig");
const migrate = @import("../db/migrate.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const Allocator = std.mem.Allocator;

const Scope = union(enum) { missing, found: []const u8 };
const Args = struct { arena: Allocator, user_id: []const u8, id: []const u8, req: *httpz.Request };
const ListArgs = struct { arena: Allocator, user_id: []const u8, slug: []const u8 };
const ReadResult = union(enum) { missing, invalid_query, channels: []repo.ChannelView, members: []repo.ChatMember, messages: []repo.MessageView };
const MarkResult = union(enum) { missing, marked };

fn scope(db: anytype, arena: Allocator, user_id: []const u8, channel_id: []const u8) anyerror!Scope {
    const channel = try repo.getChannel(db, arena, channel_id) orelse return .missing;
    const member = if (channel.kind == .project) blk: {
        const project_id = channel.projectId orelse return error.CorruptRow;
        const found = try access.projectMember(db, arena, user_id, project_id) orelse return .missing;
        break :blk found.member;
    } else try orgs.memberForUser(db, arena, channel.orgId, user_id) orelse return .missing;
    if (try repo.channelAccess(db, arena, member.id, channel_id) == .none) return .missing;
    return .{ .found = member.id };
}

fn decodeQuery(arena: Allocator, raw: []const u8) anyerror![]const u8 {
    const spaced = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    return middleware.percentDecode(arena, spaced);
}
fn validId(value: []const u8) bool {
    const n = parity.codePoints(value) catch return false;
    return n > 0 and n <= 64;
}
fn validBefore(value: []const u8) bool {
    const colon = std.mem.findScalar(u8, value, ':');
    const number = value[0 .. colon orelse value.len];
    if (number.len == 0 or number.len > 16 or number[0] == '0') return false;
    for (number) |ch| if (!std.ascii.isDigit(ch)) return false;
    if (colon) |index| {
        const id = value[index + 1 ..];
        if (id.len == 0 or id.len > 64) return false;
        for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}
fn parseQuery(req: *httpz.Request, arena: Allocator) anyerror!repo.MessageQuery {
    var before: ?[]const u8 = null;
    var thread: ?[]const u8 = null;
    var limit_text: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, req.url.query, '&');
    while (pairs.next()) |pair| {
        const equal = std.mem.findScalar(u8, pair, '=');
        const key = try decodeQuery(arena, pair[0 .. equal orelse pair.len]);
        if (key.len == 0) continue;
        const value = try decodeQuery(arena, if (equal) |at| pair[at + 1 ..] else "");
        if (std.mem.eql(u8, key, "before")) {
            if (before == null) before = value;
        } else if (std.mem.eql(u8, key, "thread")) {
            if (thread == null) thread = value;
        } else if (std.mem.eql(u8, key, "limit")) {
            if (limit_text == null) limit_text = value;
        } else return error.InvalidQuery;
    }
    var parsed = repo.MessageQuery{};
    if (before) |value| {
        if (!validBefore(value)) return error.InvalidQuery;
        const colon = std.mem.findScalar(u8, value, ':');
        const n = parity.jsNumber(value[0 .. colon orelse value.len]);
        parsed.before = @intFromFloat(n);
        if (colon) |at| parsed.before_id = value[at + 1 ..];
    }
    if (thread) |value| {
        if (!validId(value)) return error.InvalidQuery;
        parsed.thread = value;
    }
    if (limit_text) |value| {
        const number = parity.jsNumber(value);
        if (!std.math.isFinite(number) or number < 1 or number > 200 or number != @floor(number)) return error.InvalidQuery;
        parsed.limit = @intFromFloat(number);
    }
    return parsed;
}

fn listLocked(db: anytype, request: ListArgs) anyerror!ReadResult {
    const org = try orgs.orgBySlug(db, request.arena, request.slug) orelse return .missing;
    const rows = try repo.listChannels(db, request.arena, request.user_id, org.id) orelse return .missing;
    return .{ .channels = rows };
}
fn membersLocked(db: anytype, request: Args) anyerror!ReadResult {
    switch (try scope(db, request.arena, request.user_id, request.id)) {
        .missing => return .missing,
        .found => {},
    }
    return .{ .members = try repo.channelMembers(db, request.arena, request.id) orelse return .missing };
}
fn messagesLocked(db: anytype, request: Args) anyerror!ReadResult {
    const reader_id = switch (try scope(db, request.arena, request.user_id, request.id)) {
        .missing => return .missing,
        .found => |id| id,
    };
    const query = parseQuery(request.req, request.arena) catch |err| switch (err) {
        error.InvalidQuery => return .invalid_query,
        else => return err,
    };
    return .{ .messages = try repo.queryMessages(db, request.arena, request.id, reader_id, query) };
}
const MarkArgs = struct { arena: Allocator, user_id: []const u8, id: []const u8, io: std.Io };
const MarkTransaction = struct { request: MarkArgs, timestamp: i64 };
fn markTransaction(transaction: MarkTransaction, db: anytype) anyerror!MarkResult {
    const request = transaction.request;
    const member_id = switch (try scope(db, request.arena, request.user_id, request.id)) {
        .missing => return .missing,
        .found => |id| id,
    };
    try repo.setLastRead(db, request.id, member_id, transaction.timestamp);
    return .marked;
}
fn markLocked(db: anytype, request: MarkArgs) anyerror!MarkResult {
    switch (try scope(db, request.arena, request.user_id, request.id)) {
        .missing => return .missing,
        .found => {},
    }
    const transaction = MarkTransaction{ .request = request, .timestamp = ids.nowMs(request.io) };
    return db.transaction(transaction, markTransaction);
}
fn respond(call: *routes.Call, result: anyerror!ReadResult) !void {
    const value = result catch |err| {
        const mapped = headers.mapError(err);
        return headers.sendError(call.res, mapped.status, mapped.message);
    };
    switch (value) {
        .missing => return headers.sendNotFoundJson(call.res),
        .invalid_query => return headers.sendError(call.res, 400, "invalid query"),
        .channels => |rows| try headers.sendJson(call.res, rows),
        .members => |rows| try headers.sendJson(call.res, rows),
        .messages => |rows| try headers.sendJson(call.res, rows),
    }
}
fn args(call: *routes.Call) anyerror!Args {
    const actor = call.actor orelse return error.Unauthorized;
    return .{ .arena = call.res.arena, .user_id = actor.user_id, .id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse ""), .req = call.req };
}
fn listArgs(call: *routes.Call) anyerror!ListArgs {
    const actor = call.actor orelse return error.Unauthorized;
    return .{ .arena = call.res.arena, .user_id = actor.user_id, .slug = try middleware.percentDecode(call.res.arena, call.req.param("org") orelse "") };
}
const LockedList = struct { request: ListArgs };
fn listFn(db: anytype, request: LockedList) anyerror!ReadResult {
    return listLocked(db, request.request);
}
const Locked = struct { request: Args, op: enum { members, messages } };
fn readFn(db: anytype, request: Locked) anyerror!ReadResult {
    return switch (request.op) {
        .members => membersLocked(db, request.request),
        .messages => messagesLocked(db, request.request),
    };
}
pub fn list(call: *routes.Call) anyerror!void {
    const request = listArgs(call) catch |err| return respond(call, err);
    return respond(call, codes.run(call.services.app, LockedList{ .request = request }, listFn));
}
pub fn members(call: *routes.Call) anyerror!void {
    const request = args(call) catch |err| return respond(call, err);
    return respond(call, codes.run(call.services.app, Locked{ .request = request, .op = .members }, readFn));
}
pub fn messages(call: *routes.Call) anyerror!void {
    const request = args(call) catch |err| return respond(call, err);
    return respond(call, codes.run(call.services.app, Locked{ .request = request, .op = .messages }, readFn));
}
pub fn markRead(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const request = MarkArgs{
        .arena = call.res.arena,
        .user_id = actor.user_id,
        .id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse ""),
        .io = call.services.app.io,
    };
    const value = codes.run(call.services.app, request, markLocked) catch |err| {
        const mapped = headers.mapError(err);
        return headers.sendError(call.res, mapped.status, mapped.message);
    };
    switch (value) {
        .missing => return headers.sendNotFoundJson(call.res),
        .marked => try headers.sendJson(call.res, .{ .ok = true }),
    }
}

test "chat: before cursor follows the bounded timestamp and id pattern" {
    try std.testing.expect(validBefore("1"));
    try std.testing.expect(validBefore("9999999999999999:msg_a-1"));
    try std.testing.expect(!validBefore("0"));
    try std.testing.expect(!validBefore("01"));
    try std.testing.expect(!validBefore("10000000000000000"));
    try std.testing.expect(!validBefore("12:has.dot"));

    const db = try sqlite.Db.open(std.testing.allocator, ":memory:");
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec("INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1); INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('member', 'org', 'human', 'user', 'reader', 'Reader', 'member', 1); INSERT INTO channels (id, org_id, kind, name, created_at) VALUES ('channel', 'org', 'org', 'general', 1); INSERT INTO messages (id, channel_id, author_id, body, created_at) VALUES ('msg_a', 'channel', 'member', 'a', 100), ('msg_b', 'channel', 'member', 'b', 101), ('msg_c', 'channel', 'member', 'c', 101)");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const page = try repo.queryMessages(db, arena.allocator(), "channel", "member", .{ .limit = 2 });
    try std.testing.expectEqual(@as(usize, 2), page.len);
    try std.testing.expectEqualStrings("msg_b", page[0].id);
    try std.testing.expectEqualStrings("msg_c", page[1].id);
    const older = try repo.queryMessages(db, arena.allocator(), "channel", "member", .{ .before = 101, .before_id = "msg_b", .limit = 2 });
    try std.testing.expectEqual(@as(usize, 1), older.len);
    try std.testing.expectEqualStrings("msg_a", older[0].id);
}
