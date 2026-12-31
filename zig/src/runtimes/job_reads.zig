const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const job_callbacks = @import("job_callbacks.zig");
const job_json = @import("job_json.zig");
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const query = @import("../http/query.zig");
const routes = @import("../http/routes.zig");
const parity = @import("../parity.zig");

const Json = struct {
    bytes: []const u8,

    fn read(stmt: sqlite.Stmt, arena: std.mem.Allocator, column: c_int) !?Json {
        const bytes = try stmt.textAlloc(arena, column) orelse return null;
        const normalized = try parity.normalizeJsonSurrogates(arena, bytes);
        if (!try std.json.validate(arena, normalized)) return error.InvalidStoredJobJson;
        return .{ .bytes = bytes };
    }

    pub fn jsonStringify(value: Json, jw: anytype) !void {
        try jw.beginWriteRaw();
        try jw.writer.writeAll(value.bytes);
        jw.endWriteRaw();
    }
};

const Job = struct {
    id: []const u8,
    runId: []const u8,
    actorId: []const u8,
    orgId: ?[]const u8,
    tool: []const u8,
    input: Json,
    status: []const u8,
    expiresAt: i64,
    leaseOwner: ?[]const u8,
    leaseUntil: ?i64,
    leaseGeneration: i64,
    lastSequence: i64,
    result: ?Json,
    @"error": ?[]const u8,
    createdAt: i64,
    updatedAt: i64,
};

const Event = struct {
    sequence: i64,
    idempotencyKey: []const u8,
    kind: []const u8,
    payload: Json,
    createdAt: i64,
};

const Request = struct {
    arena: std.mem.Allocator,
    run_id: []const u8,
    actor_id: []const u8,
    job_id: []const u8,
    after: ?i64 = null,

    fn fromCall(call: *routes.Call) !Request {
        const actor = call.actor orelse return error.Unauthorized;
        const arena = call.res.arena;
        return .{
            .arena = arena,
            .run_id = try middleware.percentDecode(arena, call.req.param("id") orelse ""),
            .actor_id = actor.user_id,
            .job_id = try middleware.percentDecode(arena, call.req.param("jobId") orelse ""),
        };
    }
};

const job_columns =
    "j.id, j.run_id, j.actor_id, j.org_id, j.tool, j.input_json, j.status, j.expires_at, " ++
    "j.lease_owner, j.lease_until, j.lease_generation, j.last_sequence, j.result_json, " ++
    "j.error, j.created_at, j.updated_at";

fn readJob(stmt: sqlite.Stmt, arena: std.mem.Allocator) !Job {
    return .{
        .id = (try stmt.textAlloc(arena, 0)).?,
        .runId = (try stmt.textAlloc(arena, 1)).?,
        .actorId = (try stmt.textAlloc(arena, 2)).?,
        .orgId = try stmt.textAlloc(arena, 3),
        .tool = (try stmt.textAlloc(arena, 4)).?,
        .input = (try Json.read(stmt, arena, 5)).?,
        .status = (try stmt.textAlloc(arena, 6)).?,
        .expiresAt = stmt.int(7),
        .leaseOwner = try stmt.textAlloc(arena, 8),
        .leaseUntil = if (stmt.isNull(9)) null else stmt.int(9),
        .leaseGeneration = stmt.int(10),
        .lastSequence = stmt.int(11),
        .result = try Json.read(stmt, arena, 12),
        .@"error" = try stmt.textAlloc(arena, 13),
        .createdAt = stmt.int(14),
        .updatedAt = stmt.int(15),
    };
}

fn listLocked(db: sqlite.Db, request: Request) !?[]Job {
    const stmt = try codes.prepared(db, "SELECT " ++ job_columns ++
        " FROM runs r LEFT JOIN tool_jobs j ON j.run_id = r.id AND j.actor_id = ? " ++
        "WHERE r.id = ? ORDER BY j.created_at DESC, j.id DESC LIMIT 50", &.{
        .{ .text = request.actor_id },
        .{ .text = request.run_id },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    if (stmt.isNull(0)) return &.{};
    var jobs: std.ArrayList(Job) = .empty;
    while (true) {
        try jobs.append(request.arena, try readJob(stmt, request.arena));
        if (!try stmt.step()) return jobs.items;
    }
}

pub fn list(call: *routes.Call) anyerror!void {
    const jobs = try codes.run(call.services.app, try Request.fromCall(call), listLocked);
    try headers.sendJson(call.res, jobs orelse return headers.sendError(call.res, 404, "unknown run"));
}

fn detailLocked(db: sqlite.Db, request: Request) !?Job {
    const stmt = try codes.prepared(db, "SELECT " ++ job_columns ++
        " FROM tool_jobs j WHERE j.id = ? AND j.run_id = ? AND j.actor_id = ?", &.{
        .{ .text = request.job_id },
        .{ .text = request.run_id },
        .{ .text = request.actor_id },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return try readJob(stmt, request.arena);
}

pub fn detail(call: *routes.Call) anyerror!void {
    const job = try codes.run(call.services.app, try Request.fromCall(call), detailLocked);
    try headers.sendJson(call.res, job orelse return headers.sendError(call.res, 404, "unknown job"));
}

const Cancellation = struct {
    request: Request,
    actor: routes.Actor,
    io: std.Io,
};

fn requireJobWrite(db: sqlite.Db, actor: routes.Actor, now: i64) !void {
    if (!(try sessions.currentInstanceAdmin(db, actor, now) orelse return error.Unauthorized))
        return error.Forbidden;
    const step_up = try codes.prepared(db, "SELECT step_up_at FROM sessions WHERE id = ?", &.{.{ .text = actor.session_id }});
    defer step_up.finalize();
    if (!try step_up.step()) return error.Unauthorized;
    if (!sessions.hasFreshStepUp(if (step_up.isNull(0)) null else step_up.int(0), now))
        return error.StepUpRequired;
}

fn cancelLocked(db: sqlite.Db, args: Cancellation) !bool {
    const now = ids.nowMs(args.io);
    try requireJobWrite(db, args.actor, now);
    return (try codes.touched(db,
        \\UPDATE tool_jobs
        \\SET status = 'cancelled', lease_owner = NULL, lease_until = NULL, updated_at = ?
        \\WHERE id = ? AND run_id = ? AND actor_id = ? AND status IN ('queued', 'running', 'waiting')
        \\RETURNING id
    , &.{
        .{ .int = now },
        .{ .text = args.request.job_id },
        .{ .text = args.request.run_id },
        .{ .text = args.request.actor_id },
    })) == 1;
}

pub fn cancel(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(app.io))) return;
    const cancelled = codes.runTx(app, Cancellation{
        .request = try Request.fromCall(call),
        .actor = actor,
        .io = app.io,
    }, cancelLocked) catch |err| switch (err) {
        error.StepUpRequired => return middleware.sendStepUpRequired(call.res),
        else => return err,
    };
    if (!cancelled) return headers.sendError(call.res, 404, "unknown or terminal job");
    try headers.sendJson(call.res, .{ .cancelled = true });
}

const Creation = struct {
    request: Request,
    actor: routes.Actor,
    io: std.Io,
    raw: std.json.Value,
};

const Created = struct {
    job: Job,
    callbackToken: []const u8,
};

const callback_ttl_ms: i64 = 24 * 60 * 60 * 1000;

fn createLocked(db: sqlite.Db, args: Creation) !Created {
    const now = ids.nowMs(args.io);
    try requireJobWrite(db, args.actor, now);
    var request = args.request;
    const run = try codes.prepared(db, "SELECT org_id FROM runs WHERE id = ?", &.{.{ .text = request.run_id }});
    defer run.finalize();
    if (!try run.step()) return error.UnknownRun;
    const org_id = try run.textAlloc(request.arena, 0);

    if (args.raw != .object) return error.InvalidBody;
    const tool = args.raw.object.get("tool") orelse return error.InvalidBody;
    const input = args.raw.object.get("input") orelse return error.InvalidBody;
    if (tool != .string) return error.InvalidBody;
    const tool_len = try parity.codePoints(tool.string);
    if (tool_len < 1 or tool_len > 128) return error.InvalidBody;
    const input_json = try job_json.encode(request.arena, input);
    if (input_json.len > job_json.body_cap) return error.JobTooLarge;

    const id = ids.uuidV7(args.io);
    const secret = try sessions.newToken(args.io);
    const token = try std.mem.concat(request.arena, u8, &.{ job_callbacks.token_prefix, &secret });
    const callback_hash = sessions.tokenHash(token);
    try codes.execute(db,
        \\INSERT INTO tool_jobs
        \\  (id, run_id, actor_id, org_id, tool, input_json, callback_hash, status, expires_at, created_at, updated_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?, ?)
    , &.{
        .{ .text = &id },
        .{ .text = request.run_id },
        .{ .text = request.actor_id },
        codes.Param.opt(org_id),
        .{ .text = tool.string },
        .{ .text = input_json },
        .{ .text = &callback_hash },
        .{ .int = now + callback_ttl_ms },
        .{ .int = now },
        .{ .int = now },
    });
    request.job_id = &id;
    const job = try detailLocked(db, request) orelse return error.CorruptRow;
    return .{ .job = job, .callbackToken = token };
}

pub fn create(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(app.io))) return;
    const bytes = call.req.body() orelse return headers.sendError(call.res, 400, "invalid body");
    if (bytes.len > job_json.body_cap) return headers.sendError(call.res, 413, "job input too large");
    const raw = job_json.parse(call.res.arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    const created = codes.runTx(app, Creation{
        .request = try Request.fromCall(call),
        .actor = actor,
        .io = app.io,
        .raw = raw,
    }, createLocked) catch |err| switch (err) {
        error.StepUpRequired => return middleware.sendStepUpRequired(call.res),
        error.UnknownRun => return headers.sendError(call.res, 404, "unknown run"),
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        error.JobTooLarge => return headers.sendError(call.res, 413, "job input too large"),
        else => return err,
    };
    call.res.status = 201;
    try headers.sendJson(call.res, created);
}

fn parseAfter(raw: []const u8) ?i64 {
    const value = parity.coerceNumber(raw) orelse return null;
    if (value < 0 or value > 9_007_199_254_740_991 or value != @trunc(value)) return null;
    return @intFromFloat(value);
}

fn eventsLocked(db: sqlite.Db, request: Request) !?[]Event {
    const stmt = try codes.prepared(db,
        \\SELECT e.sequence, e.idempotency_key, e.kind, e.payload_json, e.created_at
        \\FROM tool_jobs j LEFT JOIN tool_job_events e ON e.job_id = j.id AND e.sequence > ?
        \\WHERE j.id = ? AND j.run_id = ? AND j.actor_id = ?
        \\ORDER BY e.sequence
    , &.{
        if (request.after) |after| .{ .int = after } else .none,
        .{ .text = request.job_id },
        .{ .text = request.run_id },
        .{ .text = request.actor_id },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    if (request.after == null) return error.InvalidAfter;
    if (stmt.isNull(0)) return &.{};
    var rows: std.ArrayList(Event) = .empty;
    while (true) {
        try rows.append(request.arena, .{
            .sequence = stmt.int(0),
            .idempotencyKey = (try stmt.textAlloc(request.arena, 1)).?,
            .kind = (try stmt.textAlloc(request.arena, 2)).?,
            .payload = (try Json.read(stmt, request.arena, 3)).?,
            .createdAt = stmt.int(4),
        });
        if (!try stmt.step()) return rows.items;
    }
}

pub fn events(call: *routes.Call) anyerror!void {
    var request = try Request.fromCall(call);
    const raw = try query.first(request.arena, call.req.url.query, "after");
    request.after = parseAfter(raw orelse "");
    const rows = codes.run(call.services.app, request, eventsLocked) catch |err| switch (err) {
        error.InvalidAfter => return headers.sendError(call.res, 400, "invalid after"),
        else => return err,
    };
    try headers.sendJson(call.res, rows orelse return headers.sendError(call.res, 404, "unknown job"));
}
