const std = @import("std");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Peer = struct {
    id: []const u8,
    name: []const u8,
    url: []const u8,
    fingerprint: [16]u8,
    pairedAt: i64,
    lastSeenAt: ?i64,
    revokedAt: ?i64,
};

const Share = struct {
    projectId: []const u8,
    projectName: []const u8,
    peerId: []const u8,
    peerName: ?[]const u8,
    permission: []const u8,
};

const ShareQuery = struct {
    arena: Allocator,
    user_id: []const u8,
};

fn fingerprint(arena: Allocator, public_key: []const u8) ![16]u8 {
    const units = try std.unicode.utf8ToUtf16LeAlloc(arena, public_key);
    defer arena.free(units);
    const alphabet = &std.base64.standard.Decoder.char_to_index;
    var hasher = Sha256.init(.{});
    var bits: u16 = 0;
    var pending: u4 = 0;
    for (units) |unit| {
        const byte: u8 = @truncate(std.mem.littleToNative(u16, unit));
        if (byte == '=') break;
        const sextet = switch (byte) {
            '-' => 62,
            '_' => 63,
            else => alphabet[byte],
        };
        if (sextet >= 64) continue;
        bits = (bits << 6) | sextet;
        pending += 6;
        if (pending >= 8) {
            pending -= 8;
            hasher.update(&.{@truncate(bits >> pending)});
        }
    }
    const digest = hasher.finalResult();
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

fn readPeers(db: sqlite.Db, arena: Allocator) ![]Peer {
    const stmt = try codes.prepared(db,
        \\SELECT id, name, url, public_key, paired_at, last_seen_at, revoked_at
        \\FROM peers ORDER BY paired_at, id
    , &.{});
    defer stmt.finalize();

    var rows: std.ArrayList(Peer) = .empty;
    while (try stmt.step()) {
        const public_key = (try stmt.text(3)) orelse return error.CorruptRow;
        try rows.append(arena, .{
            .id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
            .name = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
            .url = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
            .fingerprint = try fingerprint(arena, public_key),
            .pairedAt = stmt.int(4),
            .lastSeenAt = if (stmt.isNull(5)) null else stmt.int(5),
            .revokedAt = if (stmt.isNull(6)) null else stmt.int(6),
        });
    }
    return rows.items;
}

fn readShares(db: sqlite.Db, query: ShareQuery) ![]Share {
    const stmt = try codes.prepared(db,
        \\SELECT p.id, p.name, o.home_instance, peer.name, g.permission
        \\FROM grants g
        \\JOIN orgs o ON o.id = g.org_id
        \\JOIN projects p ON p.id = g.project_id
        \\JOIN members m ON m.org_id = p.org_id AND m.user_id = ? AND m.role IN ('owner', 'admin')
        \\LEFT JOIN peers peer ON peer.id = o.home_instance
        \\WHERE o.home_instance IS NOT NULL AND p.home_instance IS NULL
        \\ORDER BY g.created_at, g.id
    , &.{.{ .text = query.user_id }});
    defer stmt.finalize();

    const arena = query.arena;
    var rows: std.ArrayList(Share) = .empty;
    while (try stmt.step()) try rows.append(arena, .{
        .projectId = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
        .projectName = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
        .peerId = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
        .peerName = try stmt.textAlloc(arena, 3),
        .permission = (try stmt.textAlloc(arena, 4)) orelse return error.CorruptRow,
    });
    return rows.items;
}

pub fn peers(call: *Call) !void {
    const rows = try codes.run(call.services.app, call.res.arena, readPeers);
    try headers.sendJson(call.res, rows);
}

pub fn shares(call: *Call) !void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const rows = try codes.run(call.services.app, ShareQuery{
        .arena = call.res.arena,
        .user_id = actor.user_id,
    }, readShares);
    try headers.sendJson(call.res, rows);
}
