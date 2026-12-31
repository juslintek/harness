const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const c = @import("../db/c.zig");
const wire = @import("update_wire.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const columns = "id, repo, branch, commit_sha, created_by, created_at, decided_by, decided_at, flagged_paths, status, swapping_at";
const statuses = [_][]const u8{ "queued", "awaiting_approval", "checking", "building", "verifying", "swapping", "done", "rolled_back", "failed", "denied" };
const required = .{
    .{ "id", "TEXT" },            .{ "repo", "TEXT" },       .{ "branch", "TEXT" },        .{ "commit_sha", "TEXT" },
    .{ "status", "TEXT" },        .{ "reason", "TEXT" },     .{ "flagged_paths", "TEXT" }, .{ "created_by", "TEXT" },
    .{ "created_at", "INTEGER" }, .{ "decided_by", "TEXT" }, .{ "decided_at", "INTEGER" }, .{ "swapping_at", "INTEGER" },
    .{ "log", "TEXT" },
};

const Schema = struct { count: c_int, id: c_int, status: c_int };

fn schema(db: sqlite.Db) !Schema {
    const table = try db.prepare("SELECT 1 FROM pragma_table_list('update_requests') WHERE schema = 'main' AND type = 'table' AND strict = 1");
    defer table.finalize();
    if (!try table.step()) return error.IncompatibleControlABI;
    const query = try db.prepare("SELECT cid, name, type, pk, hidden FROM pragma_table_xinfo('update_requests', 'main') ORDER BY cid");
    defer query.finalize();
    var found: [required.len]bool = @splat(false);
    var layout: Schema = .{ .count = 0, .id = -1, .status = -1 };
    while (try query.step()) {
        if (query.int(0) != layout.count or query.int(4) != 0) return error.IncompatibleControlABI;
        const name = (try query.text(1)) orelse return error.IncompatibleControlABI;
        const kind = (try query.text(2)) orelse return error.IncompatibleControlABI;
        const primary_key = query.int(3);
        if (primary_key != 0 and !std.mem.eql(u8, name, "id")) return error.IncompatibleControlABI;
        inline for (required, 0..) |column, index| {
            if (std.mem.eql(u8, name, column[0])) {
                if (found[index] or !std.mem.eql(u8, kind, column[1])) return error.IncompatibleControlABI;
                found[index] = true;
                if (comptime std.mem.eql(u8, column[0], "id")) {
                    if (primary_key != 1) return error.IncompatibleControlABI;
                    layout.id = layout.count;
                }
                if (comptime std.mem.eql(u8, column[0], "status")) layout.status = layout.count;
            }
        }
        layout.count += 1;
    }
    for (found) |present| if (!present) return error.IncompatibleControlABI;
    return layout;
}

fn text(query: sqlite.Stmt, gpa: Allocator, column: c_int) ![]const u8 {
    if (c.sqlite3_column_type(query.handle, column) != 3) return error.IncompatibleControlABI;
    return (try query.textAlloc(gpa, column)) orelse error.IncompatibleControlABI;
}

fn optionalText(query: sqlite.Stmt, gpa: Allocator, column: c_int) !?[]const u8 {
    return if (query.isNull(column)) null else try text(query, gpa, column);
}

fn integer(query: sqlite.Stmt, column: c_int) !u64 {
    if (c.sqlite3_column_type(query.handle, column) != 1) return error.IncompatibleControlABI;
    const number = query.int(column);
    if (number < 0 or number > wire.max_integer) return error.IncompatibleControlABI;
    return @intCast(number);
}

pub fn readPin(db: sqlite.Db, arena: Allocator, id: []const u8) !wire.Pin {
    const query = try db.prepare("SELECT " ++ columns ++ " FROM main.update_requests WHERE CAST(id AS BLOB) = CAST(?1 AS BLOB)");
    defer query.finalize();
    try query.bindText(1, id);
    if (!try query.step()) return error.PinChanged;
    const pin: wire.Pin = .{
        .id = try text(query, arena, 0),
        .repo = try text(query, arena, 1),
        .branch = try text(query, arena, 2),
        .commitSha = try text(query, arena, 3),
        .createdBy = try text(query, arena, 4),
        .createdAt = try integer(query, 5),
        .decidedBy = try optionalText(query, arena, 6),
        .decidedAt = if (query.isNull(7)) null else try integer(query, 7),
        .flaggedPathsJson = try text(query, arena, 8),
    };
    try wire.validatePin(arena, pin);
    if (try query.step()) return error.IncompatibleControlABI;
    return pin;
}

fn samePin(left: wire.Pin, right: wire.Pin) bool {
    inline for (@typeInfo(wire.Pin).@"struct".field_names, @typeInfo(wire.Pin).@"struct".field_types) |name, T| {
        const a = @field(left, name);
        const b = @field(right, name);
        const equal = if (T == []const u8) std.mem.eql(u8, a, b) else if (T == ?[]const u8)
            (if (a) |value| (if (b) |other| std.mem.eql(u8, value, other) else false) else b == null)
        else
            std.meta.eql(a, b);
        if (!equal) return false;
    }
    return true;
}

pub fn requirePin(db: sqlite.Db, gpa: Allocator, expected: wire.Pin, status: []const u8, swapping_at: u64) !void {
    if (swapping_at == 0 or swapping_at > wire.max_integer) return error.InvalidSwappingAt;
    return requirePinState(db, gpa, expected, status, swapping_at);
}

pub fn requirePreparedPin(db: sqlite.Db, gpa: Allocator, expected: wire.Pin) !void {
    return requirePinState(db, gpa, expected, "verifying", null);
}

fn requirePinState(db: sqlite.Db, gpa: Allocator, expected: wire.Pin, status: []const u8, swapping_at: ?u64) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const actual = try readPin(db, arena.allocator(), expected.id);
    if (!samePin(actual, expected)) return error.PinChanged;
    const query = try db.prepare("SELECT status, swapping_at FROM main.update_requests WHERE CAST(id AS BLOB) = CAST(?1 AS BLOB)");
    defer query.finalize();
    try query.bindText(1, expected.id);
    if (!try query.step()) return error.PinChanged;
    if (c.sqlite3_column_type(query.handle, 0) != 3 or !std.mem.eql(u8, (try query.text(0)).?, status)) return error.PinChanged;
    if (swapping_at) |timestamp| {
        if (try integer(query, 1) != timestamp) return error.PinChanged;
    } else if (!query.isNull(1)) return error.PinChanged;
    if (try query.step()) return error.IncompatibleControlABI;
}

pub fn beginEmbeddedSwap(db: sqlite.Db, gpa: Allocator, pin: wire.Pin, swapping_at: u64) !void {
    if (!db.inTransaction()) return error.TransactionRequired;
    if (swapping_at == 0 or swapping_at > wire.max_integer) return error.InvalidSwappingAt;
    try requirePreparedPin(db, gpa, pin);
    try changePreparedStatus(db, pin, "swapping", null, swapping_at);
    try requirePin(db, gpa, pin, "swapping", swapping_at);
}

pub fn failPrecommit(db: sqlite.Db, gpa: Allocator, pin: wire.Pin, reason: []const u8) !void {
    if (!db.inTransaction()) return error.TransactionRequired;
    try requirePreparedPin(db, gpa, pin);
    try changePreparedStatus(db, pin, "failed", reason, null);
    try requirePinState(db, gpa, pin, "failed", null);
    const query = try db.prepare("SELECT reason FROM main.update_requests WHERE CAST(id AS BLOB) = CAST(?1 AS BLOB)");
    defer query.finalize();
    try query.bindText(1, pin.id);
    if (!try query.step() or c.sqlite3_column_type(query.handle, 0) != 3 or !std.mem.eql(u8, (try query.text(0)).?, reason)) return error.PinChanged;
    if (try query.step()) return error.IncompatibleControlABI;
}

fn changePreparedStatus(db: sqlite.Db, pin: wire.Pin, status: []const u8, reason: ?[]const u8, swapping_at: ?u64) !void {
    const query = try db.prepare(
        "UPDATE main.update_requests SET status=?1, reason=COALESCE(?2,reason), swapping_at=?3 WHERE CAST(id AS BLOB)=CAST(?4 AS BLOB)" ++
            " AND CAST(repo AS BLOB)=CAST(?5 AS BLOB) AND CAST(branch AS BLOB)=CAST(?6 AS BLOB)" ++
            " AND CAST(commit_sha AS BLOB)=CAST(?7 AS BLOB) AND CAST(created_by AS BLOB)=CAST(?8 AS BLOB) AND created_at=?9" ++
            " AND CAST(decided_by AS BLOB) IS CAST(?10 AS BLOB) AND decided_at IS ?11" ++
            " AND CAST(flagged_paths AS BLOB)=CAST(?12 AS BLOB) AND CAST(status AS BLOB)=CAST('verifying' AS BLOB) AND swapping_at IS NULL RETURNING id",
    );
    defer query.finalize();
    try query.bindText(1, status);
    if (reason) |value| try query.bindText(2, value) else try query.bindNull(2);
    if (swapping_at) |value| try query.bindInt(3, @intCast(value)) else try query.bindNull(3);
    try query.bindText(4, pin.id);
    try query.bindText(5, pin.repo);
    try query.bindText(6, pin.branch);
    try query.bindText(7, pin.commitSha);
    try query.bindText(8, pin.createdBy);
    try query.bindInt(9, @intCast(pin.createdAt));
    if (pin.decidedBy) |value| try query.bindText(10, value) else try query.bindNull(10);
    if (pin.decidedAt) |value| try query.bindInt(11, @intCast(value)) else try query.bindNull(11);
    try query.bindText(12, pin.flaggedPathsJson);
    if (!try query.step()) return error.PinChanged;
    if (try query.step()) return error.IncompatibleControlABI;
}

fn hashInteger(hash: *Sha256, number: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, number, .big);
    hash.update(&bytes);
}

fn fingerprint(db: sqlite.Db, layout: Schema, pin: wire.Pin, omit_status: bool) ![32]u8 {
    const query = try db.prepare("SELECT * FROM main.update_requests ORDER BY CAST(id AS BLOB)");
    defer query.finalize();
    if (c.sqlite3_column_count(query.handle) != layout.count) return error.IncompatibleControlABI;
    var hash = Sha256.init(.{});
    hashInteger(&hash, @intCast(layout.count));
    while (try query.step()) {
        hash.update(&.{0xff});
        const target = if (try query.text(layout.id)) |id| std.mem.eql(u8, id, pin.id) else false;
        var index: c_int = 0;
        while (index < layout.count) : (index += 1) {
            if (omit_status and target and index == layout.status) continue;
            const kind = c.sqlite3_column_type(query.handle, index);
            hash.update(&.{@intCast(kind)});
            switch (kind) {
                1 => hashInteger(&hash, @bitCast(query.int(index))),
                2 => hashInteger(&hash, @bitCast(query.real(index))),
                3, 4 => {
                    const bytes = (if (kind == 3) try query.text(index) else try query.blob(index)) orelse return error.IncompatibleControlABI;
                    hashInteger(&hash, bytes.len);
                    hash.update(bytes);
                },
                5 => {},
                else => return error.IncompatibleControlABI,
            }
        }
    }
    return hash.finalResult();
}

fn changeStatus(db: sqlite.Db, pin: wire.Pin, swapping_at: u64, status: []const u8) !void {
    const query = try db.prepare(
        "UPDATE main.update_requests SET status = ?1 WHERE CAST(id AS BLOB) = CAST(?2 AS BLOB)" ++
            " AND CAST(repo AS BLOB) = CAST(?3 AS BLOB) AND CAST(branch AS BLOB) = CAST(?4 AS BLOB)" ++
            " AND CAST(commit_sha AS BLOB) = CAST(?5 AS BLOB) AND CAST(created_by AS BLOB) = CAST(?6 AS BLOB) AND created_at = ?7" ++
            " AND CAST(decided_by AS BLOB) IS CAST(?8 AS BLOB) AND decided_at IS ?9" ++
            " AND CAST(flagged_paths AS BLOB) = CAST(?10 AS BLOB) AND CAST(status AS BLOB) = CAST('swapping' AS BLOB) AND swapping_at = ?11 RETURNING id",
    );
    defer query.finalize();
    try query.bindText(1, status);
    try query.bindText(2, pin.id);
    try query.bindText(3, pin.repo);
    try query.bindText(4, pin.branch);
    try query.bindText(5, pin.commitSha);
    try query.bindText(6, pin.createdBy);
    try query.bindInt(7, @intCast(pin.createdAt));
    if (pin.decidedBy) |value| try query.bindText(8, value) else try query.bindNull(8);
    if (pin.decidedAt) |value| try query.bindInt(9, @intCast(value)) else try query.bindNull(9);
    try query.bindText(10, pin.flaggedPathsJson);
    try query.bindInt(11, @intCast(swapping_at));
    if (!try query.step()) return error.PinChanged;
    if (try query.step()) return error.IncompatibleControlABI;
}

fn rollback(db: sqlite.Db) !void {
    db.rollback() catch return error.RollbackUnconfirmed;
    if (db.inTransaction()) return error.RollbackUnconfirmed;
}

fn trial(db: sqlite.Db, gpa: Allocator, layout: Schema, pin: wire.Pin, swapping_at: u64, status: []const u8, before: [32]u8) !void {
    try requirePin(db, gpa, pin, "swapping", swapping_at);
    try changeStatus(db, pin, swapping_at, status);
    try requirePin(db, gpa, pin, status, swapping_at);
    if (!std.mem.eql(u8, &before, &try fingerprint(db, layout, pin, true))) return error.ControlRowsChanged;
    const foreign_keys = try db.prepare("PRAGMA main.foreign_key_check");
    defer foreign_keys.finalize();
    if (try foreign_keys.step()) return error.IncompatibleControlABI;
}

pub fn probeABI(db: sqlite.Db, gpa: Allocator, pin: wire.Pin, swapping_at: u64) !void {
    if (db.inTransaction()) return error.UnexpectedTransaction;
    try wire.validatePin(gpa, pin);
    for (statuses) |status| {
        try db.begin();
        const layout = schema(db) catch |err| {
            try rollback(db);
            return err;
        };
        const before = fingerprint(db, layout, pin, false) catch |err| {
            try rollback(db);
            return err;
        };
        const preserved = fingerprint(db, layout, pin, true) catch |err| {
            try rollback(db);
            return err;
        };
        const attempt = trial(db, gpa, layout, pin, swapping_at, status, preserved);
        try rollback(db);
        if (!std.mem.eql(u8, &before, &try fingerprint(db, layout, pin, false))) return error.RollbackUnconfirmed;
        try requirePin(db, gpa, pin, "swapping", swapping_at);
        try attempt;
    }
}

pub fn commitTerminal(db: sqlite.Db, gpa: Allocator, pin: wire.Pin, swapping_at: u64, outcome: wire.Outcome) !void {
    if (db.inTransaction()) return error.UnexpectedTransaction;
    if (try db.synchronousLevel() < 2) return error.DurableConnectionRequired;
    try wire.validatePin(gpa, pin);
    try db.begin();
    const layout = schema(db) catch |err| {
        try rollback(db);
        return err;
    };
    const preserved = fingerprint(db, layout, pin, true) catch |err| {
        try rollback(db);
        return err;
    };
    trial(db, gpa, layout, pin, swapping_at, @tagName(outcome), preserved) catch |err| {
        try rollback(db);
        return err;
    };
    db.commit() catch {
        if (db.inTransaction()) try rollback(db);
        return error.CommitUnconfirmed;
    };
    if (db.inTransaction()) return error.CommitUnconfirmed;
    try requirePin(db, gpa, pin, @tagName(outcome), swapping_at);
    if (!std.mem.eql(u8, &preserved, &try fingerprint(db, layout, pin, true))) return error.CommitUnconfirmed;
}
