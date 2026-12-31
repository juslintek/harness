const std = @import("std");
const httpz = @import("httpz");
const access = @import("../orgs/access.zig");
const codes = @import("../auth/codes.zig");
const headers = @import("../http/headers.zig");
const middleware = @import("../auth/middleware.zig");
const parity = @import("../parity.zig");
const json = @import("../json.zig");
const ids = @import("../ids.zig");
const repo = @import("repo.zig");
const routes = @import("../http/routes.zig");
const org_repo = @import("../orgs/repo.zig");
const task_effects = @import("../heartbeat/triggers.zig");
const sqlite = @import("../db/sqlite.zig");
const app_mod = @import("../app.zig");
const task_triage = @import("../router/service.zig").Service;

const Hub = @import("../realtime/hub.zig").Hub;
const Allocator = std.mem.Allocator;
const Query = struct { status: ?[]const u8, assignee_id: ?[]const u8 };
const copy_lease = @import("../federation/copy_lease.zig");
const ReadResult = union(enum) { not_found, invalid_query, tasks: []repo.TaskView, members: []repo.ProjectMemberView, deps: []repo.Dependency, detail: repo.TaskDetail };
const Args = struct { arena: Allocator, user_id: []const u8, id: []const u8, query: ?*httpz.Request = null };

const Scope = union(enum) { not_found, forbidden, found: struct { member: org_repo.MemberRow, task: ?repo.TaskView } };

fn projectScope(db: anytype, arena: Allocator, user_id: []const u8, project_id: []const u8) anyerror!Scope {
    const found = try access.projectReplicaMember(db, arena, user_id, project_id) orelse return .not_found;
    if (found.access == .read) return .forbidden;
    return .{ .found = .{ .member = found.member, .task = null } };
}

fn taskScope(db: anytype, request: TaskArgs) anyerror!Scope {
    const task = try repo.task(db, request.arena, request.task_id) orelse return .not_found;
    const found = (if (request.replica_write)
        try access.projectReplicaMember(db, request.arena, request.user_id, task.projectId)
    else
        try access.projectMember(db, request.arena, request.user_id, task.projectId)) orelse return .not_found;
    if (found.access == .read) return .forbidden;
    return .{ .found = .{ .member = found.member, .task = task } };
}

fn stringValue(value: std.json.Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn bounded(text: []const u8, min: usize, max: usize) bool {
    const count = parity.codePoints(text) catch return false;
    return count >= min and count <= max;
}

fn trimmed(value: std.json.Value, min: usize, max: usize) error{InvalidBody}![]const u8 {
    const text = parity.jsTrim(stringValue(value) orelse return error.InvalidBody);
    if (!bounded(text, min, max)) return error.InvalidBody;
    return text;
}

fn plainString(value: std.json.Value, min: usize, max: usize) error{InvalidBody}![]const u8 {
    const text = stringValue(value) orelse return error.InvalidBody;
    if (!bounded(text, min, max)) return error.InvalidBody;
    return text;
}

fn numberValue(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => null,
    };
}

fn optionalMinutes(value: std.json.Value) error{InvalidBody}!i64 {
    const n = numberValue(value) orelse return error.InvalidBody;
    if (n != @floor(n) or n < 0 or n > 525600) return error.InvalidBody;
    return @intFromFloat(n);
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

const CreateBody = struct {
    title: []const u8,
    description: []const u8 = "",
    parentId: ?[]const u8 = null,
    assigneeId: ?[]const u8 = null,
    estimateMinutes: ?i64 = null,
    status: []const u8 = "backlog",
};

fn parseCreateBody(req: *httpz.Request) error{ InvalidBody, OutOfMemory }!CreateBody {
    const object = try objectBody(req, &.{ "title", "description", "parentId", "assigneeId", "estimateMinutes", "status" });
    var body: CreateBody = .{ .title = try trimmed(object.get("title") orelse return error.InvalidBody, 1, 200) };
    if (object.get("description")) |value| body.description = try plainString(value, 0, 20000);
    if (object.get("parentId")) |value| body.parentId = try plainString(value, 1, 64);
    if (object.get("assigneeId")) |value| body.assigneeId = try plainString(value, 1, 64);
    if (object.get("estimateMinutes")) |value| body.estimateMinutes = try optionalMinutes(value);
    if (object.get("status")) |value| {
        const status = stringValue(value) orelse return error.InvalidBody;
        if (std.meta.stringToEnum(Status, status) == null) return error.InvalidBody;
        body.status = status;
    }
    return body;
}

const PatchBody = struct {
    baseHash: ?[]const u8 = null,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    estimateMinutes: org_repo.Opt(i64) = .unset,
    assigneeId: org_repo.Opt([]const u8) = .unset,
};

fn validHash(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

fn parsePatchBody(req: *httpz.Request) error{ InvalidBody, OutOfMemory }!PatchBody {
    const object = try objectBody(req, &.{ "baseHash", "title", "description", "estimateMinutes", "assigneeId" });
    var body: PatchBody = .{};
    if (object.get("baseHash")) |value| {
        body.baseHash = stringValue(value) orelse return error.InvalidBody;
        if (!validHash(body.baseHash.?)) return error.InvalidBody;
    }
    if (object.get("title")) |value| body.title = try trimmed(value, 1, 200);
    if (object.get("description")) |value| body.description = try plainString(value, 0, 20000);
    if (object.get("estimateMinutes")) |value| body.estimateMinutes = switch (value) {
        .null => .clear,
        else => .{ .set = try optionalMinutes(value) },
    };
    if (object.get("assigneeId")) |value| body.assigneeId = switch (value) {
        .null => .clear,
        else => .{ .set = try plainString(value, 1, 64) },
    };
    return body;
}

fn parseCommentBody(req: *httpz.Request) error{ InvalidBody, OutOfMemory }![]const u8 {
    const object = try objectBody(req, &.{"body"});
    return try plainString(object.get("body") orelse return error.InvalidBody, 1, 8000);
}

fn decodeQueryPart(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const spaced = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    return middleware.percentDecode(arena, spaced);
}

fn parseQuery(req: *httpz.Request, arena: Allocator) (error{InvalidQuery} || Allocator.Error)!Query {
    var status: ?[]const u8 = null;
    var assignee_id: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, req.url.query, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=');
        const key = try decodeQueryPart(arena, pair[0 .. eq orelse pair.len]);
        if (key.len == 0) continue;
        const value = try decodeQueryPart(arena, if (eq) |index| pair[index + 1 ..] else "");
        if (std.mem.eql(u8, key, "status")) {
            if (status == null) status = value;
        } else if (std.mem.eql(u8, key, "assigneeId")) {
            if (assignee_id == null) assignee_id = value;
        } else return error.InvalidQuery;
    }
    if (status) |value| if (std.meta.stringToEnum(Status, value) == null) return error.InvalidQuery;
    if (assignee_id) |value| {
        const length = parity.codePoints(value) catch return error.InvalidQuery;
        if (length == 0 or length > 64) return error.InvalidQuery;
    }
    return .{ .status = status, .assignee_id = assignee_id };
}

const Status = repo.Status;

fn listLocked(db: anytype, request: Args) anyerror!ReadResult {
    if (try access.projectMember(db, request.arena, request.user_id, request.id) == null) return .not_found;
    const query = parseQuery(request.query orelse return error.InvalidQuery, request.arena) catch |err| switch (err) {
        error.InvalidQuery => return .invalid_query,
        else => return err,
    };
    return .{ .tasks = try repo.tasks(db, request.arena, request.id, query.status, query.assignee_id) };
}

fn membersLocked(db: anytype, request: Args) anyerror!ReadResult {
    if (try access.projectMember(db, request.arena, request.user_id, request.id) == null) return .not_found;
    return .{ .members = try repo.projectWriters(db, request.arena, request.id) };
}

fn depsLocked(db: anytype, request: Args) anyerror!ReadResult {
    if (try access.projectMember(db, request.arena, request.user_id, request.id) == null) return .not_found;
    return .{ .deps = try repo.dependencies(db, request.arena, request.id) };
}

fn detailLocked(db: anytype, request: Args) anyerror!ReadResult {
    const task = try repo.task(db, request.arena, request.id) orelse return .not_found;
    if (try access.projectMember(db, request.arena, request.user_id, task.projectId) == null) return .not_found;
    return .{ .detail = (try repo.detail(db, request.arena, request.id)) orelse return .not_found };
}

fn result(call: *routes.Call, answer: anyerror!ReadResult) !void {
    const value = answer catch |err| {
        const mapped = headers.mapError(err);
        return headers.sendError(call.res, mapped.status, mapped.message);
    };
    switch (value) {
        .not_found => return headers.sendNotFoundJson(call.res),
        .invalid_query => return headers.sendError(call.res, 400, "invalid query"),
        .tasks => |rows| try headers.sendJson(call.res, rows),
        .members => |rows| try headers.sendJson(call.res, rows),
        .deps => |rows| try headers.sendJson(call.res, rows),
        .detail => |row| try headers.sendJson(call.res, row),
    }
}

fn args(call: *routes.Call, query: bool) anyerror!Args {
    const actor = call.actor orelse return error.Unauthorized;
    return .{
        .arena = call.res.arena,
        .user_id = actor.user_id,
        .id = try middleware.percentDecode(call.res.arena, call.req.param("id") orelse ""),
        .query = if (query) call.req else null,
    };
}

const ProjectArgs = struct { arena: Allocator, user_id: []const u8, project_id: []const u8 };
fn projectScopeLocked(db: anytype, request: ProjectArgs) anyerror!Scope {
    return projectScope(db, request.arena, request.user_id, request.project_id);
}

const TaskArgs = struct { arena: Allocator, user_id: []const u8, task_id: []const u8, replica_write: bool = false };
fn taskScopeLocked(db: anytype, request: TaskArgs) anyerror!Scope {
    return taskScope(db, request);
}

const CreateArgs = struct {
    arena: Allocator,
    io: std.Io,
    user_id: []const u8,
    project_id: []const u8,
    body: CreateBody,
    id: []const u8,
};
const CreateResult = union(enum) { not_found, forbidden, invalid_assignee, invalid_parent, task: repo.TaskView };

fn createLocked(db: anytype, request: CreateArgs) anyerror!CreateResult {
    const scope = try projectScope(db, request.arena, request.user_id, request.project_id);
    const found = switch (scope) {
        .not_found => return .not_found,
        .forbidden => return .forbidden,
        .found => |value| value,
    };
    if (request.body.assigneeId) |assignee_id| {
        if (!try repo.canAssign(db, request.arena, request.project_id, assignee_id)) return .invalid_assignee;
    }
    const task = repo.createTask(db, request.arena, .{
        .id = request.id,
        .projectId = request.project_id,
        .parentId = request.body.parentId,
        .title = request.body.title,
        .description = request.body.description,
        .status = request.body.status,
        .assigneeId = request.body.assigneeId,
        .estimateMinutes = request.body.estimateMinutes,
        .createdBy = found.member.id,
        .now = ids.nowMs(request.io),
    }) catch |err| switch (err) {
        error.Invalid => return .invalid_parent,
        error.NotFound => return .not_found,
        else => return err,
    };
    return .{ .task = task };
}

const PatchArgs = struct { arena: Allocator, io: std.Io, user_id: []const u8, task_id: []const u8, body: PatchBody };
const PatchResult = union(enum) { not_found, forbidden, invalid_assignee, stale, task: struct { value: repo.TaskView, kind: []const u8, by: []const u8 } };

fn patchLocked(db: anytype, request: PatchArgs) anyerror!PatchResult {
    const scope = try taskScope(db, .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.task_id, .replica_write = true });
    const found = switch (scope) {
        .not_found => return .not_found,
        .forbidden => return .forbidden,
        .found => |value| value,
    };
    const current = found.task orelse return .not_found;
    const changes_assignee = switch (request.body.assigneeId) {
        .unset => false,
        .clear => current.assigneeId != null,
        .set => |id| !std.mem.eql(u8, current.assigneeId orelse "", id),
    };
    if (changes_assignee) switch (request.body.assigneeId) {
        .set => |id| {
            if (!try repo.canAssign(db, request.arena, current.projectId, id)) return .invalid_assignee;
        },
        .clear, .unset => {},
    };
    if (request.body.baseHash) |hash| {
        const expected = try repo.editHash(request.arena, current);
        if (!std.mem.eql(u8, hash, &expected)) return .stale;
    }
    const updated = (try repo.updateTask(db, request.arena, request.task_id, .{
        .title = request.body.title,
        .description = request.body.description,
        .estimateMinutes = request.body.estimateMinutes,
        .assigneeId = request.body.assigneeId,
    }, ids.nowMs(request.io))) orelse return .not_found;
    return .{ .task = .{ .value = updated, .kind = if (changes_assignee) "assigned" else "updated", .by = found.member.id } };
}

const CommentArgs = struct { arena: Allocator, io: std.Io, user_id: []const u8, task_id: []const u8, body: []const u8 };
const CommentResult = union(enum) { not_found, forbidden, comment: struct { task: repo.TaskView, value: repo.CommentView } };

fn commentLocked(db: anytype, request: CommentArgs) anyerror!CommentResult {
    const scope = try taskScope(db, .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.task_id, .replica_write = true });
    const found = switch (scope) {
        .not_found => return .not_found,
        .forbidden => return .forbidden,
        .found => |value| value,
    };
    const task = found.task orelse return .not_found;
    const comment = try repo.addComment(db, request.arena, request.io, request.task_id, found.member.id, request.body, ids.nowMs(request.io));
    return .{ .comment = .{ .task = task, .value = comment } };
}

const TopicsArgs = struct { arena: Allocator, project_id: []const u8 };
fn projectTopicsLocked(db: anytype, request: TopicsArgs) anyerror![][]const u8 {
    const project = try org_repo.projectById(db, request.arena, request.project_id) orelse return &.{};
    var topics: std.ArrayList([]const u8) = .empty;
    try topics.append(request.arena, try std.fmt.allocPrint(request.arena, "org:{s}", .{project.orgId}));
    const stmt = try codes.prepared(db, "SELECT org_id FROM grants WHERE project_id = ?", &.{.{ .text = request.project_id }});
    defer stmt.finalize();
    while (try stmt.step()) {
        const org_id = try stmt.textAlloc(request.arena, 0) orelse return error.CorruptRow;
        try topics.append(request.arena, try std.fmt.allocPrint(request.arena, "org:{s}", .{org_id}));
    }
    return topics.items;
}

fn recordEffect(db: sqlite.Db, state: *app_mod.State, arena: Allocator, change: task_effects.TaskChange) void {
    task_effects.recordTaskChangeLocked(db, arena, state, change) catch |err| {
        std.log.err("board task effect recording failed: {t}", .{err});
    };
}

fn mutateAndObserve(app: *app_mod.App, mutation: anytype, comptime write: anytype, comptime observe: anytype) @typeInfo(@TypeOf(write)).@"fn".return_type.? {
    const Mutation = @TypeOf(mutation);
    const Shim = struct {
        fn transaction(input: Mutation, db: sqlite.Db) @typeInfo(@TypeOf(write)).@"fn".return_type.? {
            return write(db, input);
        }
        fn locked(input: *const Mutation, state: *app_mod.State) @typeInfo(@TypeOf(write)).@"fn".return_type.? {
            const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
            const value = db.transaction(input.*, transaction) catch |err| return err;
            observe(input.*, db, state, value);
            return value;
        }
    };
    return app.withLock(&mutation, Shim.locked);
}

fn observeCreated(args_: CreateArgs, db: sqlite.Db, state: *app_mod.State, outcome: CreateResult) void {
    if (outcome == .task) recordEffect(db, state, args_.arena, .{ .kind = .created, .task = outcome.task, .by = outcome.task.createdBy });
}

fn observePatched(args_: PatchArgs, db: sqlite.Db, state: *app_mod.State, outcome: PatchResult) void {
    if (outcome == .task and std.mem.eql(u8, outcome.task.kind, "assigned")) {
        recordEffect(db, state, args_.arena, .{ .kind = .assigned, .task = outcome.task.value, .by = outcome.task.by });
    }
}

fn observeCommented(args_: CommentArgs, db: sqlite.Db, state: *app_mod.State, outcome: CommentResult) void {
    if (outcome == .comment) recordEffect(db, state, args_.arena, .{ .kind = .commented, .task = outcome.comment.task, .by = outcome.comment.value.authorId orelse return, .comment = outcome.comment.value });
}

pub fn publishTask(app: *app_mod.App, arena: Allocator, maybe_hub: ?*Hub, project_id: []const u8, task_id: []const u8, kind: []const u8) void {
    const hub = maybe_hub orelse return;
    const topics = codes.run(app, TopicsArgs{ .arena = arena, .project_id = project_id }, projectTopicsLocked) catch |err| {
        std.log.warn("board task nudge topics failed: {t}", .{err});
        return;
    };
    publishTaskTopics(hub, topics, project_id, task_id, kind);
}

pub fn publishTaskLocked(db: sqlite.Db, arena: Allocator, hub: *Hub, project_id: []const u8, task_id: []const u8, kind: []const u8) void {
    const topics = projectTopicsLocked(db, .{ .arena = arena, .project_id = project_id }) catch |err| {
        std.log.warn("board task nudge topics failed: {t}", .{err});
        return;
    };
    publishTaskTopics(hub, topics, project_id, task_id, kind);
}

fn publishTaskTopics(hub: *Hub, topics: [][]const u8, project_id: []const u8, task_id: []const u8, kind: []const u8) void {
    for (topics) |topic| _ = hub.registry.publish(topic, .{ .task = .{ .project_id = project_id, .task_id = task_id, .kind = kind } }) catch |err| {
        std.log.warn("board task nudge publish failed: {t}", .{err});
    };
}

fn sendScopeError(res: *httpz.Response, scope: Scope) !void {
    switch (scope) {
        .not_found => try headers.sendNotFoundJson(res),
        .forbidden => try headers.sendError(res, 403, "forbidden"),
        .found => unreachable,
    }
}

pub fn createTask(call: *routes.Call) anyerror!void {
    const request = try args(call, false);
    const project_args: ProjectArgs = .{ .arena = request.arena, .user_id = request.user_id, .project_id = request.id };
    const initial = try codes.run(call.services.app, project_args, projectScopeLocked);
    if (std.meta.activeTag(initial) != .found) return sendScopeError(call.res, initial);
    const body = parseCreateBody(call.req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
    };
    const id = ids.uuidV7(call.services.app.io);
    const create_args: CreateArgs = .{ .arena = request.arena, .io = call.services.app.io, .user_id = request.user_id, .project_id = request.id, .body = body, .id = &id };
    const outcome = try mutateAndObserve(call.services.app, create_args, createLocked, observeCreated);
    switch (outcome) {
        .not_found => return headers.sendNotFoundJson(call.res),
        .forbidden => return headers.sendError(call.res, 403, "forbidden"),
        .invalid_assignee => return headers.sendError(call.res, 400, "invalid assignee"),
        .invalid_parent => return headers.sendError(call.res, 400, "parent must be in the project"),
        .task => |task| {
            publishTask(call.services.app, call.res.arena, call.services.hub, task.projectId, task.id, "created");
            if (call.services.triage) |service| service.submitCreated(task.id, task.title, task.description) catch |err| {
                std.log.err("task {s} triage was not queued: {t}", .{ task.id, err });
            };
            call.res.status = 201;
            try headers.sendJson(call.res, task);
        },
    }
}

pub fn patchTask(call: *routes.Call) anyerror!void {
    const request = try args(call, false);
    const task_args: TaskArgs = .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.id, .replica_write = true };
    const initial = try codes.run(call.services.app, task_args, taskScopeLocked);
    if (std.meta.activeTag(initial) != .found) return sendScopeError(call.res, initial);
    const body = parsePatchBody(call.req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
    };
    const patch_args: PatchArgs = .{ .arena = request.arena, .io = call.services.app.io, .user_id = request.user_id, .task_id = request.id, .body = body };
    const outcome = try mutateAndObserve(call.services.app, patch_args, patchLocked, observePatched);
    switch (outcome) {
        .not_found => return headers.sendNotFoundJson(call.res),
        .forbidden => return headers.sendError(call.res, 403, "forbidden"),
        .invalid_assignee => return headers.sendError(call.res, 400, "invalid assignee"),
        .stale => return headers.sendError(call.res, 409, "stale_edit"),
        .task => |updated| {
            publishTask(call.services.app, call.res.arena, call.services.hub, updated.value.projectId, updated.value.id, updated.kind);
            try headers.sendJson(call.res, updated.value);
        },
    }
}

pub fn createComment(call: *routes.Call) anyerror!void {
    const request = try args(call, false);
    const task_args: TaskArgs = .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.id, .replica_write = true };
    const initial = try codes.run(call.services.app, task_args, taskScopeLocked);
    if (std.meta.activeTag(initial) != .found) return sendScopeError(call.res, initial);
    const body = parseCommentBody(call.req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
    };
    const comment_args: CommentArgs = .{ .arena = request.arena, .io = call.services.app.io, .user_id = request.user_id, .task_id = request.id, .body = body };
    const outcome = try mutateAndObserve(call.services.app, comment_args, commentLocked, observeCommented);
    switch (outcome) {
        .not_found => return headers.sendNotFoundJson(call.res),
        .forbidden => return headers.sendError(call.res, 403, "forbidden"),
        .comment => |created| {
            publishTask(call.services.app, call.res.arena, call.services.hub, created.task.projectId, created.task.id, "commented");
            call.res.status = 201;
            try headers.sendJson(call.res, created.value);
        },
    }
}

const TransitionArgs = struct { task: TaskArgs, io: std.Io, action: repo.Transition };
const TransitionOutcome = union(enum) {
    not_found,
    forbidden,
    result: repo.TransitionResult,
    changed: task_effects.TaskChange,
};

pub fn transitionKind(action: repo.Transition) task_effects.ChangeKind {
    return switch (action) {
        .checkout => .checked_out,
        .release => .released,
        .move => .moved,
    };
}

fn transitionLocked(db: sqlite.Db, request: TransitionArgs) anyerror!TransitionOutcome {
    const found = switch (try taskScopeLocked(db, request.task)) {
        .not_found => return .not_found,
        .forbidden => return .forbidden,
        .found => |found| found,
    };
    const current = found.task orelse return .not_found;
    const result_ = try repo.transitionLocked(db, request.task.arena, current, found.member.id, request.action, ids.nowMs(request.io));
    if (result_ != .task) return .{ .result = result_ };
    return .{ .changed = .{
        .kind = transitionKind(request.action),
        .task = result_.task,
        .by = found.member.id,
        .from = current.status,
    } };
}

fn observeTransitionOutcome(request: TransitionArgs, db: sqlite.Db, state: *app_mod.State, outcome: TransitionOutcome) void {
    if (outcome == .changed) recordEffect(db, state, request.task.arena, outcome.changed);
}

fn parseMoveBody(req: *httpz.Request) error{ InvalidBody, OutOfMemory }!repo.Move {
    const object = try objectBody(req, &.{ "to", "beforeId" });
    const text = stringValue(object.get("to") orelse return error.InvalidBody) orelse return error.InvalidBody;
    const to = std.meta.stringToEnum(Status, text) orelse return error.InvalidBody;
    const before_id = if (object.get("beforeId")) |value| try plainString(value, 1, 64) else null;
    return .{ .to = to, .beforeId = before_id };
}

fn sendTransitionRefusal(res: *httpz.Response, refusal: repo.TransitionResult) !void {
    res.status = 409;
    switch (refusal) {
        .task => unreachable,
        .not_found => {
            res.status = 404;
            try headers.sendJson(res, .{ .ok = false, .reason = "not_found" });
        },
        .held => |holder| try headers.sendJson(res, .{ .ok = false, .reason = "held", .holderId = holder }),
        .deps_open, .children_open => |open| try headers.sendJson(res, .{ .ok = false, .reason = @tagName(refusal), .open = open }),
    }
}

fn handleTransition(call: *routes.Call, task: TaskArgs, action: repo.Transition) !void {
    if (action != .move) {
        const remote = try copy_lease.transition(
            call.services.app,
            copy_lease.Context.fromCall(call),
            task.arena,
            .{ .user = task.user_id },
            task.task_id,
            if (action == .checkout) .checkout else .release,
            null,
        );
        switch (remote) {
            .local => {},
            .not_found => return headers.sendNotFoundJson(call.res),
            .forbidden => return headers.sendError(call.res, 403, "forbidden"),
            .unavailable => return headers.sendError(call.res, 400, "home instance is unavailable, nothing was changed"),
            .home_refused => return headers.sendError(call.res, 400, "home instance refused the request"),
            .unreadable => return headers.sendError(call.res, 400, "home instance sent an unreadable answer"),
            .result => |answer| return if (answer == .task) headers.sendJson(call.res, answer.task) else sendTransitionRefusal(call.res, answer),
        }
    }
    const request: TransitionArgs = .{ .task = task, .io = call.services.app.io, .action = action };
    const outcome = mutateAndObserve(call.services.app, request, transitionLocked, observeTransitionOutcome) catch |err| switch (err) {
        error.Constraint => return headers.sendError(call.res, 400, "invalid"),
        error.RemoteLeaseUnavailable => return headers.sendError(call.res, 400, "home instance is unavailable, nothing was changed"),
        else => return err,
    };
    switch (outcome) {
        .not_found => return headers.sendNotFoundJson(call.res),
        .forbidden => return headers.sendError(call.res, 403, "forbidden"),
        .result => |refusal| return sendTransitionRefusal(call.res, refusal),
        .changed => |change| {
            publishTask(call.services.app, call.res.arena, call.services.hub, change.task.projectId, change.task.id, @tagName(change.kind));
            try headers.sendJson(call.res, change.task);
        },
    }
}

pub fn handleCheckout(call: *routes.Call) anyerror!void {
    const request = try args(call, false);
    return handleTransition(call, .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.id }, .checkout);
}

pub fn handleRelease(call: *routes.Call) anyerror!void {
    const request = try args(call, false);
    return handleTransition(call, .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.id }, .release);
}

pub fn handleMove(call: *routes.Call) anyerror!void {
    const request = try args(call, false);
    const task_args: TaskArgs = .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.id };
    const initial = try codes.run(call.services.app, task_args, taskScopeLocked);
    if (initial != .found) return sendScopeError(call.res, initial);
    const body = parseMoveBody(call.req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
    };
    return handleTransition(call, task_args, .{ .move = body });
}

const DependencyArgs = struct { task: TaskArgs, depends_on: []const u8, add: bool };
const DependencyResult = enum { not_found, forbidden, invalid_dependency, cycle, ok };

fn dependencyLocked(db: sqlite.Db, request: DependencyArgs) anyerror!DependencyResult {
    const scope = try taskScopeLocked(db, request.task);
    const task = switch (scope) {
        .not_found => return .not_found,
        .forbidden => return .forbidden,
        .found => |found| found.task orelse return .not_found,
    };
    const other = try repo.task(db, request.task.arena, request.depends_on) orelse return .invalid_dependency;
    return switch (try repo.changeDependency(db, task, other, request.add)) {
        .different_project => .invalid_dependency,
        .cycle => .cycle,
        .ok => .ok,
    };
}

fn parseDependencyBody(req: *httpz.Request) error{ InvalidBody, OutOfMemory }![]const u8 {
    const object = try objectBody(req, &.{"dependsOn"});
    return plainString(object.get("dependsOn") orelse return error.InvalidBody, 1, 64);
}

pub fn changeDependency(call: *routes.Call) anyerror!void {
    const request = try args(call, false);
    const task_args: TaskArgs = .{ .arena = request.arena, .user_id = request.user_id, .task_id = request.id };
    const initial = try codes.run(call.services.app, task_args, taskScopeLocked);
    if (std.meta.activeTag(initial) != .found) return sendScopeError(call.res, initial);
    const depends_on = parseDependencyBody(call.req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
    };
    const outcome = try codes.runTx(call.services.app, DependencyArgs{
        .task = task_args,
        .depends_on = depends_on,
        .add = call.req.method == .POST,
    }, dependencyLocked);
    switch (outcome) {
        .not_found => return headers.sendNotFoundJson(call.res),
        .forbidden => return headers.sendError(call.res, 403, "forbidden"),
        .invalid_dependency => return headers.sendError(call.res, 400, "invalid dependency"),
        .cycle => return headers.sendError(call.res, 400, "dependency cycle"),
        .ok => try headers.sendJson(call.res, .{ .ok = true }),
    }
}

pub fn listTasks(call: *routes.Call) anyerror!void {
    const a = try args(call, true);
    try result(call, codes.run(call.services.app, a, listLocked));
}

pub fn listMembers(call: *routes.Call) anyerror!void {
    const a = try args(call, false);
    try result(call, codes.run(call.services.app, a, membersLocked));
}

pub fn listDeps(call: *routes.Call) anyerror!void {
    const a = try args(call, false);
    try result(call, codes.run(call.services.app, a, depsLocked));
}

pub fn taskDetail(call: *routes.Call) anyerror!void {
    const a = try args(call, false);
    try result(call, codes.run(call.services.app, a, detailLocked));
}

test "board body parser preserves allocator failure as an internal error" {
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.body("{\"title\":\"valid\"}");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    web.req.arena = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, objectBody(web.req, &.{"title"}));
    try std.testing.expect(failing.has_induced_failure);
    const mapped = headers.mapError(error.OutOfMemory);
    try std.testing.expectEqual(@as(u16, 500), mapped.status);
}

test {
    _ = @import("routes_test.zig");
}
