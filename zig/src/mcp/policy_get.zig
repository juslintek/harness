const std = @import("std");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const orgs = @import("../orgs/repo.zig");
const policies = @import("../policies/explain.zig");
const policy_resolve = @import("../policies/resolve.zig");
const JsNum = @import("../usage/routes.zig").JsNum;

pub const isKey = policies.isKey;

const Args = struct {
    arena: std.mem.Allocator,
    member_id: []const u8,
    org_id: []const u8,
    key: ?[]const u8,
};

const Value = struct {
    value: std.json.Value,

    pub fn jsonStringify(self: Value, jw: anytype) !void {
        switch (self.value) {
            .float => |number| try jw.write(JsNum{ .value = number }),
            .integer => |number| try jw.write(JsNum{ .value = @floatFromInt(number) }),
            else => try jw.write(self.value),
        }
    }
};

fn writePolicy(jw: *std.json.Stringify, row: policies.Effective) !void {
    try jw.beginObject();
    try jw.objectField("key");
    try jw.write(row.key);
    try jw.objectField("value");
    try jw.write(Value{ .value = row.value });
    try jw.objectField("layer");
    try jw.write(row.layer);
    try jw.objectField("chain");
    try jw.beginArray();
    for (row.chain) |item| {
        try jw.write(.{ .layer = item.layer, .targetId = item.targetId, .value = Value{ .value = item.value } });
    }
    try jw.endArray();
    try jw.endObject();
}

fn explain(db: sqlite.Db, args: Args) ![]const u8 {
    const member = try orgs.memberById(db, args.arena, args.member_id) orelse return error.NotFound;
    if (!std.mem.eql(u8, member.orgId, args.org_id)) return error.MemberNotInOrg;
    const items = try policies.list(db, args.arena, .{
        .org_id = args.org_id,
        .member_id = args.member_id,
        .team_id = try policy_resolve.teamOfMember(db, args.arena, args.member_id, args.org_id),
    }, .{ .key = args.key, .reject_unknown_autonomy = true });

    var out: std.Io.Writer.Allocating = .init(args.arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try jw.beginArray();
    for (items) |row| try writePolicy(&jw, row);
    try jw.endArray();
    return out.written();
}

pub fn get(arena: std.mem.Allocator, app: *app_mod.App, member_id: []const u8, org_id: []const u8, key: ?[]const u8) ![]const u8 {
    return codes.run(app, Args{ .arena = arena, .member_id = member_id, .org_id = org_id, .key = key }, explain);
}
