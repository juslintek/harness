const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const plan = @import("plan.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Request = struct {
    id: []const u8,
    target: Value,
    binaryPath: []const u8,
    binarySha256: []const u8,
    port: i64,
    status: []const u8,
    requestedBy: []const u8,
    decidedBy: ?[]const u8,
    createdAt: i64,
    decidedAt: ?i64,
    result: Value,
    steps: plan.View,
};

fn decodeJson(arena: Allocator, raw: []const u8) !Value {
    const normalized = try parity.normalizeJsonSurrogates(arena, raw);
    var opts = json.parse_options;
    opts.allocate = .alloc_always;
    opts.parse_numbers = false;
    return std.json.parseFromSliceLeaky(Value, arena, normalized, opts);
}

fn normalizeResult(value: *Value) void {
    switch (value.*) {
        .number_string => |text| {
            if (!std.math.isFinite(parity.jsNumber(text))) value.* = .null;
        },
        .array => |items| for (items.items) |*item| normalizeResult(item),
        .object => |*object| {
            var fields = object.iterator();
            while (fields.next()) |field| normalizeResult(field.value_ptr);
        },
        else => {},
    }
}

fn targetView(arena: Allocator, raw: []const u8) !std.json.ObjectMap {
    const parsed = try decodeJson(arena, raw);
    if (parsed != .object) return error.CorruptRow;
    var target: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "id", "kind", "name", "address" }) |key| {
        const value = parsed.object.get(key) orelse return error.CorruptRow;
        if (value != .string) return error.CorruptRow;
        try target.put(arena, key, value);
    }
    const Kind = enum { ssh, tailscale, docker };
    _ = std.meta.stringToEnum(Kind, target.get("kind").?.string) orelse return error.CorruptRow;
    for ([_][]const u8{ "user", "note" }) |key| {
        if (parsed.object.get(key)) |value| {
            if (value != .string) return error.CorruptRow;
            try target.put(arena, key, value);
        }
    }
    if (parsed.object.get("port")) |value| {
        if (value != .number_string) return error.CorruptRow;
        const port = parity.jsNumber(value.number_string);
        if (!std.math.isFinite(port) or port != @trunc(port) or @abs(port) > 9007199254740991) return error.CorruptRow;
        try target.put(arena, "port", .{ .integer = @intFromFloat(port) });
    }
    return target;
}

fn requiredText(stmt: sqlite.Stmt, arena: Allocator, column: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, column) orelse error.CorruptRow;
}

fn readRow(stmt: sqlite.Stmt, arena: Allocator) !Request {
    const target = try targetView(arena, try stmt.text(1) orelse return error.CorruptRow);
    const binary_path = try requiredText(stmt, arena, 2);
    const port = stmt.int(4);
    var result = if (try stmt.text(10)) |raw| try decodeJson(arena, raw) else .null;
    normalizeResult(&result);
    return .{
        .id = try requiredText(stmt, arena, 0),
        .target = .{ .object = target },
        .binaryPath = binary_path,
        .binarySha256 = try requiredText(stmt, arena, 3),
        .port = port,
        .status = try requiredText(stmt, arena, 5),
        .requestedBy = try requiredText(stmt, arena, 6),
        .decidedBy = try stmt.textAlloc(arena, 7),
        .createdAt = stmt.int(8),
        .decidedAt = if (stmt.isNull(9)) null else stmt.int(9),
        .result = result,
        .steps = try plan.view(arena, target.get("address").?.string, binary_path, port),
    };
}

const select = "SELECT id, target, binary_path, binary_sha256, port, status, requested_by, decided_by, created_at, decided_at, result FROM deploy_requests";

fn listLocked(db: sqlite.Db, arena: Allocator) anyerror![]Request {
    const stmt = try db.prepare(select ++ " ORDER BY created_at DESC, id DESC");
    defer stmt.finalize();
    var rows: std.ArrayList(Request) = .empty;
    while (try stmt.step()) try rows.append(arena, try readRow(stmt, arena));
    return rows.items;
}

const Lookup = struct { arena: Allocator, id: []const u8 };

fn getLocked(db: sqlite.Db, lookup: Lookup) anyerror!?Request {
    return getById(db, lookup.arena, lookup.id);
}

pub fn getById(db: sqlite.Db, arena: Allocator, id: []const u8) !?Request {
    const stmt = try db.prepare(select ++ " WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, id);
    return if (try stmt.step()) try readRow(stmt, arena) else null;
}

pub fn list(call: *Call) !void {
    const rows = try codes.run(call.services.app, call.res.arena, listLocked);
    try headers.sendJson(call.res, rows);
}

pub fn get(call: *Call) !void {
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("id") orelse return headers.sendNotFoundJson(call.res));
    const request = try codes.run(call.services.app, Lookup{ .arena = arena, .id = id }, getLocked);
    try headers.sendJson(call.res, request orelse return headers.sendNotFoundJson(call.res));
}
