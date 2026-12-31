const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const policy = @import("explain.zig");
const resolve = @import("resolve.zig");
const JsNum = @import("../usage/routes.zig").JsNum;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Target = struct {
    layer: policy.Layer,
    id: []const u8,
    key: policy.Key,

    fn params(self: Target) [3]codes.Param {
        return .{ .{ .text = @tagName(self.layer) }, .{ .text = self.id }, .{ .text = @tagName(self.key) } };
    }
};

fn inOrg(db: sqlite.Db, comptime table: []const u8, id: []const u8, org_id: []const u8) !bool {
    return codes.exists(db, "SELECT 1 FROM " ++ table ++ " WHERE id = ?1 AND org_id = ?2", &.{ .{ .text = id }, .{ .text = org_id } });
}

fn taskContext(db: sqlite.Db, arena: Allocator, org_id: []const u8, id: []const u8) !?policy.Context {
    const stmt = try codes.prepared(db,
        \\SELECT m.id FROM tasks t LEFT JOIN members m ON m.id = t.assignee_id AND m.org_id = t.org_id
        \\WHERE t.id = ?1 AND t.org_id = ?2
    , &.{ .{ .text = id }, .{ .text = org_id } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const member_id = try stmt.textAlloc(arena, 0);
    var team_id = try resolve.teamOfTask(db, arena, id, org_id);
    if (team_id == null) {
        if (member_id) |member| team_id = try resolve.teamOfMember(db, arena, member, org_id);
    }
    return .{ .org_id = org_id, .task_id = id, .member_id = member_id, .team_id = team_id };
}

pub fn orgContext(db: sqlite.Db, arena: Allocator, org_id: []const u8, target: Target) !?policy.Context {
    const id = target.id;
    return switch (target.layer) {
        .harness => null,
        .org => if (std.mem.eql(u8, id, org_id)) .{ .org_id = org_id } else null,
        .team => if (try inOrg(db, "teams", id, org_id)) .{ .org_id = org_id, .team_id = id } else null,
        .agent => if (try inOrg(db, "members", id, org_id)) .{
            .org_id = org_id,
            .member_id = id,
            .team_id = try resolve.teamOfMember(db, arena, id, org_id),
        } else null,
        .task => try taskContext(db, arena, org_id, id),
    };
}

fn oneOf(value: Value, comptime choices: []const []const u8) bool {
    if (value != .string) return false;
    for (choices) |choice| if (std.mem.eql(u8, value.string, choice)) return true;
    return false;
}

fn allowedRuntimes(value: Value) bool {
    if (value == .null) return true;
    if (value != .array) return false;
    for (value.array.items) |item| {
        if (item != .string or item.string.len == 0) return false;
    }
    return true;
}

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

pub fn validated(key: policy.Key, value: Value) ?Value {
    switch (key) {
        .@"hiring.autoMinScore" => {
            const score = number(value) orelse return null;
            if (!(score >= 0 and score <= 5)) return null;
            return if (score == @trunc(score)) .{ .integer = @intFromFloat(score) } else .{ .float = score };
        },
        .@"heartbeat.maxRunsPerHour" => {
            const cap = number(value) orelse return null;
            if (!(cap >= 1 and cap <= 200) or cap != @trunc(cap)) return null;
            return .{ .integer = @intFromFloat(cap) };
        },
        else => {},
    }
    const valid = switch (key) {
        .autonomy => policy.autonomyRank(value) != null,
        .@"hiring.decision" => oneOf(value, &.{ "auto", "manager", "human" }),
        .@"router.allowedRuntimes" => allowedRuntimes(value),
        .@"router.failover" => value == .bool,
        .@"router.accountPolicy" => oneOf(value, &.{ "spread", "drain", "expiring" }),
        .@"hiring.autoMinScore", .@"heartbeat.maxRunsPerHour" => unreachable,
    };
    return if (valid) value else null;
}

pub fn encodeValue(arena: Allocator, value: Value) ![]const u8 {
    return switch (value) {
        .float => |n| std.json.Stringify.valueAlloc(arena, JsNum{ .value = n }, .{}),
        else => std.json.Stringify.valueAlloc(arena, value, .{}),
    };
}

pub fn set(db: sqlite.Db, arena: Allocator, io: std.Io, now: i64, target: Target, ctx: ?policy.Context, raw: Value, setter: []const u8) !?[]const u8 {
    const value = validated(target.key, raw) orelse return "invalid value";
    if (ctx) |context| {
        if (target.key == .autonomy) {
            const parent = try policy.autonomyParent(db, arena, context, target.layer);
            if (policy.autonomyRank(value).? < (policy.autonomyRank(parent.value) orelse -1)) {
                return try std.fmt.allocPrint(arena, "looser than {s}", .{parent.layer});
            }
        }
    }

    const id = ids.uuidV7(io);
    const encoded = try encodeValue(arena, value);
    const fields = [_]codes.Param{
        .{ .text = &id }, .{ .text = encoded }, .{ .text = setter }, .{ .int = now },
    };
    try codes.execute(db,
        \\INSERT INTO policies (layer, target_id, key, id, value, set_by, updated_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?)
        \\ON CONFLICT (layer, target_id, key) DO UPDATE SET
        \\  value = excluded.value, set_by = excluded.set_by, updated_at = excluded.updated_at
    , &(target.params() ++ fields));
    return null;
}

pub fn clear(db: sqlite.Db, target: Target) !void {
    try codes.execute(db, "DELETE FROM policies WHERE layer = ? AND target_id = ? AND key = ?", &target.params());
}
