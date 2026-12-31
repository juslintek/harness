const std = @import("std");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const client = @import("client.zig");
const revision = @import("note_revision.zig");
const store = @import("../memory/create_store.zig");
const index = @import("../memory/index_write.zig");
const replica = @import("../memory/replica_note.zig");
const replacement = @import("../memory/vault_replace.zig");
const journal = @import("../memory/update_intent.zig");
const Hub = @import("../realtime/hub.zig").Hub;

const Allocator = std.mem.Allocator;
const equal = std.mem.eql;

pub const Context = struct {
    arena: Allocator,
    io: std.Io,
    home: []const u8,
    instance_id: []const u8,
    peer_id: []const u8,
    peer: client.PeerSnapshot,
};

pub const Outcome = enum { waiting, ignored, applied };
const Action = enum { waiting, ignored, create, applied };
const Input = struct {
    context: Context,
    revision: revision.Revision,
    index: index.NewNote,
};

const receiver_query =
    \\SELECT o.id FROM grants g JOIN orgs o ON o.id = g.org_id
    \\WHERE g.project_id = ?1 AND g.origin_instance = ?2 AND o.origin_instance = ?2
    \\  AND o.home_instance = ?3 AND g.permission IN ('read','write')
;

fn receiverParams(context: Context, project_id: []const u8) [3]codes.Param {
    return .{ .{ .text = project_id }, .{ .text = context.peer_id }, .{ .text = context.instance_id } };
}

fn authorized(db: sqlite.Db, ctx: Context, project_id: []const u8, org_id: ?[]const u8, hlc: []const u8) !?Outcome {
    if (!try client.peerMatches(db, ctx.peer_id, ctx.peer)) return error.PeerChanged;
    if (!try codes.exists(db, "SELECT 1 FROM projects WHERE id = ?", &.{.{ .text = project_id }}))
        return .waiting;
    if (!try codes.exists(db,
        \\SELECT 1 FROM projects WHERE id = ?1 AND (?2 IS NULL OR org_id = ?2) AND home_instance = ?3 AND origin_instance = ?3
    , &.{ .{ .text = project_id }, .opt(org_id), .{ .text = ctx.peer_id } }))
        return .ignored;
    if (try codes.exists(db, receiver_query, &receiverParams(ctx, project_id))) return null;
    if (try codes.exists(db,
        \\SELECT 1 FROM fed_copy_tombstones WHERE peer_id = ?1 AND project_id = ?2
        \\AND table_name = 'grants' AND hlc >= ?3
    , &.{ .{ .text = ctx.peer_id }, .{ .text = project_id }, .{ .text = hlc } })) return .ignored;
    return .waiting;
}

fn olderThanDeletion(db: sqlite.Db, ctx: Context, project_id: []const u8, id: []const u8, hlc: []const u8) !bool {
    return codes.exists(db,
        \\SELECT 1 FROM fed_copy_tombstones
        \\WHERE peer_id = ?1 AND project_id = ?2 AND table_name = 'notes' AND row_id = ?3 AND hlc >= ?4
    , &.{ .{ .text = ctx.peer_id }, .{ .text = project_id }, .{ .text = id }, .{ .text = hlc } });
}

fn updateLocked(db: sqlite.Db, args: Input) !Action {
    const ctx = args.context;
    const rev = args.revision;
    if (try authorized(db, ctx, rev.project_id, rev.org_id, rev.hlc)) |outcome|
        return if (outcome == .waiting) .waiting else .ignored;
    const recovery = try journal.resumeReplica(db, ctx.arena, ctx.io, ctx.home, rev.disk, rev.id, ctx.peer_id, rev.hlc);
    const resumed = switch (recovery) {
        .missing => try store.resumeReplica(db, ctx.arena, ctx.io, ctx.home, rev.id, rev.project_id, ctx.peer_id),
        .recovered => true,
        .newer => false,
    };
    if (try olderThanDeletion(db, ctx, rev.project_id, rev.id, rev.hlc)) return if (resumed) .applied else .ignored;
    const base_hash = blk: {
        const before = try codes.prepared(db,
            \\SELECT hash, id, disk, hlc, origin_instance FROM notes WHERE id = ?1 OR disk = ?2
        , &.{ .{ .text = rev.id }, .{ .text = rev.disk } });
        defer before.finalize();
        if (!try before.step()) return if (recovery == .newer) .waiting else .create;
        if (!equal(u8, (try before.text(1)) orelse "", rev.id) or
            !equal(u8, (try before.text(2)) orelse "", rev.disk) or
            !equal(u8, (try before.text(4)) orelse "", ctx.peer_id)) return .ignored;
        if (try before.text(3)) |prior| if (std.mem.order(u8, prior, rev.hlc) != .lt) return if (resumed) .applied else .ignored;
        if (recovery == .newer) return .waiting;
        break :blk try before.textAlloc(ctx.arena, 0) orelse return error.CorruptRow;
    };
    replica.update(db, .{
        .arena = ctx.arena,
        .io = ctx.io,
        .home = ctx.home,
        .base_hash = base_hash,
        .revision = rev,
    }, args.index) catch |err| switch (err) {
        error.MissingFile, error.StaleNote, error.UnsafePath, error.ReplacementConflict => return .ignored,
        else => return err,
    };
    return .applied;
}

const Delete = struct { context: Context, tombstone: revision.Tombstone };

fn recordDeletion(db: sqlite.Db, args: Delete) !Outcome {
    try codes.execute(db,
        \\INSERT INTO fed_copy_tombstones (peer_id, project_id, table_name, row_id, hlc)
        \\VALUES (?1, ?2, 'notes', ?3, ?4)
        \\ON CONFLICT(peer_id, project_id, table_name, row_id) DO UPDATE SET hlc = excluded.hlc
        \\WHERE excluded.hlc > fed_copy_tombstones.hlc
    , &.{
        .{ .text = args.context.peer_id }, .{ .text = args.tombstone.project_id },
        .{ .text = args.tombstone.id },    .{ .text = args.tombstone.hlc },
    });
    return .applied;
}

const DeleteHead = union(enum) { missing, ignored, replica: struct { disk: []const u8, hash: []const u8 } };

fn deleteHead(db: sqlite.Db, args: Delete) !DeleteHead {
    const ctx = args.context;
    const tomb = args.tombstone;
    const row = try codes.prepared(db,
        \\SELECT n.disk, n.hash, n.hlc, n.origin_instance, n.scope, n.project_id
        \\FROM notes n JOIN projects p ON p.id = n.project_id AND p.org_id = n.org_id
        \\WHERE n.id = ? AND n.member_id IS NULL
    , &.{.{ .text = tomb.id }});
    defer row.finalize();
    if (!try row.step()) return .missing;
    if (!equal(u8, (try row.text(3)) orelse "", ctx.peer_id) or
        !equal(u8, (try row.text(4)) orelse "", "project") or
        !equal(u8, (try row.text(5)) orelse "", tomb.project_id)) return .ignored;
    if (try row.text(2)) |prior| if (std.mem.order(u8, prior, tomb.hlc) != .lt) return .ignored;
    return .{ .replica = .{
        .disk = try row.textAlloc(ctx.arena, 0) orelse return error.CorruptRow,
        .hash = try row.textAlloc(ctx.arena, 1) orelse return error.CorruptRow,
    } };
}

fn deleteLocked(db: sqlite.Db, args: Delete) !Outcome {
    const ctx = args.context;
    const tomb = args.tombstone;
    if (try authorized(db, ctx, tomb.project_id, null, tomb.hlc)) |outcome| return outcome;
    if (try olderThanDeletion(db, ctx, tomb.project_id, tomb.id, tomb.hlc)) return .ignored;
    var head = try deleteHead(db, args);
    const resumed = switch (head) {
        .missing => try store.resumeReplica(db, ctx.arena, ctx.io, ctx.home, tomb.id, tomb.project_id, ctx.peer_id),
        .replica => |value| switch (try journal.resumeReplica(db, ctx.arena, ctx.io, ctx.home, value.disk, tomb.id, ctx.peer_id, tomb.hlc)) {
            .missing => false,
            .recovered => true,
            .newer => return .waiting,
        },
        .ignored => false,
    };
    if (resumed) {
        if (try olderThanDeletion(db, ctx, tomb.project_id, tomb.id, tomb.hlc)) return .applied;
        head = try deleteHead(db, args);
    }
    const stored = switch (head) {
        .missing => return recordDeletion(db, args),
        .ignored => return if (resumed) .applied else .ignored,
        .replica => |value| value,
    };
    const home = try std.Io.Dir.cwd().openDir(ctx.io, ctx.home, .{ .iterate = true });
    defer home.close(ctx.io);
    const observed = replacement.currentVersion(ctx.io, home, stored.disk, 16 * 1024 * 1024) catch |err| switch (err) {
        error.ReplacementConflict => return recordDeletion(db, args),
        else => return err,
    };
    const before = observed orelse return recordDeletion(db, args);
    if (!equal(u8, &before.hash, stored.hash)) return recordDeletion(db, args);
    try journal.apply(db, ctx.arena, ctx.io, home, before, .{ .replica_delete = .{
        .id = tomb.id,
        .disk = stored.disk,
        .base_hash = stored.hash,
        .project_id = tomb.project_id,
        .origin = tomb.origin,
        .hlc = tomb.hlc,
    } });
    return .applied;
}

pub fn applyDeletion(app: *App, context: Context, tombstone: revision.Tombstone, hub: ?*Hub) !Outcome {
    const result = try codes.run(app, Delete{ .context = context, .tombstone = tombstone }, deleteLocked);
    if (result == .applied) notify(app, context, tombstone.project_id, hub);
    return result;
}

pub fn apply(app: *App, context: Context, rev: revision.Revision, hub: ?*Hub) !Outcome {
    const data = replica.project(context.arena, rev) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .ignored,
    };
    const args: Input = .{ .context = context, .revision = rev, .index = data };
    switch (try codes.run(app, args, updateLocked)) {
        .waiting => return .waiting,
        .ignored => return .ignored,
        .applied => {},
        .create => {
            const home = try std.Io.Dir.cwd().openDir(context.io, context.home, .{ .iterate = true });
            defer home.close(context.io);
            _ = store.publishReplica(app, context.arena, home, data, .{
                .origin = context.peer_id,
                .hlc = rev.hlc,
                .instance_id = context.instance_id,
                .after_text = rev.bytes,
            }) catch |err| switch (err) {
                error.PathAlreadyExists, error.UnsafePath, error.ReplacementConflict => return .ignored,
                error.ReplicaScopeChanged, error.IntentConflict => return .waiting,
                else => return err,
            };
        },
    }
    notify(app, context, rev.project_id, hub);
    return .applied;
}

fn notify(app: *App, context: Context, project_id: []const u8, hub: ?*Hub) void {
    if (hub) |registry| codes.run(app, Publish{
        .context = context,
        .project_id = project_id,
        .hub = registry,
    }, publish) catch |err| std.log.warn("memory nudge publish failed: {t}", .{err});
}

const Publish = struct { context: Context, project_id: []const u8, hub: *Hub };

fn publish(db: sqlite.Db, request: Publish) !void {
    const ctx = request.context;
    const recipients = try codes.prepared(db, receiver_query, &receiverParams(ctx, request.project_id));
    defer recipients.finalize();
    while (try recipients.step()) {
        const org_id = (try recipients.text(0)) orelse return error.CorruptRow;
        const topic = try std.fmt.allocPrint(ctx.arena, "org:{s}", .{org_id});
        _ = try request.hub.registry.publish(topic, .{ .memory = .{ .org_id = org_id } });
    }
}
