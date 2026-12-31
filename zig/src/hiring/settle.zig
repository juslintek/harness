const std = @import("std");
const body = @import("body.zig");
const codes = @import("../auth/codes.zig");
const guard = @import("../orgs/guard.zig");
const onboarding = @import("onboarding.zig");
const orgs = @import("../orgs/repo.zig");
const parity = @import("../parity.zig");
const policy = @import("../policies/resolve.zig");
const profiles = @import("../profiles/body.zig");
const repo = @import("repo.zig");
const sqlite = @import("../db/sqlite.zig");
const wakes = @import("../heartbeat/repo.zig");

const eql = std.mem.eql;

pub fn wake(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, id: []const u8, reason: wakes.Reason, detail: anytype) !void {
    const member = try guard.memberInOrg(db, ctx, head.org_id, id) orelse return;
    if (member.kind != .agent or member.paused) return;
    const cap = try policy.maxRunsPerHour(db, ctx.arena, id);
    const started = try wakes.startedRunsSince(db, id, ctx.now - 60 * 60 * 1000);
    const skipped = started >= cap;
    const raw = try std.json.Stringify.valueAlloc(ctx.arena, detail, .{});
    const encoded = if (skipped)
        try std.fmt.allocPrint(ctx.arena, "{s},\"cap\":\"hourly\"}}", .{raw[0 .. raw.len - 1]})
    else
        raw;
    try wakes.insertWake(db, ctx.io, .{
        .member_id = id,
        .reason = reason,
        .detail = encoded,
        .caused_by = try std.fmt.allocPrint(ctx.arena, "hire:{s}", .{head.id}),
        .status = if (skipped) .skipped else .pending,
        .now = ctx.now,
    });
}

fn handle(db: sqlite.Db, arena: std.mem.Allocator, org: []const u8, title: []const u8) ![]const u8 {
    const lower = try parity.jsLowerEmail(arena, title);
    var stem_bytes: [28]u8 = undefined;
    var length: usize = 0;
    var needs_sep = false;
    for (lower) |ch| {
        if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch)) {
            needs_sep = length > 0;
            continue;
        }
        if (needs_sep) {
            stem_bytes[length] = '-';
            length += 1;
            if (length == stem_bytes.len) break;
        }
        stem_bytes[length] = ch;
        length += 1;
        if (length == stem_bytes.len) break;
        needs_sep = false;
    }
    const stem = if (length < 2) "agent" else stem_bytes[0..length];
    var suffix: usize = 1;
    while (true) : (suffix += 1) {
        const name = if (suffix == 1) try arena.dupe(u8, stem) else try std.fmt.allocPrint(arena, "{s}-{d}", .{ stem, suffix });
        if (!try codes.exists(db, "SELECT 1 FROM members WHERE org_id = ? AND handle = ?", &.{ .{ .text = org }, .{ .text = name } }))
            return name;
    }
}

fn addHired(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, candidate: repo.Candidate) ![]const u8 {
    const fields = try codes.prepared(db, "SELECT runtime, model, card FROM profiles WHERE id = ? AND org_id = ?", &.{ .{ .text = candidate.profile }, .{ .text = head.org_id } });
    defer fields.finalize();
    if (!try fields.step()) return error.CorruptRow;
    const runtime = try repo.required(fields, ctx.arena, 0);
    const model = try fields.textAlloc(ctx.arena, 1);
    var specialties: std.ArrayList([]const u8) = .empty;
    try specialties.append(ctx.arena, head.spec.specialty);
    if (try fields.text(2)) |raw| {
        const card = try profiles.parse(ctx.arena, raw);
        if (card == .object) {
            const values = card.object.get("specialties") orelse .null;
            if (values == .array) for (values.array.items) |value| {
                if (value != .string) return error.CorruptRow;
                for (specialties.items) |stored| {
                    if (eql(u8, value.string, stored)) break;
                } else try specialties.append(ctx.arena, value.string);
            };
        }
    }

    const member = try orgs.addAgent(db, ctx.io, ctx.arena, head.org_id, .{
        .agent_id = runtime,
        .model = if (model) |value| if (value.len > 0) value else null else null,
        .handle = try handle(db, ctx.arena, head.org_id, head.spec.title),
        .display_name = head.spec.title,
        .specialties = specialties.items,
    });
    try codes.execute(db, "UPDATE members SET profile_id = ?, model = ? WHERE id = ? AND org_id = ?", &.{
        .{ .text = candidate.profile }, codes.Param.opt(model), .{ .text = member.id }, .{ .text = head.org_id },
    });
    try codes.execute(db, "UPDATE profiles SET scope = '{\"readOnly\":false}', updated_at = ? WHERE id = ? AND org_id = ?", &.{
        .{ .int = ctx.now }, .{ .text = candidate.profile }, .{ .text = head.org_id },
    });
    try orgs.addToTeam(db, head.team_id, member.id);
    const managers = try repo.managersOf(db, ctx.arena, head);
    const manager = managers.held orelse managers.manager();
    _ = try orgs.createPosition(db, ctx.io, ctx.arena, .{
        .org_id = head.org_id,
        .team_id = head.team_id,
        .title = head.spec.title,
        .member_id = member.id,
        .reports_to = if (manager) |position| position.id else null,
    });
    const pack = try onboarding.pack(db, ctx, head, member.id, candidate.id, manager);
    try codes.execute(db, "UPDATE hire_requests SET hired_member_id = ?, onboarding = ? WHERE id = ?", &.{
        .{ .text = member.id }, .{ .text = pack }, .{ .text = head.id },
    });
    return member.id;
}

pub const Result = union(enum) { failure: []const u8, ok: ?[]const u8 };

pub fn decide(db: sqlite.Db, ctx: guard.Ctx, head: repo.Head, decider_id: []const u8, input: body.Decision) !Result {
    const candidate = if (input.candidate) |id| selected: {
        const found = try repo.candidateOf(db, ctx.arena, head, id) orelse return .{ .failure = "unknown candidate" };
        if (eql(u8, found.status, "failed")) return .{ .failure = "unknown candidate" };
        break :selected found;
    } else null;
    if (!eql(u8, head.status, "deciding")) {
        const closed = eql(u8, head.status, "hired") or eql(u8, head.status, "rejected") or eql(u8, head.status, "cancelled");
        return .{ .failure = if (closed) "already decided" else "not ready to decide" };
    }
    const status = if (candidate == null) "rejected" else "hired";
    const changed = try codes.touched(db,
        \\UPDATE hire_requests SET status = ?1, decided_by = ?2, decision_reason = ?3, updated_at = ?4
        \\WHERE id = ?5 AND status = 'deciding' RETURNING id
    , &.{ .{ .text = status }, .{ .text = decider_id }, .{ .text = input.reason }, .{ .int = ctx.now }, .{ .text = head.id } });
    if (changed == 0) return .{ .failure = "already decided" };
    try codes.execute(db, "UPDATE hire_candidates SET status = CASE WHEN id = ?1 THEN 'hired' ELSE 'rejected' END WHERE request_id = ?2 AND status <> 'failed'", &.{
        codes.Param.opt(input.candidate), .{ .text = head.id },
    });
    const member_id = if (candidate) |chosen| try addHired(db, ctx, head, chosen) else null;
    if (member_id) |id| try wake(db, ctx, head, id, .onboarding, .{ .requestId = head.id });
    try wake(db, ctx, head, head.requester, .approval_resolved, .{ .kind = "hire", .requestId = head.id, .outcome = status });
    return .{ .ok = member_id };
}
