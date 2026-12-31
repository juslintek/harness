const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const json = @import("../json.zig");
const Call = @import("../http/routes.zig").Call;
const Note = @import("../memory/repo.zig").Summary;
const Input = @import("../memory/update_store.zig").Input;
const Member = @import("../orgs/repo.zig").MemberRow;
const client = @import("client.zig");
const identity = @import("identity.zig");
const ids = @import("../ids.zig");
const note_revision = @import("note_revision.zig");
const pull_board = @import("pull_board.zig");
const replica = @import("../memory/replica_note.zig");

const Allocator = std.mem.Allocator;
const equal = std.mem.eql;
pub const Revision = note_revision.Revision;

pub const Target = struct {
    peer_id: []const u8,
    peer: client.PeerSnapshot,
    member_id: []const u8,
    can_write: bool,

    pub fn sameWriter(current: Target, original: Target) bool {
        return current.can_write and equal(u8, current.peer_id, original.peer_id) and
            equal(u8, current.member_id, original.member_id) and
            equal(u8, current.peer.url, original.peer.url) and equal(u8, current.peer.public_key, original.peer.public_key);
    }
};

pub const Confirmation = struct {
    hash: []const u8,
    since: i64,
    own: identity.Identity,
};

pub fn scope(db: sqlite.Db, arena: Allocator, note: Note, member: Member) !?Target {
    if (member.kind != .human or !std.mem.eql(u8, note.scope, "project") or note.memberId != null) return null;
    const project_id = note.projectId orelse return null;
    const source_org_id = note.orgId orelse return null;
    const stmt = try codes.prepared(db,
        \\SELECT p.home_instance, g.permission, peer.url, peer.public_key FROM projects p
        \\JOIN notes n ON n.project_id = p.id AND n.org_id = p.org_id AND n.origin_instance = p.home_instance
        \\JOIN grants g ON g.project_id = p.id AND g.origin_instance = p.home_instance
        \\JOIN orgs o ON o.id = g.org_id AND o.origin_instance = p.home_instance
        \\JOIN instance i ON i.id = o.home_instance
        \\JOIN peers peer ON peer.id = p.home_instance AND peer.revoked_at IS NULL
        \\WHERE p.id = ? AND p.org_id = ? AND o.id = ? AND n.id = ?
        \\  AND p.origin_instance = p.home_instance
        \\  AND p.home_instance <> i.id
        \\  AND NOT EXISTS (
        \\    SELECT 1 FROM fed_copy_tombstones t WHERE t.peer_id = p.home_instance
        \\      AND t.project_id = p.id AND t.table_name = 'notes' AND t.row_id = n.id
        \\      AND t.hlc >= COALESCE(n.hlc, '')
        \\  )
        \\  AND EXISTS (
        \\    SELECT 1 FROM members m WHERE m.id = ? AND m.org_id = o.id AND m.kind = 'human'
        \\      AND NULLIF(m.user_id, '') NOT GLOB 'remote:*'
        \\      AND (m.origin_instance IS NULL OR m.origin_instance = i.id)
        \\  )
    , &.{ .{ .text = project_id }, .{ .text = source_org_id }, .{ .text = member.orgId }, .{ .text = note.id }, .{ .text = member.id } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    const peer_id = try stmt.textAlloc(arena, 0) orelse return error.CorruptRow;
    const permission = (try stmt.text(1)) orelse return error.CorruptRow;
    const url = try stmt.textAlloc(arena, 2) orelse return error.CorruptRow;
    const key = try stmt.textAlloc(arena, 3) orelse return error.CorruptRow;
    return .{
        .peer_id = peer_id,
        .peer = .{ .url = url, .public_key = key },
        .member_id = member.id,
        .can_write = member.role.atLeast(.member) and std.mem.eql(u8, permission, "write"),
    };
}

pub fn update(call: *Call, target: Target, note_id: []const u8, input: Input) !Confirmation {
    const app = call.services.app;
    const arena = call.res.arena;
    const own = identity.load(call) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return error.RemoteNote,
    };
    const since = try codes.run(app, pull_board.CursorRequest{ .arena = arena, .peer_id = target.peer_id }, pull_board.committedCursor);
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .noteId = note_id,
        .memberId = target.member_id,
        .baseHash = input.base_hash,
        .text = input.body,
        .meta = .{ .type = input.note_type, .tags = input.tags, .confidence = input.confidence },
    }, .{ .emit_null_optional_fields = false });
    const res = client.sendNote(arena, app, own, target.peer_id, target.peer, body) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        error.PeerChanged, error.InvalidUrl, error.HttpsRequired, error.UrlCredentials, error.InvalidSignedPost => return error.RemoteNote,
        else => return error.RemoteNoteUnconfirmed,
    };
    switch (res.status) {
        200 => {},
        409 => return error.RemoteNoteConflict,
        400, 401, 403, 404 => return error.RemoteNoteRefused,
        else => return error.RemoteNoteUnconfirmed,
    }
    const Ack = struct { hash: json.Str };
    const ack = std.json.parseFromSliceLeaky(Ack, arena, res.body, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.RemoteNoteUnconfirmed,
    };
    if (ack.hash.text.len != 64) return error.RemoteNoteUnconfirmed;
    for (ack.hash.text) |byte| if (!std.ascii.isHex(byte)) return error.RemoteNoteUnconfirmed;
    return .{ .hash = ack.hash.text, .since = since, .own = own };
}

pub fn findRevision(call: *Call, target: Target, note: Note, confirmed: Confirmation) !?Revision {
    const org_id = note.orgId orelse return null;
    const project_id = note.projectId orelse return null;
    const app = call.services.app;
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    const deadline = timeout.toDeadline(app.io);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var since = confirmed.since;
    var limit: u16 = client.page_limit;
    for (0..12) |_| {
        _ = scratch.reset(.retain_capacity);
        const page = client.fetchPeerPage(scratch.allocator(), app, confirmed.own, target.peer_id, target.peer, since, limit, deadline) catch |err| switch (err) {
            error.BodyTooLarge => {
                if (limit == 1) return err;
                limit = @max(1, limit / 2);
                continue;
            },
            else => return err,
        };
        var high = since;
        var seen: ?client.Change = null;
        for (page.changes) |entry| {
            if (entry.seq <= high) return error.InvalidFeedPage;
            high = entry.seq;
            if (equal(u8, entry.table, "notes") and equal(u8, entry.projectId, project_id) and equal(u8, entry.rowId, note.id))
                seen = entry;
        }
        if (page.next != high or page.changes.len > limit) return error.InvalidFeedPage;
        if (seen) |change| {
            const decoded = note_revision.decode(change, .{
                .id = note.id,
                .org_id = org_id,
                .project_id = project_id,
                .disk = note.path,
                .hash = confirmed.hash,
                .peer_id = target.peer_id,
                .now = ids.nowMs(app.io),
            }) orelse return null;
            const arena = call.res.arena;
            return .{
                .id = note.id,
                .org_id = org_id,
                .project_id = project_id,
                .disk = note.path,
                .hash = confirmed.hash,
                .hlc = try arena.dupe(u8, decoded.hlc),
                .origin = target.peer_id,
                .bytes = try arena.dupe(u8, decoded.bytes),
            };
        }
        if (page.changes.len < limit) return null;
        since = high;
        limit = @min(client.page_limit, limit * 2);
    }
    return null;
}

pub const Import = struct {
    arena: Allocator,
    io: std.Io,
    home: []const u8,
    note: Note,
    base_hash: []const u8,
    revision: Revision,
};

pub fn importRevision(db: sqlite.Db, args: Import) !void {
    const rev = args.revision;
    if (!equal(u8, args.note.id, rev.id) or !equal(u8, args.note.path, rev.disk) or
        !equal(u8, args.note.hash, args.base_hash)) return error.StaleNote;
    try replica.update(db, .{
        .arena = args.arena,
        .io = args.io,
        .home = args.home,
        .base_hash = args.base_hash,
        .revision = rev,
    }, try replica.project(args.arena, rev));
}
