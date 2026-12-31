const std = @import("std");
const decision = @import("../memory/lesson_decide.zig");
const store = @import("../memory/lesson_store.zig");
const tools = @import("tools.zig");

fn refuse(text: []const u8) tools.Result {
    return .{ .is_error = true, .text = text };
}

pub fn run(ctx: *tools.Ctx) !tools.Result {
    const args: std.json.ObjectMap = if (ctx.args) |value| value.object else .empty;
    var issues: std.ArrayList([]const u8) = .empty;
    if (!args.contains("lessonId")) try issues.append(ctx.arena, "Invalid input: expected string, received undefined at lessonId");
    const id = try tools.taskStringArg(ctx.arena, &issues, "lessonId", args.get("lessonId"), false, null);
    const requested = args.get("decision");
    const chosen = if (requested) |value|
        if (value == .string) std.meta.stringToEnum(decision.Decision, value.string) else null
    else
        null;
    if (chosen == null) try issues.append(ctx.arena, "Invalid option: expected one of \"accept\"|\"reject\" at decision");
    if (!args.contains("reason")) try issues.append(ctx.arena, "Invalid input: expected string, received undefined at reason");
    const reason = try tools.taskStringArg(ctx.arena, &issues, "reason", args.get("reason"), false, 500);
    const body = try tools.taskStringArg(ctx.arena, &issues, "body", args.get("body"), false, null);
    if (issues.items.len != 0) return refuse(try std.fmt.allocPrint(
        ctx.arena,
        "MCP error -32602: Input validation error: Invalid arguments for tool {s}: {s}",
        .{ ctx.tool.name, try std.mem.join(ctx.arena, "\n", issues.items) },
    ));
    if (tools.requireScope(ctx)) |refusal| return refusal;
    if (chosen.? == .accept and ctx.home == null) return refuse("memory vault is unavailable");

    const reviewed = store.decide(ctx.app, ctx.home orelse "", .{
        .arena = ctx.arena,
        .lesson_id = id.?,
        .input = .{ .decision = chosen.?, .reason = reason.?, .body = body },
        .source = .{ .agent = ctx.identity },
    }) catch |err| return refuse(switch (err) {
        error.TokenInvalid => "run token is no longer valid",
        error.ScopeMissing => "token lacks memory scope",
        error.TokenNoMember => "token has no member",
        error.OrgMismatch, error.AgentMissing => "token does not match the member",
        error.ForbiddenRole => "you are not allowed to do that here",
        error.Forbidden => "you cannot review this lesson",
        error.LessonNotFound => "no such lesson",
        error.AlreadyDecided => "already decided",
        error.AuthorGone => "the author is gone",
        error.InvalidLessonBody => "a lesson is 20 to 600 characters",
        error.LessonNameConflict => "too many lessons share this file name",
        else => return err,
    });
    if (ctx.deps.on_memory_change) |publish| publish(ctx.deps.memory_change_ctx, reviewed.orgId);
    return .{ .text = try std.fmt.allocPrint(ctx.arena, "{s} lesson {s}", .{ reviewed.status, reviewed.id }) };
}
