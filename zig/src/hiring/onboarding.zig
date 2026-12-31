const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const orgs = @import("../orgs/repo.zig");
const policies = @import("../policies/explain.zig");
const profiles = @import("../profiles/repo.zig");
const guard = @import("../orgs/guard.zig");
const repo = @import("repo.zig");

fn joinValues(out: *std.Io.Writer, values: []const std.json.Value) !void {
    for (values, 0..) |value, i| {
        if (i > 0) try out.writeAll(", ");
        try out.writeAll(value.string);
    }
}

fn teammates(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, member_id: []const u8, out: *std.Io.Writer) !void {
    const stmt = try codes.prepared(db,
        \\SELECT m.id, m.handle, m.display_name FROM team_members tm JOIN members m ON m.id = tm.member_id
        \\WHERE tm.team_id = ?1 AND m.id <> ?2 AND m.org_id = ?3 ORDER BY m.created_at, m.id
    , &.{ .{ .text = head.team_id }, .{ .text = member_id }, .{ .text = head.org_id } });
    defer stmt.finalize();
    while (try stmt.step()) {
        const id = try repo.required(stmt, ctx.arena, 0);
        try out.print("\n- @{s} ({s})", .{ try repo.required(stmt, ctx.arena, 1), try repo.required(stmt, ctx.arena, 2) });
        const profile = try profiles.summaryOfMember(db, ctx.arena, id, head.org_id) orelse continue;
        const card = profile.card orelse continue;
        if (card != .object) continue;
        const summary = card.object.get("summary") orelse continue;
        if (summary == .string and summary.string.len > 0) try out.print(": {s}", .{summary.string});
    }
}

fn answers(db: sqlite.Db, head: repo.Head, candidate: []const u8, out: *std.Io.Writer) !void {
    const stmt = try codes.prepared(db,
        \\SELECT COALESCE(q.body, ''), a.body FROM interview_answers a
        \\LEFT JOIN interview_questions q ON q.id = a.question_id AND q.request_id = ?1
        \\WHERE a.candidate_id = ?2 ORDER BY a.created_at, a.rowid
    , &.{ .{ .text = head.id }, .{ .text = candidate } });
    defer stmt.finalize();
    while (try stmt.step()) {
        try out.print("\n- Q: {s}\n  A: {s}", .{
            try stmt.text(0) orelse return error.CorruptRow,
            try stmt.text(1) orelse return error.CorruptRow,
        });
    }
}

fn limitPack(utf8: []const u8) []const u8 {
    var units: usize = 0;
    var at: usize = 0;
    while (at < utf8.len) {
        const bytes = std.unicode.utf8ByteSequenceLength(utf8[at]) catch return utf8[0..at];
        units += if (bytes == 4) @as(usize, 2) else 1;
        if (units > 6000) break;
        at += bytes;
    }
    return utf8[0..at];
}

pub fn pack(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, member_id: []const u8, candidate: []const u8, manager: ?orgs.PositionRow) ![]const u8 {
    const org = try orgs.orgById(db, ctx.arena, head.org_id) orelse return error.CorruptRow;
    const team = try guard.teamOf(db, ctx, head.org_id, head.team_id) orelse return error.CorruptRow;
    var writer: std.Io.Writer.Allocating = .init(ctx.arena);
    const out = &writer.writer;
    const spec = head.spec;
    try out.print("# Welcome to {s}, team {s}\n\nYou are the {s}. {s}\n", .{ org.name, team.name, spec.title, spec.summary });
    if (spec.mustHave.len > 0) {
        try out.writeAll("Must have: ");
        try joinValues(out, spec.mustHave);
        try out.writeByte('.');
    }
    try out.writeAll("\nTask types: ");
    try joinValues(out, spec.taskTypes);
    try out.writeAll(".\n\n");

    const holder = if (manager) |position|
        if (position.memberId) |id| try orgs.memberById(db, ctx.arena, id) else null
    else
        null;
    if (holder) |member| {
        try out.print("You report to @{s}.", .{member.handle});
    } else {
        try out.writeAll("You report to the team's human admins.");
    }
    try out.writeAll("\n\n## Teammates");
    try teammates(db, ctx, head, member_id, out);
    try out.writeAll("\n\n## Team projects");
    for (try orgs.projects(db, ctx.arena, head.org_id)) |project| {
        if (!std.mem.eql(u8, project.teamId orelse continue, head.team_id)) continue;
        try out.print("\n- {s}: {s}", .{ project.key, project.name });
        if (project.repo) |url| if (url.len > 0) try out.print(" ({s})", .{url});
    }
    try out.writeAll("\n\n## Policies");
    for (try policies.list(db, ctx.arena, .{ .org_id = head.org_id, .team_id = head.team_id, .member_id = member_id }, .{})) |policy| {
        try out.print("\n- {s}: ", .{policy.key});
        if (policy.value == .float) {
            try out.print("{d}", .{policy.value.float});
        } else {
            try std.json.Stringify.value(policy.value, .{}, out);
        }
        try out.print(" ({s})", .{policy.layer});
    }
    try out.writeAll("\n\nUse the harness MCP tools; ask ");
    if (holder) |member| {
        try out.print("@{s}", .{member.handle});
    } else {
        try out.writeAll("a human admin");
    }
    try out.writeAll(" when blocked.\n\n## Your interview");
    try answers(db, head, candidate, out);
    return limitPack(writer.written());
}
