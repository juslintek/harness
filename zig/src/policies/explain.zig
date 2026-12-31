const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;

pub const Key = enum {
    autonomy,
    @"hiring.decision",
    @"hiring.autoMinScore",
    @"router.allowedRuntimes",
    @"router.failover",
    @"router.accountPolicy",
    @"heartbeat.maxRunsPerHour",

    fn default(self: Key) std.json.Value {
        return switch (self) {
            .autonomy => .{ .string = "full" },
            .@"hiring.decision" => .{ .string = "manager" },
            .@"hiring.autoMinScore" => .{ .float = 3.5 },
            .@"router.allowedRuntimes" => .null,
            .@"router.failover" => .{ .bool = true },
            .@"router.accountPolicy" => .{ .string = "spread" },
            .@"heartbeat.maxRunsPerHour" => .{ .integer = 20 },
        };
    }
};

pub const Context = struct {
    org_id: []const u8,
    team_id: ?[]const u8 = null,
    member_id: ?[]const u8 = null,
    task_id: ?[]const u8 = null,
};

pub const Layer = enum { harness, org, team, agent, task };
const ChainItem = struct { layer: Layer, targetId: []const u8, value: std.json.Value };
const Row = struct { item: ChainItem, set_by: []const u8 };

pub const Effective = struct {
    key: []const u8,
    value: std.json.Value,
    layer: []const u8,
    targetId: ?[]const u8,
    setBy: ?[]const u8,
    chain: []const ChainItem,
};

pub fn isKey(key: []const u8) bool {
    return std.meta.stringToEnum(Key, key) != null;
}

fn targetFor(layer: Layer, ctx: Context) ?[]const u8 {
    return switch (layer) {
        .harness => "",
        .org => ctx.org_id,
        .team => ctx.team_id,
        .agent => ctx.member_id,
        .task => ctx.task_id,
    };
}

fn rowFor(db: sqlite.Db, arena: Allocator, layer: Layer, target: []const u8, key: []const u8) !?Row {
    const stmt = try codes.prepared(db, "SELECT value, set_by FROM policies WHERE layer = ?1 AND target_id = ?2 AND key = ?3", &.{
        .{ .text = @tagName(layer) },
        .{ .text = target },
        .{ .text = key },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const raw = try stmt.textAlloc(arena, 0) orelse return error.CorruptPolicy;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CorruptPolicy,
    };
    return .{
        .item = .{ .layer = layer, .targetId = target, .value = value },
        .set_by = try stmt.textAlloc(arena, 1) orelse return error.CorruptPolicy,
    };
}

pub fn autonomyRank(value: std.json.Value) ?i32 {
    if (value != .string) return null;
    if (std.mem.eql(u8, value.string, "full")) return 0;
    if (std.mem.eql(u8, value.string, "supervised")) return 1;
    if (std.mem.eql(u8, value.string, "strict")) return 2;
    return null;
}

pub const Options = struct {
    key: ?[]const u8 = null,
    reject_unknown_autonomy: bool = false,
};

fn effective(db: sqlite.Db, arena: Allocator, ctx: Context, key: Key, reject_unknown_autonomy: bool, stop: ?Layer) !Effective {
    var chain: std.ArrayList(ChainItem) = .empty;
    var winner: ?Row = null;
    for (std.enums.values(Layer)) |layer| {
        if (layer == stop) break;
        const target = targetFor(layer, ctx) orelse continue;
        const row = try rowFor(db, arena, layer, target, @tagName(key)) orelse continue;
        try chain.append(arena, row.item);
        if (key == .autonomy) {
            const rank = autonomyRank(row.item.value);
            if (reject_unknown_autonomy and rank == null) return error.CorruptPolicy;
            if (winner) |previous| {
                const previous_rank = autonomyRank(previous.item.value);
                if ((rank orelse -1) <= (previous_rank orelse -1)) continue;
            }
        }
        winner = row;
    }
    return if (winner) |row| .{
        .key = @tagName(key),
        .value = row.item.value,
        .layer = @tagName(row.item.layer),
        .targetId = row.item.targetId,
        .setBy = row.set_by,
        .chain = chain.items,
    } else .{
        .key = @tagName(key),
        .value = key.default(),
        .layer = "default",
        .targetId = null,
        .setBy = null,
        .chain = chain.items,
    };
}

pub fn autonomy(db: sqlite.Db, arena: Allocator, ctx: Context) !Effective {
    return effective(db, arena, ctx, .autonomy, true, null);
}

pub fn autonomyParent(db: sqlite.Db, arena: Allocator, ctx: Context, layer: Layer) !Effective {
    return effective(db, arena, ctx, .autonomy, false, layer);
}

pub fn list(db: sqlite.Db, arena: Allocator, ctx: Context, options: Options) ![]Effective {
    var items: std.ArrayList(Effective) = .empty;
    for (std.enums.values(Key)) |key| {
        if (options.key) |filter| if (!std.mem.eql(u8, @tagName(key), filter)) continue;
        try items.append(arena, try effective(db, arena, ctx, key, options.reject_unknown_autonomy, null));
    }
    return items.items;
}
