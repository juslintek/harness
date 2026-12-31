const std = @import("std");
const app_mod = @import("../app.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const budgets = @import("../usage/budget_routes.zig");

const Args = struct {
    arena: std.mem.Allocator,
    now: i64,
    org_id: []const u8,
    member_id: []const u8,
};

const Card = struct {
    summary: []const u8,
    specialties: []const []const u8,
    strengths: []const []const u8,
    limits: []const []const u8,
    preferredTaskTypes: []const []const u8,
};

const Entry = struct {
    handle: []const u8,
    position: []const u8,
    direct: bool,
    runtime: ?[]const u8,
    model: ?[]const u8,
    summary: ?[]const u8,
    specialties: []const []const u8,
    openTasks: i64,
    budget: ?budgets.BudgetState,
};

const reports_cte =
    \\WITH RECURSIVE hierarchy(id, member_id, depth) AS (
    \\  SELECT p.id, p.member_id, 0 FROM positions p JOIN members m ON m.id = p.member_id
    \\  WHERE p.org_id = ?1 AND m.org_id = ?1 AND m.id = ?2
    \\  UNION
    \\  SELECT p.id, p.member_id, h.depth + 1
    \\  FROM positions p JOIN hierarchy h ON p.reports_to = h.id
    \\  WHERE p.org_id = ?1 AND h.depth < 32
    \\),
    \\reports AS (
    \\  SELECT m.id, MAX(h.depth = 1) AS direct
    \\  FROM hierarchy h JOIN members m ON m.id = h.member_id
    \\  WHERE h.depth > 0 AND m.org_id = ?1 AND m.id != ?2
    \\    AND m.role != 'viewer' AND NOT (m.kind = 'agent' AND m.paused = 1)
    \\  GROUP BY m.id
    \\)
;
const has_direct_report = "EXISTS (SELECT 1 FROM reports WHERE direct = 1)";

pub fn reportByHandle(db: sqlite.Db, arena: std.mem.Allocator, org_id: []const u8, manager_id: []const u8, handle: []const u8) !?[]const u8 {
    const stmt = try db.prepare(reports_cte ++
        " SELECT m.id FROM reports r JOIN members m ON m.id = r.id WHERE m.handle = ?3 AND " ++ has_direct_report);
    defer stmt.finalize();
    try stmt.bindText(1, org_id);
    try stmt.bindText(2, manager_id);
    try stmt.bindText(3, handle);
    if (!try stmt.step()) return null;
    return stmt.textAlloc(arena, 0);
}

fn rosterLocked(args: *const Args, state: *app_mod.State) ![]Entry {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.NoDatabase };
    const stmt = try db.prepare(reports_cte ++ ",\n" ++
        \\projects_in_org AS (
        \\  SELECT id FROM projects WHERE org_id = ?1
        \\  UNION SELECT project_id FROM grants WHERE org_id = ?1
        \\)
        \\SELECT m.id, m.handle, m.kind, r.direct,
        \\  (SELECT group_concat(p.title, ', ' ORDER BY p.created_at, p.id)
        \\   FROM positions p WHERE p.org_id = ?1 AND p.member_id = m.id),
        \\  COALESCE(p.runtime, m.agent_id), COALESCE(p.model, m.model), p.card, m.specialties,
        \\  (SELECT count(*) FROM tasks t JOIN projects_in_org a ON a.id = t.project_id
        \\   WHERE t.assignee_id = m.id AND t.status NOT IN ('done', 'cancelled'))
        \\FROM reports r JOIN members m ON m.id = r.id
        \\LEFT JOIN profiles p ON m.kind = 'agent' AND p.id = m.profile_id AND p.org_id = ?1
    ++ "\nWHERE " ++ has_direct_report ++ "\n" ++
        \\ORDER BY m.created_at, m.id
    );
    defer stmt.finalize();
    try stmt.bindText(1, args.org_id);
    try stmt.bindText(2, args.member_id);

    var entries: std.ArrayList(Entry) = .empty;
    var budget_states: budgets.BudgetStateCache = .empty;
    while (try stmt.step()) {
        const member_id = try stmt.text(0) orelse return error.CorruptRow;
        const kind = try stmt.text(2) orelse return error.CorruptRow;
        const card = if (try stmt.text(7)) |raw|
            try std.json.parseFromSliceLeaky(Card, args.arena, raw, .{ .allocate = .alloc_always })
        else
            null;
        const specialties = if (card) |value|
            value.specialties
        else
            try std.json.parseFromSliceLeaky(
                []const []const u8,
                args.arena,
                try stmt.text(8) orelse return error.CorruptRow,
                .{ .allocate = .alloc_always },
            );
        try entries.append(args.arena, .{
            .handle = try stmt.textAlloc(args.arena, 1) orelse return error.CorruptRow,
            .position = try stmt.textAlloc(args.arena, 4) orelse "",
            .direct = stmt.int(3) == 1,
            .runtime = try stmt.textAlloc(args.arena, 5),
            .model = try stmt.textAlloc(args.arena, 6),
            .summary = if (card) |value| value.summary else null,
            .specialties = specialties,
            .openTasks = stmt.int(9),
            .budget = if (std.mem.eql(u8, kind, "agent"))
                try budgets.memberBudgetState(db, args.arena, args.now, args.org_id, member_id, &budget_states)
            else
                null,
        });
    }
    return entries.items;
}

pub fn list(arena: std.mem.Allocator, app: *app_mod.App, org_id: []const u8, member_id: []const u8) ![]const u8 {
    const args: Args = .{ .arena = arena, .now = ids.nowMs(app.io), .org_id = org_id, .member_id = member_id };
    const entries = try app.withLock(&args, rosterLocked);
    return std.json.Stringify.valueAlloc(arena, entries, .{});
}
