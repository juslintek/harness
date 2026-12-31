const std = @import("std");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const heartbeat = @import("../heartbeat/repo.zig");
const ids = @import("../ids.zig");
const orgs = @import("../orgs/repo.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

fn reviewer(db: sqlite.Db, arena: Allocator, org_id: []const u8, author_id: []const u8) !?[]const u8 {
    const positions = try orgs.positions(db, arena, org_id);
    for (positions) |mine| {
        if (mine.memberId == null or !eql(u8, mine.memberId.?, author_id)) continue;
        var parent = mine.reportsTo;
        for (0..32) |_| {
            const id = parent orelse break;
            const position = for (positions) |candidate| {
                if (eql(u8, candidate.id, id)) break candidate;
            } else break;
            parent = position.reportsTo;
            const member_id = position.memberId orelse continue;
            const member = try orgs.memberById(db, arena, member_id) orelse continue;
            if (eql(u8, member.orgId, org_id) and !eql(u8, member.id, author_id) and
                member.kind == .agent and !member.paused and member.role != .viewer) return member.id;
        }
    }

    const stmt = try codes.prepared(db,
        \\SELECT m.id FROM members m
        \\WHERE m.org_id = ?1 AND m.id <> ?2 AND m.kind = 'agent' AND m.paused = 0 AND m.role <> 'viewer'
        \\AND EXISTS (
        \\    SELECT 1 FROM team_members author JOIN team_members peer USING (team_id)
        \\    JOIN teams t ON t.id = author.team_id AND t.org_id = m.org_id
        \\    WHERE author.member_id = ?2 AND peer.member_id = m.id
        \\)
        \\ORDER BY m.created_at, m.id LIMIT 1
    , &.{ .{ .text = org_id }, .{ .text = author_id } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return stmt.textAlloc(arena, 0);
}

pub fn enqueue(
    db: sqlite.Db,
    io: std.Io,
    arena: Allocator,
    org_id: []const u8,
    author_id: []const u8,
    task_id: []const u8,
    lesson_ids: []const []const u8,
    now: i64,
) !void {
    const member_id = try reviewer(db, arena, org_id, author_id) orelse return;
    const detail = try std.json.Stringify.valueAlloc(arena, .{ .lessonIds = lesson_ids }, .{});
    try heartbeat.insertWake(db, io, .{
        .member_id = member_id,
        .reason = .lesson_review,
        .task_id = task_id,
        .detail = detail,
        .status = .pending,
        .now = now,
    });
}

const Recovery = struct {
    io: std.Io,
    arena: Allocator,
    now: i64,

    fn run(db: sqlite.Db, ctx: Recovery) !void {
        const Batch = struct { org: []const u8, author: []const u8, task: []const u8, ids_json: []const u8 };
        var pending: std.ArrayList(Batch) = .empty;
        {
            const stmt = try db.prepare(
                \\SELECT l.org_id, l.author_id, l.task_id, json_group_array(l.id ORDER BY l.created_at, l.id)
                \\FROM lessons l
                \\JOIN members m ON m.id = l.author_id AND m.org_id = l.org_id
                \\WHERE l.status = 'pending' AND NOT EXISTS (
                \\    SELECT 1 FROM wakeups w,
                \\    json_each(CASE WHEN json_valid(w.detail) THEN w.detail ELSE '{}' END, '$.lessonIds') j
                \\    WHERE w.reason = 'lesson_review' AND w.task_id = l.task_id
                \\    AND w.status IN ('pending', 'started', 'done') AND j.value = l.id
                \\)
                \\GROUP BY l.org_id, l.author_id, l.task_id
            );
            defer stmt.finalize();
            while (try stmt.step()) try pending.append(ctx.arena, .{
                .org = (try stmt.textAlloc(ctx.arena, 0)) orelse return error.CorruptRow,
                .author = (try stmt.textAlloc(ctx.arena, 1)) orelse return error.CorruptRow,
                .task = (try stmt.textAlloc(ctx.arena, 2)) orelse return error.CorruptRow,
                .ids_json = (try stmt.textAlloc(ctx.arena, 3)) orelse return error.CorruptRow,
            });
        }
        for (pending.items) |batch| {
            const lesson_ids = try std.json.parseFromSliceLeaky([]const []const u8, ctx.arena, batch.ids_json, .{});
            try enqueue(db, ctx.io, ctx.arena, batch.org, batch.author, batch.task, lesson_ids, ctx.now);
        }
    }
};

pub fn recover(app: *app_mod.App, arena: Allocator) !void {
    try codes.runTx(app, Recovery{ .io = app.io, .arena = arena, .now = ids.nowMs(app.io) }, Recovery.run);
}
