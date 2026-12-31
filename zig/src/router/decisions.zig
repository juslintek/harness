const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const Call = @import("../http/routes.zig").Call;
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const JsNum = @import("../usage/routes.zig").JsNum;

const Value = std.json.Value;

const Args = struct {
    arena: std.mem.Allocator,
    run_id: []const u8,
    limit: i64,
};

const Decision = struct {
    id: []const u8,
    runId: ?[]const u8,
    ts: i64,
    policy: []const u8,
    chosenAccount: ?[]const u8,
    totalCandidates: JsNum,
    candidates: []const Value,
};

const Payload = struct {
    total: f64 = 0,
    candidates: []const Value = &.{},
};

fn normalizeCandidate(value: *Value) void {
    switch (value.*) {
        .number_string => |text| {
            if (!std.math.isFinite(parity.jsNumber(text))) value.* = .null;
        },
        .array => |items| for (items.items) |*item| normalizeCandidate(item),
        .object => |*object| {
            var fields = object.iterator();
            while (fields.next()) |field| normalizeCandidate(field.value_ptr);
        },
        else => {},
    }
}

fn decodePayload(arena: std.mem.Allocator, raw: []const u8) !Payload {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, raw, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    if (parsed != .object) return .{};
    return .{
        .total = switch (parsed.object.get("total") orelse .null) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            .number_string => |text| parity.jsNumber(text),
            else => 0,
        },
        .candidates = switch (parsed.object.get("candidates") orelse .null) {
            .array => |items| blk: {
                for (items.items) |*item| normalizeCandidate(item);
                break :blk items.items;
            },
            else => &.{},
        },
    };
}

fn listLocked(db: sqlite.Db, args: Args) anyerror![]Decision {
    const has_run = args.run_id.len != 0;
    const stmt = try db.prepare(if (has_run)
        "SELECT id, run_id, ts, policy, candidates_json, chosen_account FROM route_decisions WHERE run_id = ?2 ORDER BY ts DESC, id DESC LIMIT ?1"
    else
        "SELECT id, run_id, ts, policy, candidates_json, chosen_account FROM route_decisions ORDER BY ts DESC, id DESC LIMIT ?1");
    defer stmt.finalize();
    try stmt.bindInt(1, args.limit);
    if (has_run) try stmt.bindText(2, args.run_id);

    var rows: std.ArrayList(Decision) = .empty;
    while (try stmt.step()) {
        const raw = try stmt.textAlloc(args.arena, 4) orelse return error.CorruptRow;
        const payload = try decodePayload(args.arena, raw);
        try rows.append(args.arena, .{
            .id = try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow,
            .runId = try stmt.textAlloc(args.arena, 1),
            .ts = stmt.int(2),
            .policy = try stmt.textAlloc(args.arena, 3) orelse return error.CorruptRow,
            .chosenAccount = try stmt.textAlloc(args.arena, 5),
            .totalCandidates = .{ .value = payload.total },
            .candidates = payload.candidates,
        });
    }
    return rows.items;
}

pub fn list(call: *Call) !void {
    const arena = call.res.arena;
    var limit: i64 = 50;
    if (try query.first(arena, call.req.url.query, "limit")) |text| {
        const n = parity.coerceNumber(text) orelse return error.InvalidQuery;
        if (n < 1 or n != @floor(n)) return error.InvalidQuery;
        limit = @intFromFloat(@min(n, 200));
    }
    const run_id = (try query.first(arena, call.req.url.query, "runId")) orelse "";
    const rows = try codes.run(call.services.app, Args{ .arena = arena, .run_id = run_id, .limit = limit }, listLocked);
    try headers.sendJson(call.res, rows);
}
