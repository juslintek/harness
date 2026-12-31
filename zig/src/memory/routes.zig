const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query_value = @import("../http/query.zig");
const routes = @import("../http/routes.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const clock = @import("../ids.zig");
const repo = @import("repo.zig");
const lesson_repo = @import("lessons.zig");
const lesson_decision = @import("lesson_decide.zig");
const lesson_store = @import("lesson_store.zig");
const create_access = @import("create_access.zig");
const create_store = @import("create_store.zig");
const update_store = @import("update_store.zig");
const update_intent = @import("update_intent.zig");
const copy_note = @import("../federation/copy_note.zig");
const link_resolve = @import("link_resolve.zig");

const Allocator = std.mem.Allocator;
const Request = struct { arena: Allocator, org: []const u8, user_id: []const u8, query: []const u8 };
const QueryKey = enum { q, scope, type, tag, source, project, limit };

fn decodeQuery(arena: Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, raw, '+') == null) return middleware.percentDecode(arena, raw);
    const spaced = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    return middleware.percentDecode(arena, spaced);
}

fn parseQuery(arena: Allocator, query: []const u8) !repo.Query {
    var parsed: repo.Query = .{};
    var seen: std.EnumSet(QueryKey) = .empty;
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        var key_value = std.mem.splitScalar(u8, pair, '=');
        const key = std.meta.stringToEnum(QueryKey, try decodeQuery(arena, key_value.next().?)) orelse continue;
        if (seen.contains(key)) continue;
        seen.insert(key);
        const value = try decodeQuery(arena, key_value.rest());
        const opt = if (value.len == 0) null else value;
        switch (key) {
            .q => parsed.text = value,
            .scope => parsed.scope = std.meta.stringToEnum(repo.Scope, value) orelse return error.InvalidQuery,
            .type => parsed.note_type = std.meta.stringToEnum(repo.NoteType, value) orelse return error.InvalidQuery,
            .tag => parsed.tag = opt,
            .source => parsed.source = opt,
            .project => parsed.project = opt,
            .limit => {
                const limit = parity.jsNumber(value);
                if (!std.math.isFinite(limit) or limit < 1 or limit > 100 or limit != @floor(limit)) return error.InvalidQuery;
                parsed.limit = @intFromFloat(limit);
            },
        }
    }
    return parsed;
}

fn orgMember(db: sqlite.Db, request: Request) !?orgs.MemberRow {
    const org = try orgs.orgBySlug(db, request.arena, request.org) orelse return null;
    return orgs.memberForUser(db, request.arena, org.id, request.user_id);
}

fn visibleOrg(db: sqlite.Db, request: Request) !?[]const u8 {
    const member = try orgMember(db, request) orelse return null;
    return member.orgId;
}

fn listLocked(db: sqlite.Db, request: Request) anyerror!?[]repo.Hit {
    const org_id = try visibleOrg(db, request) orelse return null;
    return try repo.list(db, request.arena, org_id, try parseQuery(request.arena, request.query));
}

fn requestFor(call: *routes.Call, user_id: []const u8) !Request {
    return .{
        .arena = call.res.arena,
        .org = try middleware.percentDecode(call.res.arena, call.req.param("org") orelse ""),
        .user_id = user_id,
        .query = call.req.url.query,
    };
}

pub fn list(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const notes = try codes.run(call.services.app, try requestFor(call, actor.user_id), listLocked);
    try headers.sendJson(call.res, notes orelse return headers.sendNotFoundJson(call.res));
}

fn facetsLocked(db: sqlite.Db, request: Request) anyerror!?[]const u8 {
    const org_id = try visibleOrg(db, request) orelse return null;
    return try repo.facets(db, request.arena, org_id);
}

pub fn facets(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const counts = try codes.run(call.services.app, try requestFor(call, actor.user_id), facetsLocked);
    call.res.body = counts orelse return headers.sendNotFoundJson(call.res);
    call.res.header("content-type", "application/json");
}

const vault = @import("vault.zig");
const redact = @import("../logs/redact.zig").redactSecrets;

const NoteRequest = struct {
    request: Request,
    id: []const u8,
    instance_admin: bool,
};

const Located = struct {
    org: []const u8,
    note: repo.Summary,
    can_write: bool,
    remote: ?copy_note.Target = null,
    pending: ?update_intent.PendingOperation = null,
};

const Lookup = union(enum) {
    missing_org,
    missing_note,
    found: Located,
};

fn noteRequest(call: *routes.Call, actor: routes.Actor) !NoteRequest {
    return .{
        .request = try requestFor(call, actor.user_id),
        .id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse ""),
        .instance_admin = actor.instance_admin,
    };
}

fn locateNote(db: sqlite.Db, args: NoteRequest) !Lookup {
    const member = try orgMember(db, args.request) orelse return .missing_org;
    return locateForMember(db, args, member);
}

fn locateDetail(db: sqlite.Db, args: NoteRequest) !Lookup {
    var result = try locateNote(db, args);
    if (result == .found) result.found.pending = try update_intent.pendingOperation(db, result.found.note.path);
    return result;
}

fn locateForMember(db: sqlite.Db, args: NoteRequest, member: orgs.MemberRow) !Lookup {
    const arena = args.request.arena;
    const org_id = member.orgId;
    const note = try repo.get(db, arena, args.id) orelse return .missing_note;
    const loc = vault.locate(note.path) orelse return .missing_note;
    const visible = switch (loc) {
        .global => true,
        .org => |id| std.mem.eql(u8, org_id, id),
        .project => |p| visible: {
            if (try codes.exists(db, "SELECT 1 FROM projects WHERE id = ? AND home_instance <> ''", &.{.{ .text = p.project }})) {
                if (!std.mem.eql(u8, p.org, note.orgId orelse "") or
                    !std.mem.eql(u8, p.project, note.projectId orelse "")) return .missing_note;
                const target = try copy_note.scope(db, arena, note, member) orelse return .missing_note;
                return .{ .found = .{
                    .org = org_id,
                    .note = note,
                    .can_write = target.can_write,
                    .remote = target,
                } };
            }
            break :visible std.mem.eql(u8, org_id, p.org) and try repo.ownsProject(db, org_id, p.project);
        },
        .agent => |a| std.mem.eql(u8, org_id, a.org),
    };
    if (!visible) return .missing_note;
    return .{ .found = .{
        .org = org_id,
        .note = note,
        .can_write = member.role.atLeast(.member) and (loc != .global or args.instance_admin),
    } };
}

pub const View = struct {
    note: repo.Summary,
    body: []const u8,
    can_write: bool,

    pub fn jsonStringify(view: View, jw: anytype) !void {
        try jw.beginObject();
        try view.note.writeFields(jw);
        try jw.objectField("body");
        try jw.write(view.body);
        try jw.objectField("canWrite");
        try jw.write(view.can_write);
        try jw.endObject();
    }
};

pub fn noteError(call: *routes.Call, status: u16, code: []const u8, message: []const u8) !void {
    call.res.status = status;
    try headers.sendJson(call.res, .{ .@"error" = code, .message = message });
}

fn orgIds(db: sqlite.Db, arena: Allocator) anyerror![][]const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    const stmt = try db.prepare("SELECT id FROM orgs");
    defer stmt.finalize();
    while (try stmt.step()) try ids.append(arena, (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow);
    return ids.toOwnedSlice(arena);
}

pub fn publishMemoryChange(call: *routes.Call, org_id: ?[]const u8) !void {
    const hub = call.services.hub orelse return;
    const arena = call.res.arena;
    const ids: []const []const u8 = if (org_id) |id| &.{id} else try codes.run(call.services.app, arena, orgIds);
    for (ids) |id| {
        const topic = try std.fmt.allocPrint(arena, "org:{s}", .{id});
        _ = try hub.registry.publish(topic, .{ .memory = .{ .org_id = id } });
    }
}

pub fn create(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const request = try requestFor(call, actor.user_id);
    const member = try codes.run(app, request, orgMember) orelse return headers.sendNotFoundJson(call.res);
    if (!member.role.atLeast(.member)) return headers.sendError(call.res, 403, "forbidden");
    const input = create_access.parse(request.arena, call.req.body() orelse "") catch |err| switch (err) {
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        else => return err,
    };
    const made = create_store.create(app, call.services.home, .{
        .arena = request.arena,
        .source = .{ .human = .{ .org_slug = request.org, .actor = actor, .input = input } },
    }, if (call.services.triage) |triage| &triage.client else null) catch |err| switch (err) {
        error.NotFound => return headers.sendNotFoundJson(call.res),
        error.ForbiddenRole => return headers.sendError(call.res, 403, "forbidden"),
        error.InvalidPath, error.InvalidNotePath => return headers.sendError(call.res, 400, "invalid path"),
        error.Forbidden => return noteError(call, 403, "forbidden", "not allowed to write this note"),
        error.RevokedNoteWrite => return noteError(call, 403, "forbidden", "not allowed to write there"),
        error.IntentConflict, error.PathAlreadyExists => return noteError(call, 409, "exists", "note already exists"),
        error.UnsafePath, error.StagingFileChanged, error.PublishedNoteChanged => return noteError(call, 409, "conflict", "note path is unsafe or changed"),
        else => return err,
    };
    publishMemoryChange(call, made.summary.orgId) catch |err| {
        std.log.warn("memory nudge publish failed: {t}", .{err});
    };
    call.res.status = 201;
    try headers.sendJson(call.res, .{
        .note = View{ .note = made.summary, .body = made.body, .can_write = true },
        .redacted = made.redacted,
    });
}

const WriteRequest = struct {
    actor: routes.Actor,
    note: NoteRequest,
    io: std.Io,
    home: []const u8,
    raw: []const u8,

    const Author = struct { member: orgs.MemberRow, admin: bool };

    fn fromCall(call: *routes.Call, raw: []const u8) !WriteRequest {
        const actor = call.actor orelse return error.Unauthorized;
        return .{
            .actor = actor,
            .note = try noteRequest(call, actor),
            .io = call.services.app.io,
            .home = call.services.home,
            .raw = raw,
        };
    }

    fn author(write: WriteRequest, db: sqlite.Db) !Author {
        const admin = try sessions.currentInstanceAdmin(db, write.actor, clock.nowMs(write.io)) orelse return error.Unauthorized;
        const member = try orgMember(db, write.note.request) orelse return error.NotFound;
        if (!member.role.atLeast(.member)) return error.Forbidden;
        return .{ .member = member, .admin = admin };
    }

    fn locate(write: WriteRequest, db: sqlite.Db, writer: Author) !Located {
        var args = write.note;
        args.instance_admin = writer.admin;
        const located = switch (try locateForMember(db, args, writer.member)) {
            .missing_org, .missing_note => return error.MissingNote,
            .found => |found| found,
        };
        return located;
    }

    fn target(write: WriteRequest, writer: Author, located: Located) update_store.Target {
        return .{
            .arena = write.note.request.arena,
            .io = write.io,
            .home = write.home,
            .org_id = writer.member.orgId,
            .actor_handle = writer.member.handle,
            .note = located.note,
        };
    }

    const Forward = struct {
        target: copy_note.Target,
        note: repo.Summary,
        input: update_store.Input,
    };

    const Update = union(enum) { local: update_store.Result, forward: Forward };

    fn update(db: sqlite.Db, write: WriteRequest) anyerror!Update {
        const writer = try write.author(db);
        const input = try update_store.parse(write.note.request.arena, write.raw);
        const located = try write.locate(db, writer);
        if (!located.can_write) return error.NoteForbidden;
        if (located.remote) |remote| return .{ .forward = .{ .target = remote, .note = located.note, .input = input } };
        return .{ .local = try update_store.update(db, write.target(writer, located), input) };
    }

    fn readAfterUpdate(db: sqlite.Db, write: WriteRequest) !Located {
        return write.locate(db, try write.author(db));
    }

    const Refresh = struct { write: WriteRequest, forward: Forward, revision: copy_note.Revision };

    fn applyForwarded(db: sqlite.Db, refresh: Refresh) !Located {
        const write = refresh.write;
        const located = try readAfterUpdate(db, write);
        const peer_target = located.remote orelse return located;
        if (!peer_target.sameWriter(refresh.forward.target) or
            !std.mem.eql(u8, located.note.hash, refresh.forward.note.hash)) return located;
        copy_note.importRevision(db, .{
            .arena = write.note.request.arena,
            .io = write.io,
            .home = write.home,
            .note = located.note,
            .base_hash = refresh.forward.input.base_hash,
            .revision = refresh.revision,
        }) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => {
                std.log.warn("copied note refresh could not be applied: {t}", .{err});
                return located;
            },
        };
        return readAfterUpdate(db, write);
    }

    fn delete(db: sqlite.Db, write: WriteRequest) anyerror!?[]const u8 {
        const writer = try write.author(db);
        const base_hash = try query_value.first(write.note.request.arena, write.raw, "baseHash") orelse return error.InvalidQuery;
        if (base_hash.len == 0) return error.InvalidQuery;
        const located = try write.locate(db, writer);
        if (!located.can_write) return error.NoteForbidden;
        if (located.remote != null) return error.RemoteNote;
        try update_store.delete(db, write.target(writer, located), base_hash);
        return located.note.orgId;
    }
};

pub fn writeFailure(call: *routes.Call, err: anyerror) anyerror!void {
    switch (err) {
        error.MissingNote => return noteError(call, 404, "not_found", "note not found"),
        error.MissingFile => return noteError(call, 404, "not_found", "note file is missing"),
        error.NoteIndexChanged => return noteError(call, 409, "conflict", "note changed since it was indexed"),
        error.NoteForbidden => return noteError(call, 403, "forbidden", "not allowed to write this note"),
        error.RemoteNote => return noteError(call, 400, "invalid", "home instance is unavailable, note not saved"),
        error.RemoteNoteUnconfirmed => return noteError(call, 400, "write_unconfirmed", "home instance did not confirm the write"),
        error.UnsupportedFrontmatter, error.InvalidId => return noteError(call, 409, "conflict", "note metadata cannot be edited safely"),
        error.PendingEdit => return noteError(call, 409, "conflict", "note edit is pending"),
        error.PendingDeletion => return noteError(call, 409, "conflict", "note deletion is pending"),
        error.AtomicExchangeUnavailable => return noteError(call, 503, "unavailable", "atomic note replacement is unavailable"),
        error.StaleNote => return noteError(call, 409, "conflict", "note changed since it was read"),
        error.PathAlreadyExists, error.ReplacementConflict, error.PublishedNoteChanged, error.PostExchangeConflict, error.PostRemovalConflict, error.UnsafePath, error.InvalidUtf8 => return noteError(call, 409, "conflict", "note path is unsafe or changed"),
        else => return err,
    }
}

fn replyForwarded(call: *routes.Call, req: WriteRequest, forward: WriteRequest.Forward) !void {
    const app = call.services.app;
    const confirmed = copy_note.update(call, forward.target, forward.note.id, forward.input) catch |err| switch (err) {
        error.RemoteNoteConflict => return noteError(call, 409, "conflict", "note changed at its home"),
        error.RemoteNoteRefused => return noteError(call, 403, "forbidden", "home instance refused the write"),
        else => return writeFailure(call, err),
    };
    var located = codes.run(app, req, WriteRequest.readAfterUpdate) catch |err| return writeFailure(call, err);
    const pending = "home saved the note, but this copy has not refreshed";
    if (!std.mem.eql(u8, confirmed.hash, located.note.hash)) {
        const target = located.remote orelse return noteError(call, 503, "replica_pending", pending);
        if (!target.sameWriter(forward.target)) return noteError(call, 503, "replica_pending", pending);
        const candidate = copy_note.findRevision(call, target, located.note, confirmed) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return noteError(call, 503, "replica_pending", pending),
        };
        const revision = candidate orelse return noteError(call, 503, "replica_pending", pending);
        located = codes.run(app, WriteRequest.Refresh{ .write = req, .forward = forward, .revision = revision }, WriteRequest.applyForwarded) catch |err|
            return writeFailure(call, err);
        if (!std.mem.eql(u8, confirmed.hash, located.note.hash)) return noteError(call, 503, "replica_pending", pending);
        publishMemoryChange(call, located.org) catch |err| std.log.warn("memory nudge publish failed: {t}", .{err});
    }
    const view = noteView(call, located) catch |err| switch (err) {
        error.MissingFile, error.NoteIndexChanged, error.PendingEdit, error.PendingDeletion => return noteError(call, 503, "replica_pending", pending),
        else => return writeFailure(call, err),
    };
    return headers.sendJson(call.res, .{ .note = view, .redacted = false });
}

pub fn update(call: *routes.Call) anyerror!void {
    const req = try WriteRequest.fromCall(call, call.req.body() orelse "");
    const result = codes.run(call.services.app, req, WriteRequest.update) catch |err| return writeFailure(call, err);
    if (result == .forward) return replyForwarded(call, req, result.forward);
    const saved = switch (result.local) {
        .stale => |hash| {
            call.res.status = 409;
            return headers.sendJson(call.res, .{ .@"error" = "conflict", .hash = hash[0..] });
        },
        .updated => |saved| saved,
    };
    publishMemoryChange(call, saved.summary.orgId) catch |err| {
        std.log.warn("memory nudge publish failed: {t}", .{err});
    };
    try headers.sendJson(call.res, .{
        .note = View{ .note = saved.summary, .body = saved.body, .can_write = true },
        .redacted = saved.redacted,
    });
}

pub fn delete(call: *routes.Call) anyerror!void {
    const req = try WriteRequest.fromCall(call, call.req.url.query);
    const org_id = codes.run(call.services.app, req, WriteRequest.delete) catch |err| return writeFailure(call, err);
    publishMemoryChange(call, org_id) catch |err| {
        std.log.warn("memory nudge publish failed: {t}", .{err});
    };
    try headers.sendJson(call.res, .{ .ok = true });
}

pub fn detail(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const note = switch (try codes.run(app, try noteRequest(call, actor), locateDetail)) {
        .missing_org => return headers.sendNotFoundJson(call.res),
        .missing_note => return noteError(call, 404, "not_found", "note not found"),
        .found => |located| located,
    };
    const view = noteView(call, note) catch |err| return writeFailure(call, err);
    try headers.sendJson(call.res, view);
}

fn noteView(call: *routes.Call, note: Located) !View {
    const bytes = try vault.read(call.services.app.io, call.res.arena, call.services.home, note.note.path);
    if (note.pending) |operation| {
        if (bytes == null or !vault.matchesHash(bytes.?, note.note.hash)) {
            return switch (operation) {
                .edit => error.PendingEdit,
                .deletion => error.PendingDeletion,
            };
        }
    }
    const text = bytes orelse return error.MissingFile;
    if (!std.unicode.utf8ValidateSlice(text) or !vault.matchesHash(text, note.note.hash)) return error.NoteIndexChanged;
    const clean = try redact(call.res.arena, text);
    return .{ .note = note.note, .body = vault.markdownBody(clean), .can_write = note.can_write };
}

const Backlinks = union(enum) {
    missing_org,
    missing_note,
    found: []repo.Summary,
};

fn backlinksLocked(db: sqlite.Db, args: NoteRequest) !Backlinks {
    return switch (try locateNote(db, args)) {
        .missing_org => .missing_org,
        .missing_note => .missing_note,
        .found => |note| .{ .found = try repo.backlinks(db, args.request.arena, note.org, note.note.id) },
    };
}

pub fn backlinks(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    switch (try codes.run(call.services.app, try noteRequest(call, actor), backlinksLocked)) {
        .missing_org => try headers.sendNotFoundJson(call.res),
        .missing_note => try noteError(call, 404, "not_found", "note not found"),
        .found => |notes| try headers.sendJson(call.res, notes),
    }
}

const Link = union(enum) {
    missing_org,
    missing_source,
    missing_target,
    found: repo.Summary,
};

fn linkTarget(request: Request) ![]const u8 {
    var pairs = std.mem.splitScalar(u8, request.query, '&');
    while (pairs.next()) |pair| {
        var key_value = std.mem.splitScalar(u8, pair, '=');
        const key = try decodeQuery(request.arena, key_value.next().?);
        if (!std.mem.eql(u8, key, "target")) continue;
        const value = try decodeQuery(request.arena, key_value.rest());
        try link_resolve.validateTarget(value);
        return value;
    }
    return error.InvalidQuery;
}

fn linkLocked(db: sqlite.Db, args: NoteRequest) anyerror!Link {
    _ = try visibleOrg(db, args.request) orelse return .missing_org;
    const target = try linkTarget(args.request);
    return switch (try locateNote(db, args)) {
        .missing_org => .missing_org,
        .missing_note => .missing_source,
        .found => |source| if (try link_resolve.resolve(db, args.request.arena, source.org, source.note.path, target)) |note|
            .{ .found = note }
        else
            .missing_target,
    };
}

pub fn link(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const result = codes.run(call.services.app, try noteRequest(call, actor), linkLocked) catch |err| switch (err) {
        error.InvalidQuery => return headers.sendError(call.res, 400, "invalid query"),
        else => return err,
    };
    return switch (result) {
        .missing_org, .missing_target => headers.sendNotFoundJson(call.res),
        .missing_source => noteError(call, 404, "not_found", "note not found"),
        .found => |note| headers.sendJson(call.res, note),
    };
}

const LessonDecisionView = struct {
    lesson: lesson_repo.View,

    pub fn jsonStringify(value: LessonDecisionView, jw: anytype) !void {
        try jw.beginObject();
        inline for (@typeInfo(lesson_repo.View).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "task")) {
                try jw.objectField(name);
                try jw.write(@field(value.lesson, name));
            }
        }
        try jw.endObject();
    }
};

pub fn decideLesson(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const note = try noteRequest(call, actor);
    const member = try codes.run(app, note.request, orgMember) orelse return headers.sendNotFoundJson(call.res);
    if (!member.role.atLeast(.admin)) return headers.sendError(call.res, 403, "forbidden");
    const input = lesson_decision.parse(note.request.arena, call.req.body() orelse "") catch |err| switch (err) {
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        else => return err,
    };
    const decided = lesson_store.decide(app, call.services.home, .{
        .arena = note.request.arena,
        .lesson_id = note.id,
        .input = input,
        .source = .{ .human = .{ .actor = actor, .org_slug = note.request.org } },
    }) catch |err| switch (err) {
        error.NotFound => return headers.sendNotFoundJson(call.res),
        error.ForbiddenRole => return headers.sendError(call.res, 403, "forbidden"),
        error.Forbidden => return noteError(call, 403, "forbidden", "you cannot review this lesson"),
        error.LessonNotFound => return noteError(call, 404, "not_found", "no such lesson"),
        error.AlreadyDecided => return noteError(call, 409, "conflict", "already decided"),
        error.AuthorGone => return noteError(call, 404, "not_found", "the author is gone"),
        error.InvalidLessonBody => return noteError(call, 400, "invalid", "a lesson is 20 to 600 characters"),
        error.LessonNameConflict => return noteError(call, 409, "exists", "too many lessons share this file name"),
        else => return err,
    };
    publishMemoryChange(call, decided.orgId) catch |err| {
        std.log.warn("memory nudge publish failed: {t}", .{err});
    };
    try headers.sendJson(call.res, LessonDecisionView{ .lesson = decided });
}

fn lessonStatus(request: Request) !?lesson_repo.Status {
    var pairs = std.mem.splitScalar(u8, request.query, '&');
    while (pairs.next()) |pair| {
        var key_value = std.mem.splitScalar(u8, pair, '=');
        const key = try decodeQuery(request.arena, key_value.next().?);
        if (!std.mem.eql(u8, key, "status")) continue;
        const value = try decodeQuery(request.arena, key_value.rest());
        return std.meta.stringToEnum(lesson_repo.Status, value) orelse return error.InvalidQuery;
    }
    return null;
}

fn lessonsLocked(db: sqlite.Db, request: Request) !?[]lesson_repo.View {
    const member = try orgMember(db, request) orelse return null;
    if (!member.role.atLeast(.member)) return error.Forbidden;
    return try lesson_repo.list(db, request.arena, member.orgId, try lessonStatus(request));
}

pub fn lessons(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const rows = codes.run(call.services.app, try requestFor(call, actor.user_id), lessonsLocked) catch |err| switch (err) {
        error.Forbidden => return headers.sendError(call.res, 403, "forbidden"),
        error.InvalidQuery => return headers.sendError(call.res, 400, "invalid query"),
        else => return err,
    };
    try headers.sendJson(call.res, rows orelse return headers.sendNotFoundJson(call.res));
}
