const std = @import("std");
const httpz = @import("httpz");
const repo = @import("repo.zig");
const access = @import("../orgs/access.zig");
const orgs = @import("../orgs/repo.zig");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const parity = @import("../parity.zig");
const json = @import("../json.zig");
const migrate = @import("../db/migrate.zig");
const sqlite = @import("../db/sqlite.zig");
const fail = @import("../orgs/fail.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const topics = @import("../realtime/topics.zig");
const app_mod = @import("../app.zig");
const heartbeat = @import("../heartbeat/triggers.zig");
const Hub = @import("../realtime/hub.zig").Hub;
const Allocator = std.mem.Allocator;

const Scope = union(enum) { missing, found: []const u8 };
const Args = struct { arena: Allocator, user_id: []const u8, id: []const u8, req: *httpz.Request };
const ListArgs = struct { arena: Allocator, user_id: []const u8, slug: []const u8 };
const ReadResult = union(enum) { missing, invalid_query, channels: []repo.ChannelView, members: []repo.ChatMember, messages: []repo.MessageView };
const MarkResult = union(enum) { missing, marked };
const ConversationScopeData = struct { org_id: []const u8, member_id: []const u8 };
const ConversationScope = union(enum) { missing, forbidden, found: ConversationScopeData };
const GroupBody = struct { name: []const u8, member_ids: []const []const u8 };
const DmBody = struct { member_id: []const u8 };

fn conversationScope(db: anytype, arena: Allocator, user_id: []const u8, slug: []const u8) anyerror!ConversationScope {
    const org = try orgs.orgBySlug(db, arena, slug) orelse return .missing;
    const member = try orgs.memberForUser(db, arena, org.id, user_id) orelse return .missing;
    if (!member.role.atLeast(.member)) return .forbidden;
    return .{ .found = .{ .org_id = org.id, .member_id = member.id } };
}

fn stringValue(value: std.json.Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn objectBody(req: *httpz.Request, allowed: []const []const u8) error{ InvalidBody, OutOfMemory }!std.json.ObjectMap {
    const body = req.body() orelse return error.InvalidBody;
    const normalized = try parity.normalizeJsonSurrogates(req.arena, body);
    const value = std.json.parseFromSliceLeaky(std.json.Value, req.arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBody,
    };
    const object = switch (value) {
        .object => |map| map,
        else => return error.InvalidBody,
    };
    var it = object.iterator();
    while (it.next()) |entry| {
        var known = false;
        for (allowed) |key| if (std.mem.eql(u8, entry.key_ptr.*, key)) {
            known = true;
            break;
        };
        if (!known) return error.InvalidBody;
    }
    return object;
}

fn parseGroup(req: *httpz.Request) error{ InvalidBody, OutOfMemory }!GroupBody {
    const object = try objectBody(req, &.{ "name", "memberIds" });
    const name = parity.jsTrim(stringValue(object.get("name") orelse return error.InvalidBody) orelse return error.InvalidBody);
    const points = parity.codePoints(name) catch return error.InvalidBody;
    if (points == 0 or points > 80) return error.InvalidBody;
    const member_values = switch (object.get("memberIds") orelse return error.InvalidBody) {
        .array => |values| values,
        else => return error.InvalidBody,
    };
    if (member_values.items.len > 200) return error.InvalidBody;
    const member_ids = try req.arena.alloc([]const u8, member_values.items.len);
    for (member_values.items, 0..) |value, index| {
        const member_id = stringValue(value) orelse return error.InvalidBody;
        if (!validId(member_id)) return error.InvalidBody;
        member_ids[index] = member_id;
    }
    return .{ .name = name, .member_ids = member_ids };
}

fn parseDm(req: *httpz.Request) error{ InvalidBody, OutOfMemory }!DmBody {
    const object = try objectBody(req, &.{"memberId"});
    const member_id = stringValue(object.get("memberId") orelse return error.InvalidBody) orelse return error.InvalidBody;
    if (!validId(member_id)) return error.InvalidBody;
    return .{ .member_id = member_id };
}

fn sendChatError(call: *routes.Call, err: anyerror) !void {
    if (err == error.Conflict) return headers.sendError(call.res, 409, "conflict");
    if (err == error.Invalid) return headers.sendError(call.res, 400, "invalid");
    const status: u16 = switch (err) {
        error.BadGroupName, error.MemberNotInOrg, error.DmNeedsTwoMembers, error.MembersDifferentOrgs => 400,
        else => headers.mapError(err).status,
    };
    const message: []const u8 = switch (err) {
        error.BadGroupName => "bad group name",
        error.MemberNotInOrg => "member not in org",
        error.DmNeedsTwoMembers => "dm needs two members",
        error.MembersDifferentOrgs => "members in different orgs",
        else => return headers.sendError(call.res, status, headers.mapError(err).message),
    };
    call.res.status = status;
    try headers.sendJson(call.res, .{ .@"error" = "invalid", .message = message });
}

fn scopeResponse(call: *routes.Call, value: ConversationScope) !?ConversationScopeData {
    return switch (value) {
        .missing => {
            try headers.sendNotFoundJson(call.res);
            return null;
        },
        .forbidden => {
            try headers.sendError(call.res, 403, "forbidden");
            return null;
        },
        .found => |found| found,
    };
}

const ScopeRequest = struct { arena: Allocator, user_id: []const u8, slug: []const u8 };
fn scopeRequest(call: *routes.Call) anyerror!ScopeRequest {
    const actor = call.actor orelse return error.Unauthorized;
    const slug = try middleware.percentDecode(call.res.arena, call.req.param("org") orelse "");
    return .{ .arena = call.res.arena, .user_id = actor.user_id, .slug = slug };
}
fn scopeFn(db: anytype, request: ScopeRequest) anyerror!ConversationScope {
    return conversationScope(db, request.arena, request.user_id, request.slug);
}

const ConversationWriteResult = union(enum) { missing, forbidden, channel: repo.ChannelView };
const GroupCheckResult = enum { missing, forbidden, valid };
const GroupCheck = struct { scope: ScopeRequest, body: GroupBody };
fn groupCheck(db: anytype, check: GroupCheck) anyerror!GroupCheckResult {
    const access_result = try conversationScope(db, check.scope.arena, check.scope.user_id, check.scope.slug);
    const found = switch (access_result) {
        .missing => return .missing,
        .forbidden => return .forbidden,
        .found => |value| value,
    };
    try repo.validateGroup(db, check.scope.arena, found.org_id, check.body.name, check.body.member_ids, found.member_id);
    return .valid;
}
const DmCheckResult = union(enum) { missing, forbidden, new, existing: repo.ChannelView };
const DmCheck = struct { scope: ScopeRequest, body: DmBody };
fn dmCheck(db: anytype, check: DmCheck) anyerror!DmCheckResult {
    const access_result = try conversationScope(db, check.scope.arena, check.scope.user_id, check.scope.slug);
    const found = switch (access_result) {
        .missing => return .missing,
        .forbidden => return .forbidden,
        .found => |value| value,
    };
    return .{ .existing = try repo.existingDm(db, check.scope.arena, found.member_id, check.body.member_id) orelse return .new };
}
const GroupWrite = struct { scope: ScopeRequest, io: std.Io, body: GroupBody };
fn groupWrite(db: anytype, request: GroupWrite) anyerror!ConversationWriteResult {
    const access_result = try conversationScope(db, request.scope.arena, request.scope.user_id, request.scope.slug);
    const found = switch (access_result) {
        .missing => return .missing,
        .forbidden => return .forbidden,
        .found => |value| value,
    };
    const channel = try repo.createGroup(db, request.io, request.scope.arena, found.org_id, request.body.name, request.body.member_ids, found.member_id);
    return .{ .channel = channel };
}
const DmWrite = struct { scope: ScopeRequest, io: std.Io, body: DmBody };
fn dmWrite(db: anytype, request: DmWrite) anyerror!ConversationWriteResult {
    const access_result = try conversationScope(db, request.scope.arena, request.scope.user_id, request.scope.slug);
    const found = switch (access_result) {
        .missing => return .missing,
        .forbidden => return .forbidden,
        .found => |value| value,
    };
    const channel = try repo.openDm(db, request.io, request.scope.arena, found.member_id, request.body.member_id);
    return .{ .channel = channel };
}

fn sendWriteResult(call: *routes.Call, result: ConversationWriteResult, status: u16) !void {
    switch (result) {
        .missing => try headers.sendNotFoundJson(call.res),
        .forbidden => try headers.sendError(call.res, 403, "forbidden"),
        .channel => |channel| {
            call.res.status = status;
            try headers.sendJson(call.res, channel);
        },
    }
}

fn preflight(call: *routes.Call) anyerror!?ScopeRequest {
    const request = scopeRequest(call) catch |err| {
        const mapped = headers.mapError(err);
        try headers.sendError(call.res, mapped.status, mapped.message);
        return null;
    };
    const value = codes.run(call.services.app, request, scopeFn) catch |err| {
        const mapped = headers.mapError(err);
        try headers.sendError(call.res, mapped.status, mapped.message);
        return null;
    };
    if (try scopeResponse(call, value) == null) return null;
    return request;
}

pub fn createGroup(call: *routes.Call) anyerror!void {
    const request = (try preflight(call)) orelse return;
    const body = parseGroup(call.req) catch |err| switch (err) {
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        else => return err,
    };
    const checked = codes.run(call.services.app, GroupCheck{ .scope = request, .body = body }, groupCheck) catch |err| return sendChatError(call, err);
    switch (checked) {
        .missing => return headers.sendNotFoundJson(call.res),
        .forbidden => return headers.sendError(call.res, 403, "forbidden"),
        .valid => {},
    }
    const write = GroupWrite{ .scope = request, .io = call.services.app.io, .body = body };
    const result = fail.inTx(call.services.app, write, groupWrite) catch |err| return sendChatError(call, err);
    return sendWriteResult(call, result, 201);
}

pub fn openDm(call: *routes.Call) anyerror!void {
    const request = (try preflight(call)) orelse return;
    const body = parseDm(call.req) catch |err| switch (err) {
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        else => return err,
    };
    const checked = codes.run(call.services.app, DmCheck{ .scope = request, .body = body }, dmCheck) catch |err| return sendChatError(call, err);
    switch (checked) {
        .missing => return headers.sendNotFoundJson(call.res),
        .forbidden => return headers.sendError(call.res, 403, "forbidden"),
        .existing => |channel| return sendWriteResult(call, .{ .channel = channel }, 200),
        .new => {},
    }
    const write = DmWrite{ .scope = request, .io = call.services.app.io, .body = body };
    const result = fail.inTx(call.services.app, write, dmWrite) catch |err| return sendChatError(call, err);
    return sendWriteResult(call, result, 200);
}

const ChannelScope = struct { channel: repo.ChannelView, member_id: []const u8, permission: repo.Permission };

fn channelScope(db: sqlite.Db, arena: Allocator, user_id: []const u8, channel_id: []const u8) anyerror!?ChannelScope {
    const channel = try repo.getChannel(db, arena, channel_id) orelse return null;
    if (channel.kind == .project) {
        const project_id = channel.projectId orelse return error.CorruptRow;
        const found = try access.projectReplicaMember(db, arena, user_id, project_id) orelse return null;
        return .{
            .channel = channel,
            .member_id = found.member.id,
            .permission = if (found.access == .read) .read else .write,
        };
    }
    const member = try orgs.memberForUser(db, arena, channel.orgId, user_id) orelse return null;
    const permission = try repo.channelAccess(db, arena, member.id, channel_id);
    if (permission == .none) return null;
    return .{ .channel = channel, .member_id = member.id, .permission = permission };
}

fn scope(db: sqlite.Db, arena: Allocator, user_id: []const u8, channel_id: []const u8) anyerror!Scope {
    const found = try channelScope(db, arena, user_id, channel_id) orelse return .missing;
    return .{ .found = found.member_id };
}

fn scopeForPost(db: sqlite.Db, request: Args) anyerror!ChannelScope {
    const found = try channelScope(db, request.arena, request.user_id, request.id) orelse return error.HiddenChannel;
    if (found.permission != .write) return error.ReadOnlyChannel;
    return found;
}

const PostBody = struct { body: []const u8, thread_root_id: ?[]const u8 };
fn parsePost(req: *httpz.Request) error{ InvalidBody, OutOfMemory }!PostBody {
    const object = try objectBody(req, &.{ "body", "threadRootId" });
    const body = stringValue(object.get("body") orelse return error.InvalidBody) orelse return error.InvalidBody;
    repo.validateMessageBody(body) catch return error.InvalidBody;
    const thread = if (object.get("threadRootId")) |value| stringValue(value) orelse return error.InvalidBody else null;
    if (thread) |id| if (!validId(id)) return error.InvalidBody;
    return .{ .body = body, .thread_root_id = thread };
}

const PostWrite = struct { request: Args, body: PostBody, io: std.Io };
fn writePost(db: sqlite.Db, write: PostWrite) anyerror!repo.MessagePosted {
    const found = try scopeForPost(db, write.request);
    const message = try repo.postMessageInTx(db, write.io, write.request.arena, .{
        .channel_id = found.channel.id,
        .author_id = found.member_id,
        .body = write.body.body,
        .thread_root_id = write.body.thread_root_id,
    });
    return .{ .channel = found.channel, .message = message };
}

fn writePostTransaction(write: PostWrite, db: sqlite.Db) anyerror!repo.MessagePosted {
    return writePost(db, write) catch |err| return fail.classify(db, err);
}

fn writePostLocked(write: *const PostWrite, state: *app_mod.State) anyerror!repo.MessagePosted {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    const event = try db.transaction(write.*, writePostTransaction);
    heartbeat.recordChatPostedLocked(db, write.request.arena, state, event) catch |err| {
        std.log.err("chat heartbeat effect recording failed: {t}", .{err});
    };
    return event;
}

fn sendPostError(call: *routes.Call, err: anyerror) !void {
    const detail: struct { status: u16, code: []const u8, message: []const u8 } = switch (err) {
        error.HiddenChannel => return headers.sendNotFoundJson(call.res),
        error.ReadOnlyChannel => return headers.sendError(call.res, 403, "forbidden"),
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        error.BadThreadRoot => .{ .status = 400, .code = "invalid", .message = "bad thread root" },
        error.ReplyToReply => .{ .status = 400, .code = "invalid", .message = "cannot reply to a reply" },
        error.BadMessageBody => .{ .status = 400, .code = "invalid", .message = "body must be 1 to 8000 characters" },
        error.ChannelNotFound => .{ .status = 404, .code = "not_found", .message = "channel not found" },
        error.NoWriteAccess => .{ .status = 403, .code = "forbidden", .message = "no write access" },
        else => return sendChatError(call, err),
    };
    call.res.status = detail.status;
    try headers.sendJson(call.res, .{ .@"error" = detail.code, .message = detail.message });
}

const Audience = union(enum) { org_topics: []const []const u8, user_ids: []const []const u8 };
const AudienceArgs = struct { arena: Allocator, channel: repo.ChannelView };
fn nudgeAudience(db: sqlite.Db, audience: AudienceArgs) anyerror!Audience {
    const channel = audience.channel;
    const arena = audience.arena;
    var recipient_ids: std.ArrayList([]const u8) = .empty;
    if (channel.kind == .dm or channel.kind == .group) {
        const stmt = try codes.prepared(db, "SELECT m.user_id FROM channel_members cm JOIN members m ON m.id = cm.member_id WHERE cm.channel_id = ? AND m.org_id = ? AND m.user_id IS NOT NULL", &.{ .{ .text = channel.id }, .{ .text = channel.orgId } });
        defer stmt.finalize();
        while (try stmt.step()) try recipient_ids.append(arena, try stmt.textAlloc(arena, 0) orelse return error.CorruptRow);
        return .{ .user_ids = recipient_ids.items };
    }
    if (channel.projectId) |project_id| {
        const project = try orgs.projectById(db, arena, project_id) orelse return .{ .org_topics = &.{} };
        try recipient_ids.append(arena, try std.fmt.allocPrint(arena, "org:{s}", .{project.orgId}));
        const stmt = try codes.prepared(db, "SELECT org_id FROM grants WHERE project_id = ?", &.{.{ .text = project_id }});
        defer stmt.finalize();
        while (try stmt.step()) {
            const org_id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow;
            try recipient_ids.append(arena, try std.fmt.allocPrint(arena, "org:{s}", .{org_id}));
        }
    } else {
        try recipient_ids.append(arena, try std.fmt.allocPrint(arena, "org:{s}", .{channel.orgId}));
    }
    return .{ .org_topics = recipient_ids.items };
}

fn matchesPrivateAudience(user_ids: []const []const u8, connection: topics.Info) bool {
    if (!std.mem.startsWith(u8, connection.topic, "org:")) return false;
    for (user_ids) |id| if (std.mem.eql(u8, id, connection.user_id)) return true;
    return false;
}

pub fn dispatchPosted(app: *app_mod.App, arena: Allocator, maybe_hub: ?*Hub, event: repo.MessagePosted) void {
    const hub = maybe_hub orelse return;
    // Snapshot recipients under the app lock before acquiring the socket registry lock.
    const audience = codes.run(app, AudienceArgs{ .arena = arena, .channel = event.channel }, nudgeAudience) catch |err| {
        std.log.warn("chat nudge audience failed: {t}", .{err});
        return;
    };
    const nudge: topics.Nudge = .{ .chat = .{
        .channel_id = event.channel.id,
        .message_id = event.message.id,
        .thread_root_id = event.message.threadRootId,
    } };
    switch (audience) {
        .user_ids => |user_ids| _ = hub.registry.publishWhere(user_ids, matchesPrivateAudience, nudge) catch |err| {
            std.log.warn("chat nudge publish failed: {t}", .{err});
            return;
        },
        .org_topics => |org_topics| for (org_topics) |topic| {
            _ = hub.registry.publish(topic, nudge) catch |err| {
                std.log.warn("chat nudge publish failed: {t}", .{err});
                continue;
            };
        },
    }
}

pub fn postMessage(call: *routes.Call) anyerror!void {
    const request = args(call) catch |err| return sendPostError(call, err);
    _ = codes.run(call.services.app, request, scopeForPost) catch |err| return sendPostError(call, err);
    const body = parsePost(call.req) catch |err| return sendPostError(call, err);
    const write = PostWrite{ .request = request, .body = body, .io = call.services.app.io };
    const event = call.services.app.withLock(&write, writePostLocked) catch |err| return sendPostError(call, err);
    if (call.services.chat_email) |dispatcher| dispatcher.post(call.res.arena, call.origin, event);
    dispatchPosted(call.services.app, call.res.arena, call.services.hub, event);
    call.res.status = 201;
    try headers.sendJson(call.res, event.message);
}

const EditWrite = struct { request: Args, message_id: []const u8, body: []const u8, io: std.Io };

fn readChannelScope(db: sqlite.Db, request: Args) anyerror!?ChannelScope {
    return channelScope(db, request.arena, request.user_id, request.id);
}

fn writeEdit(db: sqlite.Db, write: EditWrite) anyerror!repo.MessagePosted {
    const found = try readChannelScope(db, write.request) orelse return error.HiddenChannel;
    switch (try repo.messageEditAccess(db, found.channel.id, write.message_id, found.member_id)) {
        .missing => return error.HiddenChannel,
        .forbidden => return error.ReadOnlyChannel,
        .allowed => if (found.permission != .write) return error.ReadOnlyChannel,
    }
    const message = try repo.updateMessageInTx(db, write.request.arena, found.channel, write.message_id, found.member_id, write.body, ids.nowMs(write.io));
    return .{ .channel = found.channel, .message = message };
}

fn parseEdit(req: *httpz.Request) error{ InvalidBody, OutOfMemory }![]const u8 {
    const object = try objectBody(req, &.{"body"});
    const body = stringValue(object.get("body") orelse return error.InvalidBody) orelse return error.InvalidBody;
    repo.validateMessageBody(body) catch return error.InvalidBody;
    return body;
}

pub fn editMessage(call: *routes.Call) anyerror!void {
    const request = args(call) catch |err| return sendPostError(call, err);
    const found = codes.run(call.services.app, request, readChannelScope) catch |err| return sendPostError(call, err);
    if (found == null) return headers.sendNotFoundJson(call.res);
    const body = parseEdit(call.req) catch |err| return sendPostError(call, err);
    const message_id = try middleware.percentDecode(call.res.arena, call.req.param("messageId") orelse "");
    const write = EditWrite{ .request = request, .message_id = message_id, .body = body, .io = call.services.app.io };
    const event = fail.inTx(call.services.app, write, writeEdit) catch |err| return sendPostError(call, err);
    dispatchPosted(call.services.app, call.res.arena, call.services.hub, event);
    try headers.sendJson(call.res, event.message);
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
