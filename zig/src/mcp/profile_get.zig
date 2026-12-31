const std = @import("std");
const app_mod = @import("../app.zig");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const profiles = @import("../profiles/repo.zig");

pub const Result = struct { text: []const u8, is_error: bool = false };

const Args = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    member_id: ?[]const u8,
    org_id: ?[]const u8,
    handle: ?[]const u8,
};

const Member = struct {
    id: []const u8,
    org_id: []const u8,
    kind: []const u8,
    handle: []const u8,
    agent_id: ?[]const u8,
    model: ?[]const u8,
    profile_id: ?[]const u8,
};

fn dbOf(state: *app_mod.State) !sqlite.Db {
    return .{ .handle = state.db orelse return error.NoDatabase };
}

fn findMember(db: sqlite.Db, args: *const Args) !?Member {
    const stmt = if (args.handle != null)
        try db.prepare("SELECT id, org_id, kind, handle, agent_id, model, profile_id FROM members WHERE org_id = ? AND handle = ?")
    else
        try db.prepare("SELECT id, org_id, kind, handle, agent_id, model, profile_id FROM members WHERE id = ?");
    defer stmt.finalize();
    if (args.handle) |handle| {
        try stmt.bindText(1, args.org_id orelse return null);
        try stmt.bindText(2, handle);
    } else {
        try stmt.bindText(1, args.member_id orelse return null);
    }
    if (!try stmt.step()) return null;
    return .{
        .id = (try stmt.textAlloc(args.arena, 0)).?,
        .org_id = (try stmt.textAlloc(args.arena, 1)).?,
        .kind = (try stmt.textAlloc(args.arena, 2)).?,
        .handle = (try stmt.textAlloc(args.arena, 3)).?,
        .agent_id = try stmt.textAlloc(args.arena, 4),
        .model = try stmt.textAlloc(args.arena, 5),
        .profile_id = try stmt.textAlloc(args.arena, 6),
    };
}

const CreateArgs = struct {
    lookup: Args,
    expected_member: []const u8,
};

fn createLocked(args: CreateArgs, db: sqlite.Db) !?profiles.Summary {
    const member = (try findMember(db, &args.lookup)) orelse return error.MemberChanged;
    if (!std.mem.eql(u8, member.id, args.expected_member) or !std.mem.eql(u8, member.kind, "agent")) return error.MemberChanged;
    if (member.profile_id != null) return profiles.summaryOfMember(db, args.lookup.arena, member.id, member.org_id);

    const profile_id = ids.uuidV7(args.lookup.io);
    const now = ids.nowMs(args.lookup.io);
    const insert = try db.prepare(
        "INSERT INTO profiles (id, org_id, runtime, model, persona, skills, scope, fallbacks, created_at, updated_at) VALUES (?, ?, ?, ?, '', '[]', '{\"readOnly\":false}', '[]', ?, ?)",
    );
    defer insert.finalize();
    try insert.bindText(1, &profile_id);
    try insert.bindText(2, member.org_id);
    try insert.bindText(3, member.agent_id orelse return error.CorruptRow);
    if (member.model) |model| try insert.bindText(4, model) else try insert.bindNull(4);
    try insert.bindInt(5, now);
    try insert.bindInt(6, now);
    _ = try insert.step();

    const attach = try db.prepare("UPDATE members SET profile_id = ?, agent_id = ?, model = ? WHERE id = ? AND org_id = ? AND kind = 'agent' AND profile_id IS NULL RETURNING id");
    defer attach.finalize();
    try attach.bindText(1, &profile_id);
    try attach.bindText(2, member.agent_id orelse return error.CorruptRow);
    if (member.model) |model| try attach.bindText(3, model) else try attach.bindNull(3);
    try attach.bindText(4, member.id);
    try attach.bindText(5, member.org_id);
    if (!try attach.step()) return error.ProfileAttachFailed;
    const attached_id = try attach.textAlloc(args.lookup.arena, 0) orelse return error.ProfileAttachFailed;
    if (!std.mem.eql(u8, attached_id, member.id) or try attach.step()) return error.ProfileAttachFailed;
    const attached_member = (try findMember(db, &args.lookup)) orelse return error.ProfileAttachFailed;
    return profiles.summaryOfMember(db, args.lookup.arena, attached_member.id, attached_member.org_id);
}

fn readLocked(args: *const Args, state: *app_mod.State) !Result {
    const db = try dbOf(state);
    var handle = args.handle;
    if (handle) |value| {
        if (value.len == 0) handle = null else if (std.mem.startsWith(u8, value, "@")) handle = value[1..];
    }
    const scoped = Args{ .arena = args.arena, .io = args.io, .member_id = args.member_id, .org_id = args.org_id, .handle = handle };
    const member = (try findMember(db, &scoped)) orelse return .{ .is_error = true, .text = "no agent with that handle" };
    if (!std.mem.eql(u8, member.kind, "agent")) return .{ .is_error = true, .text = "no agent with that handle" };

    var profile = try profiles.summaryOfMember(db, args.arena, member.id, member.org_id);
    if (profile == null) {
        if (args.member_id == null or !std.mem.eql(u8, member.id, args.member_id.?)) {
            return .{ .is_error = true, .text = "no profile" };
        }
        profile = try db.transaction(CreateArgs{ .lookup = scoped, .expected_member = member.id }, createLocked);
    }
    const value = profile orelse return .{ .is_error = true, .text = "no profile" };
    return .{ .text = try std.json.Stringify.valueAlloc(args.arena, .{
        .handle = member.handle,
        .runtime = value.runtime,
        .model = value.model,
        .skills = value.skills,
        .card = value.card,
    }, .{}) };
}

pub fn get(arena: std.mem.Allocator, io: std.Io, app: *app_mod.App, member_id: ?[]const u8, org_id: ?[]const u8, handle: ?[]const u8) anyerror!Result {
    return app.withLock(&Args{ .arena = arena, .io = io, .member_id = member_id, .org_id = org_id, .handle = handle }, readLocked);
}
