const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const profiles = @import("../profiles/body.zig");
const orgs = @import("../orgs/repo.zig");
const body = @import("body.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Head = struct {
    id: []const u8,
    org_id: []const u8,
    team_id: []const u8,
    requester: []const u8,
    spec: body.Spec,
    status: []const u8,
    started_at: i64,
};

pub fn headOf(db: sqlite.Db, arena: Allocator, org_id: []const u8, id: []const u8) !?Head {
    const stmt = try codes.prepared(db, "SELECT team_id, requested_by, spec, status, phase_started_at FROM hire_requests WHERE id = ? AND org_id = ?", &.{ .{ .text = id }, .{ .text = org_id } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const raw = try stmt.text(2) orelse return error.CorruptRow;
    return .{
        .id = id,
        .org_id = org_id,
        .team_id = try required(stmt, arena, 0),
        .requester = try required(stmt, arena, 1),
        .spec = body.spec(try profiles.parse(arena, raw)) catch return error.CorruptRow,
        .status = try required(stmt, arena, 3),
        .started_at = stmt.int(4),
    };
}

pub fn required(stmt: sqlite.Stmt, arena: Allocator, col: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, col) orelse error.CorruptRow;
}

pub const Candidate = struct {
    id: []const u8,
    profile: []const u8,
    status: []const u8,
};

pub fn candidateOf(db: sqlite.Db, arena: Allocator, head: Head, id: []const u8) !?Candidate {
    const stmt = try codes.prepared(db,
        \\SELECT c.profile_id, c.status FROM hire_candidates c JOIN profiles p ON p.id = c.profile_id AND p.org_id = ?1
        \\WHERE c.request_id = ?2 AND c.id = ?3
    , &.{ .{ .text = head.org_id }, .{ .text = head.id }, .{ .text = id } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{ .id = id, .profile = try required(stmt, arena, 0), .status = try required(stmt, arena, 1) };
}

pub const Managers = struct {
    held: ?orgs.PositionRow = null,
    occupied: ?orgs.PositionRow = null,
    vacant: ?orgs.PositionRow = null,

    pub fn manager(self: Managers) ?orgs.PositionRow {
        return self.occupied orelse self.vacant;
    }
};

pub fn managersOf(db: sqlite.Db, arena: Allocator, head: Head) !Managers {
    var found: Managers = .{};
    for (try orgs.positions(db, arena, head.org_id)) |position| {
        if (!position.isManager or !eql(u8, position.teamId orelse continue, head.team_id)) continue;
        if (position.memberId) |holder| {
            if (found.occupied == null) found.occupied = position;
            if (found.held == null and eql(u8, holder, head.requester)) found.held = position;
        } else if (found.vacant == null) {
            found.vacant = position;
        }
    }
    return found;
}

pub fn approver(db: sqlite.Db, arena: Allocator, head: Head) !?[]const u8 {
    const found = try managersOf(db, arena, head);
    const target = if (found.held) |held|
        try orgs.positionById(db, arena, held.reportsTo orelse return null)
    else
        found.manager();
    const position = target orelse return null;
    if (!eql(u8, position.orgId, head.org_id)) return null;
    const holder = try orgs.memberById(db, arena, position.memberId orelse return null) orelse return null;
    return if (holder.kind == .agent and eql(u8, holder.orgId, head.org_id)) holder.id else null;
}
