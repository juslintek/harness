const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const job_json = @import("job_json.zig");
const parity = @import("../parity.zig");
const usage = @import("../usage/routes.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Hash = [64]u8;
pub const token_prefix = "htjob_";
const max_safe_integer = 9_007_199_254_740_991;

const Kind = enum { progress, result, @"error" };
const Outcome = enum { accepted, replay, unauthorized, expired, stale, terminal, sequence_conflict };

const Scope = struct {
    id: []const u8,
    digest: Hash,
    io: std.Io,
};

const Body = struct {
    generation: i64,
    sequence: i64,
    key: []const u8,
    kind: Kind,
    payload: Value,
};

const Write = struct {
    scope: Scope,
    body: Body,
    arena: Allocator,
    payload_json: []const u8,
};

fn bearerDigest(header: []const u8) ?Hash {
    const token = std.mem.cutPrefix(u8, header, "Bearer ") orelse return null;
    if (!std.mem.startsWith(u8, token, token_prefix)) return null;
    var chars = (std.unicode.Utf8View.init(token) catch return null).iterator();
    while (chars.nextCodepointSlice()) |char| if (parity.jsTrim(char).len == 0) return null;
    return sessions.tokenHash(token);
}

fn authorized(stmt: sqlite.Stmt, digest: Hash) !bool {
    const stored = try stmt.text(0) orelse return false;
    return stored.len == digest.len and std.crypto.timing_safe.eql(Hash, stored[0..digest.len].*, digest);
}

fn preflight(db: sqlite.Db, scope: Scope) !?Outcome {
    const stmt = try codes.prepared(db, "SELECT callback_hash, expires_at FROM tool_jobs WHERE id = ?", &.{.{ .text = scope.id }});
    defer stmt.finalize();
    if (!try stmt.step() or !try authorized(stmt, scope.digest)) return .unauthorized;
    if (stmt.int(1) <= ids.nowMs(scope.io)) return .expired;
    return null;
}

fn positiveSafeInteger(value: Value) ?i64 {
    const n = job_json.number(value) orelse return null;
    if (!(n >= 1 and n <= max_safe_integer) or n != @trunc(n)) return null;
    return @intFromFloat(n);
}

fn parseBody(arena: Allocator, bytes: []const u8) !Body {
    const value = try job_json.parse(arena, bytes);
    if (value != .object) return error.InvalidBody;
    const object = value.object;
    const generation = positiveSafeInteger(object.get("leaseGeneration") orelse return error.InvalidBody) orelse return error.InvalidBody;
    const sequence = positiveSafeInteger(object.get("sequence") orelse return error.InvalidBody) orelse return error.InvalidBody;
    const key = object.get("idempotencyKey") orelse return error.InvalidBody;
    const kind = object.get("kind") orelse return error.InvalidBody;
    if (key != .string or kind != .string) return error.InvalidBody;
    const key_len = try parity.codePoints(key.string);
    if (key_len == 0 or key_len > 200) return error.InvalidBody;
    return .{
        .generation = generation,
        .sequence = sequence,
        .key = key.string,
        .kind = std.meta.stringToEnum(Kind, kind.string) orelse return error.InvalidBody,
        .payload = object.get("payload") orelse return error.InvalidBody,
    };
}

fn writeMessage(writer: *std.Io.Writer, value: Value) error{ WriteFailed, InvalidErrorMessage }!void {
    switch (value) {
        .null => {},
        .string => |text| try writer.writeAll(text),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .integer, .float, .number_string => {
            const n = job_json.number(value) orelse unreachable;
            if (std.math.isInf(n)) return writer.writeAll(if (n < 0) "-Infinity" else "Infinity");
            try usage.writeJsNumber(writer, n);
        },
        .array => |array| {
            for (array.items, 0..) |item, index| {
                if (index != 0) try writer.writeByte(',');
                try writeMessage(writer, item);
            }
        },
        .object => |object| {
            if (object.contains("toString")) return error.InvalidErrorMessage;
            try writer.writeAll("[object Object]");
        },
    }
}

fn failureMessage(arena: Allocator, payload: Value) ![]const u8 {
    const message = if (payload == .object) payload.object.get("message") orelse .null else .null;
    if (message == .null) return "tool failed";
    var output: std.Io.Writer.Allocating = .init(arena);
    try writeMessage(&output.writer, message);
    return output.written();
}

fn replay(db: sqlite.Db, write: Write) !?Outcome {
    const stmt = try codes.prepared(db, "SELECT sequence, kind, payload_json FROM tool_job_events WHERE job_id = ? AND idempotency_key = ?", &.{ .{ .text = write.scope.id }, .{ .text = write.body.key } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const identical = stmt.int(0) == write.body.sequence and
        std.mem.eql(u8, (try stmt.text(1)).?, @tagName(write.body.kind)) and
        std.mem.eql(u8, (try stmt.text(2)).?, write.payload_json);
    return if (identical) .replay else .sequence_conflict;
}

fn persist(db: sqlite.Db, write: Write, now: i64) !void {
    const failed = write.body.kind == .@"error";
    const message = if (failed) try failureMessage(write.arena, write.body.payload) else null;
    const kind = @tagName(write.body.kind);
    const id = write.scope.id;
    try codes.execute(db,
        \\INSERT INTO tool_job_events (job_id, sequence, idempotency_key, kind, payload_json, created_at)
        \\VALUES (?, ?, ?, ?, ?, ?)
    , &.{
        .{ .text = id },   .{ .int = write.body.sequence }, .{ .text = write.body.key },
        .{ .text = kind }, .{ .text = write.payload_json }, .{ .int = now },
    });
    try codes.execute(db,
        \\UPDATE tool_jobs SET
        \\ status = CASE ?1 WHEN 'result' THEN 'completed' WHEN 'error' THEN 'failed'
        \\   ELSE CASE status WHEN 'waiting' THEN 'queued' ELSE status END END,
        \\ last_sequence = ?2,
        \\ result_json = CASE WHEN ?1 = 'result' THEN ?3 ELSE result_json END,
        \\ error = CASE WHEN ?1 = 'error' THEN ?4 ELSE error END,
        \\ lease_owner = CASE WHEN ?1 = 'progress' THEN lease_owner END,
        \\ lease_until = CASE WHEN ?1 = 'progress' THEN lease_until END,
        \\ updated_at = ?5
        \\WHERE id = ?6
    , &.{
        .{ .text = kind },        .{ .int = write.body.sequence }, .{ .text = write.payload_json },
        codes.Param.opt(message), .{ .int = now },                 .{ .text = id },
    });
}

fn record(db: sqlite.Db, write: Write) !Outcome {
    const stmt = try codes.prepared(db, "SELECT callback_hash, expires_at, lease_generation, status, lease_until, last_sequence FROM tool_jobs WHERE id = ?", &.{.{ .text = write.scope.id }});
    defer stmt.finalize();
    if (!try stmt.step() or !try authorized(stmt, write.scope.digest)) return .unauthorized;
    const now = ids.nowMs(write.scope.io);
    if (stmt.int(1) <= now) return .expired;
    const status = (try stmt.text(3)).?;
    if (stmt.int(2) != write.body.generation or
        (std.mem.eql(u8, status, "running") and (stmt.isNull(4) or stmt.int(4) <= now))) return .stale;
    if (try replay(db, write)) |outcome| return outcome;
    if (std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "failed") or
        std.mem.eql(u8, status, "cancelled")) return .terminal;
    if (stmt.int(5) != write.body.sequence - 1) return .sequence_conflict;
    try persist(db, write, now);
    return .accepted;
}

fn respond(call: *routes.Call, outcome: Outcome) !void {
    return switch (outcome) {
        .accepted, .replay => headers.sendJson(call.res, .{ .accepted = outcome == .accepted, .replay = outcome == .replay }),
        .unauthorized => headers.sendError(call.res, 401, "unauthorized"),
        .expired => headers.sendError(call.res, 410, "callback expired"),
        .stale => headers.sendError(call.res, 409, "stale job lease"),
        .terminal => headers.sendError(call.res, 409, "job is terminal"),
        .sequence_conflict => headers.sendError(call.res, 409, "sequence conflict"),
    };
}

pub fn post(call: *routes.Call) anyerror!void {
    const arena = call.res.arena;
    const authorization = try middleware.joinedHeader(arena, call.req, "authorization") orelse return respond(call, .unauthorized);
    const digest = bearerDigest(authorization) orelse return respond(call, .unauthorized);
    const app = call.services.app;
    const scope: Scope = .{
        .id = try middleware.percentDecode(arena, call.req.param("id") orelse ""),
        .digest = digest,
        .io = app.io,
    };
    if (try codes.run(app, scope, preflight)) |outcome| return respond(call, outcome);

    const bytes = call.req.body() orelse return headers.sendError(call.res, 400, "invalid body");
    if (bytes.len > job_json.body_cap) return headers.sendError(call.res, 413, "callback too large");
    const body = parseBody(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    const write: Write = .{
        .scope = scope,
        .body = body,
        .arena = arena,
        .payload_json = try job_json.encode(arena, body.payload),
    };
    return respond(call, try codes.runTx(app, write, record));
}
