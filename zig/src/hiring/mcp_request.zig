const std = @import("std");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const tools = @import("../mcp/tools.zig");
const triage = @import("../router/triage.zig");
const write = @import("write.zig");

const Value = std.json.Value;

const Issues = struct {
    arena: std.mem.Allocator,
    items: std.ArrayList([]const u8) = .empty,

    fn add(self: *Issues, comptime format: []const u8, args: anytype) !void {
        try self.items.append(self.arena, try std.fmt.allocPrint(self.arena, format, args));
    }

    fn text(self: *Issues, value: ?Value, path: []const u8, max: ?usize) ![]const u8 {
        if (value == null or value.? != .string) {
            try self.add("Invalid input: expected string, received {s} at {s}", .{ tools.jsKind(value), path });
            return "";
        }
        const string = value.?.string;
        if (max) |limit| {
            if (string.len == 0) {
                try self.add("Too small: expected string to have >=1 characters at {s}", .{path});
            } else if (try parity.codePoints(string) > limit) {
                try self.add("Too big: expected string to have <={d} characters at {s}", .{ limit, path });
            }
        }
        return string;
    }

    fn option(self: *Issues, comptime Enum: type, value: ?Value, path: []const u8) ![]const u8 {
        if (value) |v| if (v == .string and std.meta.stringToEnum(Enum, v.string) != null) return v.string;
        const options = comptime blk: {
            var choices: []const u8 = "";
            for (@typeInfo(Enum).@"enum".field_names, 0..) |name, index|
                choices = choices ++ (if (index == 0) "" else "|") ++ "\"" ++ name ++ "\"";
            break :blk choices;
        };
        try self.add("Invalid option: expected one of {s} at {s}", .{ options, path });
        return "";
    }

    fn list(self: *Issues, value: ?Value, comptime path: []const u8, comptime Item: type, min: usize, max: usize) ![]const Value {
        if (value == null or value.? != .array) {
            try self.add("Invalid input: expected array, received {s} at " ++ path, .{tools.jsKind(value)});
            return &.{};
        }
        const items = value.?.array.items;
        if (items.len < min) {
            try self.add("Too small: expected array to have >={d} items at " ++ path, .{min});
        } else if (items.len > max) {
            try self.add("Too big: expected array to have <={d} items at " ++ path, .{max});
        } else {
            for (items, 0..) |item, index| {
                var buf: [32]u8 = undefined;
                const item_path = try std.fmt.bufPrint(&buf, path ++ "[{d}]", .{index});
                if (Item == []const u8) {
                    _ = try self.text(item, item_path, 80);
                } else {
                    _ = try self.option(Item, item, item_path);
                }
            }
        }
        return items;
    }
};

pub fn run(ctx: *tools.Ctx) anyerror!tools.Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    var issues: Issues = .{ .arena = ctx.arena };
    const team = if (args.get("team")) |value| try issues.text(value, "team", null) else null;
    const title = try issues.text(args.get("title"), "title", 60);
    const specialty = try issues.option(triage.Specialty, args.get("specialty"), "specialty");
    const summary = try issues.text(args.get("summary"), "summary", 500);
    const must_have = if (args.get("mustHave")) |value| try issues.list(value, "mustHave", []const u8, 0, 6) else &.{};
    const task_types = try issues.list(args.get("taskTypes"), "taskTypes", triage.TaskType, 1, 4);
    if (issues.items.items.len != 0) return .{
        .is_error = true,
        .text = try std.fmt.allocPrint(ctx.arena, "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}", .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items.items) }),
    };

    if (tools.requireScope(ctx)) |refused| return refused;
    if (ctx.identity.candidate_id != null) return tools.no_member;
    const app = ctx.app;
    const request: write.OpenRequest = .{
        .ctx = .{ .arena = ctx.arena, .actor = .{}, .io = app.io, .now = ids.nowMs(app.io) },
        .source = .{ .mcp = .{
            .org_id = ctx.identity.org_id orelse return tools.no_member,
            .member_id = ctx.identity.member_id orelse return tools.no_member,
            .team = team,
            .spec = .{ .title = title, .specialty = specialty, .summary = summary, .mustHave = must_have, .taskTypes = task_types },
        } },
    };
    const result = write.intake(app, request, ctx.deps.hiring_agents, ctx.deps.hiring_interview) catch |err| return .{
        .is_error = true,
        .text = switch (err) {
            error.NotFound => "token has no member",
            error.Forbidden => "not allowed to request a hire",
            error.NoTeam => "you are in no team",
            error.SeveralTeams => "you are in several teams: pass team",
            error.UnknownMemberTeam => "unknown team, or you are not in it",
            else => write.intakeFailure(err) orelse return err,
        },
    };
    return .{ .text = try std.json.Stringify.valueAlloc(ctx.arena, .{ .hire = result.hire, .status = result.status, .candidates = result.candidates }, .{}) };
}
