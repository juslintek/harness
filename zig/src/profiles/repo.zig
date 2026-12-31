const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const fail = @import("../orgs/fail.zig");
const orgs = @import("../orgs/repo.zig");
const body = @import("body.zig");

const Allocator = std.mem.Allocator;

pub const Summary = struct {
    runtime: []const u8,
    model: ?[]const u8,
    skills: std.json.Value,
    card: ?std.json.Value,
};

pub const View = struct {
    id: []const u8,
    orgId: []const u8,
    runtime: []const u8,
    model: ?[]const u8,
    persona: []const u8,
    skills: std.json.Value,
    scope: std.json.Value,
    fallbacks: std.json.Value,
    card: ?std.json.Value,
    cardAt: ?i64,
};

const summary_columns = "p.runtime, p.model, p.skills, p.card";
const member_profile = " FROM profiles p JOIN members m ON m.profile_id = p.id AND p.org_id = m.org_id WHERE m.id = ? AND m.org_id = ?";

fn requiredText(stmt: sqlite.Stmt, arena: Allocator, column: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, column) orelse error.CorruptRow;
}

fn decodeSummary(stmt: sqlite.Stmt, arena: Allocator) !Summary {
    const card = try stmt.textAlloc(arena, 3);
    return .{
        .runtime = try requiredText(stmt, arena, 0),
        .model = try stmt.textAlloc(arena, 1),
        .skills = try body.parse(arena, try requiredText(stmt, arena, 2)),
        .card = if (card) |raw| try body.parse(arena, raw) else null,
    };
}

pub fn summaryOfMember(db: sqlite.Db, arena: Allocator, member_id: []const u8, org_id: []const u8) !?Summary {
    const stmt = try codes.prepared(db, "SELECT " ++ summary_columns ++ member_profile, &.{
        .{ .text = member_id },
        .{ .text = org_id },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return try decodeSummary(stmt, arena);
}

pub fn viewOfMember(db: sqlite.Db, arena: Allocator, member_id: []const u8, org_id: []const u8) !?View {
    const stmt = try codes.prepared(db, "SELECT " ++ summary_columns ++ ", p.id, p.persona, p.scope, p.fallbacks, p.card_at" ++ member_profile, &.{
        .{ .text = member_id },
        .{ .text = org_id },
    });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const skills = try body.parse(arena, try requiredText(stmt, arena, 2));
    const scope = try body.parse(arena, try requiredText(stmt, arena, 6));
    const fallbacks = try body.parse(arena, try requiredText(stmt, arena, 7));
    const card = if (try stmt.textAlloc(arena, 3)) |raw| try body.parse(arena, raw) else null;
    if (card) |value| _ = try body.card(value, null);
    return .{
        .id = try requiredText(stmt, arena, 4),
        .orgId = org_id,
        .runtime = try requiredText(stmt, arena, 0),
        .model = try stmt.textAlloc(arena, 1),
        .persona = try requiredText(stmt, arena, 5),
        .skills = skills,
        .scope = scope,
        .fallbacks = fallbacks,
        .card = card,
        .cardAt = if (stmt.isNull(8)) null else stmt.int(8),
    };
}

fn write(db: sqlite.Db, sql: []const u8, params: []const codes.Param) !void {
    codes.execute(db, sql, params) catch |err| return fail.classify(db, err);
}

const Create = struct { arena: Allocator, io: std.Io, member_id: []const u8, org_id: []const u8 };

fn createLegacyProfile(args: Create, db: sqlite.Db) !View {
    const member = try orgs.memberById(db, args.arena, args.member_id) orelse return error.NotAgentMember;
    if (member.kind != .agent or !std.mem.eql(u8, member.orgId, args.org_id)) return error.NotAgentMember;
    if (try viewOfMember(db, args.arena, member.id, member.orgId)) |view| return view;
    if (try codes.exists(db, "SELECT 1 FROM members WHERE id = ? AND profile_id IS NOT NULL", &.{
        .{ .text = member.id },
    })) return error.NoProfile;

    const id = ids.uuidV7(args.io);
    const now = ids.nowMs(args.io);
    const runtime = member.agentId orelse return error.Invalid;
    try write(
        db,
        "INSERT INTO profiles (id, org_id, runtime, model, persona, skills, scope, fallbacks, created_at, updated_at) VALUES (?, ?, ?, ?, '', '[]', '{\"readOnly\":false}', '[]', ?, ?)",
        &.{ .{ .text = &id }, .{ .text = member.orgId }, .{ .text = runtime }, .opt(member.model), .{ .int = now }, .{ .int = now } },
    );
    const changes = codes.touched(
        db,
        "UPDATE members SET profile_id = ?, agent_id = ?, model = ? WHERE id = ? AND org_id = ? AND kind = 'agent' AND profile_id IS NULL RETURNING id",
        &.{ .{ .text = &id }, .{ .text = runtime }, .opt(member.model), .{ .text = member.id }, .{ .text = member.orgId } },
    ) catch |err| return fail.classify(db, err);
    if (changes != 1) return error.ProfileAttachFailed;
    return try viewOfMember(db, args.arena, member.id, member.orgId) orelse error.ProfileAttachFailed;
}

pub fn ensure(db: sqlite.Db, arena: Allocator, io: std.Io, member: orgs.MemberRow) !View {
    if (member.kind != .agent) return error.NotAgentMember;
    if (try viewOfMember(db, arena, member.id, member.orgId)) |view| return view;
    return db.transaction(Create{ .arena = arena, .io = io, .member_id = member.id, .org_id = member.orgId }, createLegacyProfile);
}

test "legacy profile uses the member engine observed inside the write transaction" {
    const testing = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org', 'org', 'Org', 1);
        \\INSERT INTO members (id, org_id, kind, agent_id, model, handle, display_name, role, created_at)
        \\VALUES ('agent', 'org', 'agent', 'claude', 'old', 'agent', 'Agent', 'member', 1);
    );
    const earlier = (try orgs.memberById(fixture.db, arena, "agent")).?;
    try fixture.run("UPDATE members SET agent_id = 'codex', model = 'current' WHERE id = 'agent'");

    const profile = try ensure(fixture.db, arena, testing.io, earlier);
    try testing.expectEqualStrings("codex", profile.runtime);
    try testing.expectEqualStrings("current", profile.model.?);
    const member = (try orgs.memberById(fixture.db, arena, "agent")).?;
    try testing.expectEqualStrings("codex", member.agentId.?);
    try testing.expectEqualStrings("current", member.model.?);

    try fixture.run(
        \\UPDATE profiles SET skills = '["\ud800"]', card =
        \\  '{"summary":"\udc00","specialties":[],"strengths":[],"limits":["x"],"preferredTaskTypes":["ops"]}';
    );
    const stored = (try viewOfMember(fixture.db, arena, "agent", "org")).?;
    const summary = (try summaryOfMember(fixture.db, arena, "agent", "org")).?;
    try testing.expectEqualStrings("�", stored.skills.array.items[0].string);
    try testing.expectEqualStrings("�", summary.card.?.object.get("summary").?.string);
}

const Update = struct {
    id: []const u8,
    org_id: []const u8,
    runtime: []const u8,
    model: ?[]const u8,
    persona: []const u8,
    skills: []const u8,
    scope: []const u8,
    fallbacks: []const u8,
    now: i64,
};

fn updateRows(args: Update, db: sqlite.Db) !void {
    try write(
        db,
        "UPDATE profiles SET runtime = ?, model = ?, persona = ?, skills = ?, scope = ?, fallbacks = ?, updated_at = ? WHERE id = ? AND org_id = ?",
        &.{
            .{ .text = args.runtime }, .opt(args.model),        .{ .text = args.persona },
            .{ .text = args.skills },  .{ .text = args.scope }, .{ .text = args.fallbacks },
            .{ .int = args.now },      .{ .text = args.id },    .{ .text = args.org_id },
        },
    );
    try write(db, "UPDATE members SET agent_id = ?, model = ? WHERE profile_id = ? AND org_id = ?", &.{
        .{ .text = args.runtime }, .opt(args.model), .{ .text = args.id }, .{ .text = args.org_id },
    });
}

pub fn update(db: sqlite.Db, arena: Allocator, profile: View, input: body.Profile, now: i64) !void {
    try db.transaction(Update{
        .id = profile.id,
        .org_id = profile.orgId,
        .runtime = input.runtime,
        .model = input.model,
        .persona = input.persona,
        .skills = try std.json.Stringify.valueAlloc(arena, input.skills, .{}),
        .scope = try std.json.Stringify.valueAlloc(arena, input.scope, .{}),
        .fallbacks = try std.json.Stringify.valueAlloc(arena, input.fallbacks, .{}),
        .now = now,
    }, updateRows);
}

const Store = struct {
    id: []const u8,
    org_id: []const u8,
    card: body.Card,
    arena: Allocator,
    now: i64,
};

fn storeRows(args: Store, db: sqlite.Db) !void {
    const card = try std.json.Stringify.valueAlloc(args.arena, args.card, .{});
    try write(db, "UPDATE profiles SET card = ?, card_at = ?, updated_at = ? WHERE id = ? AND org_id = ?", &.{
        .{ .text = card }, .{ .int = args.now }, .{ .int = args.now }, .{ .text = args.id }, .{ .text = args.org_id },
    });
    if (args.card.specialties.len == 0) return;
    const specialties = try std.json.Stringify.valueAlloc(args.arena, args.card.specialties, .{});
    try write(db, "UPDATE members SET specialties = ? WHERE profile_id = ? AND org_id = ?", &.{
        .{ .text = specialties }, .{ .text = args.id }, .{ .text = args.org_id },
    });
}

pub fn storeCardInTransaction(db: sqlite.Db, arena: Allocator, profile_id: []const u8, org_id: []const u8, card: body.Card, now: i64) !void {
    try storeRows(.{ .id = profile_id, .org_id = org_id, .card = card, .arena = arena, .now = now }, db);
}

pub fn storeCard(db: sqlite.Db, arena: Allocator, profile: View, card: body.Card, now: i64) !void {
    try db.transaction(Store{ .id = profile.id, .org_id = profile.orgId, .card = card, .arena = arena, .now = now }, storeRows);
}
