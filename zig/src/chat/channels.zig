const std = @import("std");
const codes = @import("../auth/codes.zig");
const ids = @import("../ids.zig");
const migrate = @import("../db/migrate.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;
const Error = codes.Error || error{ NotFound, CorruptRow };

fn ensure(db: sqlite.Db, io: std.Io, arena: Allocator, kind: []const u8, org_id: []const u8, name: []const u8, team_id: ?[]const u8, project_id: ?[]const u8) Error!void {
    const found = try codes.exists(
        db,
        "SELECT 1 FROM channels WHERE kind = ? AND org_id = ? AND team_id IS ? AND project_id IS ?",
        &.{ .{ .text = kind }, .{ .text = org_id }, codes.Param.opt(team_id), codes.Param.opt(project_id) },
    );
    if (found) return;
    const id = ids.uuidV7(io);
    try codes.execute(
        db,
        "INSERT INTO channels (id, org_id, kind, name, team_id, project_id, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
        &.{ .{ .text = &id }, .{ .text = org_id }, .{ .text = kind }, .{ .text = name }, codes.Param.opt(team_id), codes.Param.opt(project_id), .{ .int = ids.nowMs(io) } },
    );
    _ = arena;
}

pub fn ensureOrg(db: sqlite.Db, io: std.Io, arena: Allocator, org_id: []const u8) Error!void {
    try ensure(db, io, arena, "org", org_id, "general", null, null);
}

pub fn ensureTeam(db: sqlite.Db, io: std.Io, arena: Allocator, team_id: []const u8) Error!void {
    const stmt = try codes.prepared(db, "SELECT org_id, name FROM teams WHERE id = ?", &.{.{ .text = team_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return error.NotFound;
    const org_id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow;
    const name = try stmt.textAlloc(arena, 1) orelse return error.CorruptRow;
    try ensure(db, io, arena, "team", org_id, name, team_id, null);
}

pub fn ensureProject(db: sqlite.Db, io: std.Io, arena: Allocator, project_id: []const u8) Error!void {
    const stmt = try codes.prepared(db, "SELECT org_id, name, home_instance FROM projects WHERE id = ?", &.{.{ .text = project_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return error.NotFound;
    if (!stmt.isNull(2)) return;
    const org_id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow;
    const name = try stmt.textAlloc(arena, 1) orelse return error.CorruptRow;
    try ensure(db, io, arena, "project", org_id, name, null, project_id);
}

fn backfillTable(db: sqlite.Db, io: std.Io, arena: Allocator, table: []const u8, ensureFn: *const fn (sqlite.Db, std.Io, Allocator, []const u8) Error!void) Error!void {
    const sql = try std.fmt.allocPrint(arena, "SELECT id FROM {s} ORDER BY id", .{table});
    const stmt = try codes.prepared(db, sql, &.{});
    defer stmt.finalize();
    var pending: std.ArrayList([]const u8) = .empty;
    while (try stmt.step()) try pending.append(arena, try stmt.textAlloc(arena, 0) orelse return error.CorruptRow);
    for (pending.items) |id| try ensureFn(db, io, arena, id);
}

pub fn backfill(db: sqlite.Db, io: std.Io, arena: Allocator) Error!void {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();
    try backfillTable(db, io, scratch_allocator, "orgs", ensureOrg);
    try backfillTable(db, io, scratch_allocator, "teams", ensureTeam);
    try backfillTable(db, io, scratch_allocator, "projects", ensureProject);
}

test "chat: provisioning backfill preserves channel ids on repeat" {
    const db = try sqlite.Db.open(std.testing.allocator, ":memory:");
    defer db.close();
    _ = try migrate.run(db, &migrate.embedded);
    try db.exec("INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1); INSERT INTO teams (id, org_id, name, created_at) VALUES ('team', 'org', 'Core', 2); INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project', 'org', 'P', 'Project', 3)");
    try backfill(db, std.testing.io, std.testing.allocator);
    const first = try codes.prepared(db, "SELECT id FROM channels WHERE kind = 'org'", &.{});
    defer first.finalize();
    try std.testing.expect(try first.step());
    const original = try first.textAlloc(std.testing.allocator, 0) orelse return error.CorruptRow;
    defer std.testing.allocator.free(original);
    try backfill(db, std.testing.io, std.testing.allocator);
    const count = try codes.prepared(db, "SELECT COUNT(*) FROM channels", &.{});
    defer count.finalize();
    try std.testing.expect(try count.step());
    try std.testing.expectEqual(@as(i64, 3), count.int(0));
    const repeated = try codes.prepared(db, "SELECT id FROM channels WHERE kind = 'org'", &.{});
    defer repeated.finalize();
    try std.testing.expect(try repeated.step());
    const id = try repeated.textAlloc(std.testing.allocator, 0) orelse return error.CorruptRow;
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings(original, id);
}
