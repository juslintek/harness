const std = @import("std");
const artifact = @import("artifact.zig");
const codes = @import("../auth/codes.zig");
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const middleware = @import("../auth/middleware.zig");
const parity = @import("../parity.zig");
const requests = @import("request_reads.zig");
const routes = @import("../http/routes.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const targets = @import("targets.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Decision = enum { approve, deny };

fn boundedString(value: Value) ![]const u8 {
    if (value != .string) return error.InvalidBody;
    const count = parity.codePoints(value.string) catch return error.InvalidBody;
    if (count == 0 or count > 300) return error.InvalidBody;
    return value.string;
}

fn requestPort(value: Value) !u16 {
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => return error.InvalidBody,
    };
    if (!std.math.isFinite(number) or number < 1 or number > 65535 or @trunc(number) != number)
        return error.InvalidBody;
    return @intFromFloat(number);
}

fn requireCurrentAdmin(db: sqlite.Db, actor: routes.Actor, now: i64) !void {
    if (!(try sessions.currentInstanceAdmin(db, actor, now) orelse return error.Unauthorized))
        return error.Forbidden;
}

const Create = struct {
    arena: Allocator,
    io: std.Io,
    actor: routes.Actor,
    target: []const u8,
    binary: artifact.Snapshot,
    port: u16,

    fn save(db: sqlite.Db, args: Create) !requests.Request {
        const now = ids.nowMs(args.io);
        try requireCurrentAdmin(db, args.actor, now);
        const id = ids.uuidV7(args.io);
        try codes.execute(db,
            \\INSERT INTO deploy_requests (id, target, binary_path, binary_sha256, port, status, requested_by, created_at)
            \\VALUES (?, ?, ?, ?, ?, 'pending', ?, ?)
        , &.{
            .{ .text = &id },                 .{ .text = args.target }, .{ .text = args.binary.path },
            .{ .text = &args.binary.sha256 }, .{ .int = args.port },    .{ .text = args.actor.user_id },
            .{ .int = now },
        });
        return (try requests.getById(db, args.arena, &id)) orelse error.CorruptRow;
    }
};

pub fn create(call: *routes.Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const body = try headers.parseBody(Value, call.req);
    if (body != .object) return error.InvalidBody;
    const target_id = try boundedString(body.object.get("targetId") orelse return error.InvalidBody);
    const name = try boundedString(body.object.get("binary") orelse return error.InvalidBody);
    if (std.mem.findScalar(u8, name, 0) != null) return error.InvalidBody;
    const port = if (body.object.get("port")) |value| try requestPort(value) else 4100;
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    const arena = call.res.arena;
    const discovered = targets.find(arena, ctx, target_id) catch |err| switch (err) {
        error.TargetDiscoveryUnavailable => return headers.sendError(call.res, 503, "temporarily_unavailable"),
        else => return err,
    };
    const target = discovered orelse return headers.sendError(call.res, 404, "unknown_target");
    if (target.kind == .docker) return headers.sendError(call.res, 400, "docker_not_supported");
    const io = call.services.app.io;
    const binary = try artifact.resolve(arena, io, call.services.home, name) orelse
        return headers.sendError(call.res, 400, "binary_not_allowed");
    const created = try codes.runTx(call.services.app, Create{
        .arena = arena,
        .io = io,
        .actor = actor,
        .target = try std.json.Stringify.valueAlloc(arena, target, .{}),
        .binary = binary,
        .port = port,
    }, Create.save);
    call.res.status = 201;
    try headers.sendJson(call.res, created);
}

const Decide = struct {
    arena: Allocator,
    io: std.Io,
    actor: routes.Actor,
    id: []const u8,
    decision: Decision,

    fn save(db: sqlite.Db, args: Decide) !requests.Request {
        const now = ids.nowMs(args.io);
        try requireCurrentAdmin(db, args.actor, now);
        const step_up = try codes.prepared(db, "SELECT step_up_at FROM sessions WHERE id = ?", &.{.{ .text = args.actor.session_id }});
        defer step_up.finalize();
        if (!try step_up.step()) return error.Unauthorized;
        if (!sessions.hasFreshStepUp(if (step_up.isNull(0)) null else step_up.int(0), now))
            return error.StepUpRequired;
        const changed = try codes.touched(db,
            \\UPDATE deploy_requests SET status = ?, decided_by = ?, decided_at = ?
            \\WHERE id = ? AND status = 'pending' RETURNING 1
        , &.{
            .{ .text = if (args.decision == .approve) "approved" else "denied" },
            .{ .text = args.actor.user_id },
            .{ .int = now },
            .{ .text = args.id },
        });
        const row = (try requests.getById(db, args.arena, args.id)) orelse return error.NotFound;
        if (changed == 0) return error.AlreadyDecided;
        return row;
    }
};

pub fn decide(call: *routes.Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const io = call.services.app.io;
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(io))) return;
    const body = try headers.parseBody(struct { decision: json.Enum(Decision) }, call.req);
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("id") orelse return error.NotFound);
    const row = codes.runTx(call.services.app, Decide{
        .arena = arena,
        .io = io,
        .actor = actor,
        .id = id,
        .decision = body.decision.tag,
    }, Decide.save) catch |err| switch (err) {
        error.AlreadyDecided => return headers.sendError(call.res, 409, "already_decided"),
        error.StepUpRequired => return middleware.sendStepUpRequired(call.res),
        else => return err,
    };
    try headers.sendJson(call.res, row);
}
