const std = @import("std");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const identity = @import("identity.zig");
const transport = @import("pair_transport.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const encoder = std.base64.url_safe_no_pad.Encoder;
const max_safe_integer = 9_007_199_254_740_991;
pub const page_limit = 500;

pub const LeaseReply = transport.Reply;
pub const LeaseAction = union(enum) {
    grant: struct { ttl_ms: i64, renew: bool = false },
    release,
};

pub const Change = struct {
    seq: i64,
    projectId: []const u8,
    table: []const u8,
    rowId: []const u8,
    op: enum { put, del },
    hlc: []const u8,
    origin: []const u8,
    data: ?Value,
};

pub const Page = struct {
    changes: []const Change,
    next: i64,
};

pub const PeerSnapshot = struct {
    url: []const u8,
    public_key: []const u8,
};

pub fn peerMatches(db: sqlite.Db, peer_id: []const u8, peer: PeerSnapshot) !bool {
    return codes.exists(
        db,
        "SELECT 1 FROM peers WHERE id = ? AND url = ? AND public_key = ? AND revoked_at IS NULL",
        &.{ .{ .text = peer_id }, .{ .text = peer.url }, .{ .text = peer.public_key } },
    );
}

const PeerCheck = struct { id: []const u8, peer: PeerSnapshot };

fn sameActivePeer(db: sqlite.Db, args: PeerCheck) !bool {
    return peerMatches(db, args.id, args.peer);
}

pub fn fetchPeerPage(arena: Allocator, app: *App, own: identity.Identity, peer_id: []const u8, peer: PeerSnapshot, since: i64, limit: u16, timeout: ?std.Io.Timeout) !Page {
    if (since < 0 or since > max_safe_integer or limit == 0 or limit > page_limit) return error.InvalidFeedQuery;
    const check: PeerCheck = .{ .id = peer_id, .peer = peer };
    if (!try codes.run(app, check, sameActivePeer)) return error.PeerChanged;
    var entropy: [16]u8 = undefined;
    try app.io.randomSecure(&entropy);
    const signed = try sign(arena, own, peer_id, since, limit, ids.nowMs(app.io), entropy);
    const canonical_origin = try transport.origin(arena, peer.url);
    const reply = try transport.getWithTimeout(arena, app.io, canonical_origin, signed, timeout);
    if (!try codes.run(app, check, sameActivePeer)) return error.PeerChangedAfterSend;
    if (reply.status < 200 or reply.status >= 300) return error.PeerRefusedFeed;
    return parsePage(arena, reply.body);
}

pub fn sendLease(arena: Allocator, app: *App, own: identity.Identity, peer_id: []const u8, peer: PeerSnapshot, task_id: []const u8, member_id: []const u8, action: LeaseAction) !LeaseReply {
    var entropy: [16]u8 = undefined;
    try app.io.randomSecure(&entropy);
    const signed = try signLease(arena, own, peer_id, task_id, member_id, action, ids.nowMs(app.io), entropy);
    return sendSignedPost(arena, app, peer_id, peer, signed);
}

pub fn sendNote(arena: Allocator, app: *App, own: identity.Identity, peer_id: []const u8, peer: PeerSnapshot, body: []const u8) !transport.Reply {
    var entropy: [16]u8 = undefined;
    try app.io.randomSecure(&entropy);
    const signed = try signRequest(arena, own, peer_id, "POST", transport.note_path, body, ids.nowMs(app.io), entropy);
    return sendSignedPost(arena, app, peer_id, peer, .{ .signed = signed, .body = body });
}

fn sendSignedPost(arena: Allocator, app: *App, peer_id: []const u8, peer: PeerSnapshot, request: transport.SignedPost) !transport.Reply {
    const check: PeerCheck = .{ .id = peer_id, .peer = peer };
    if (!try codes.run(app, check, sameActivePeer)) return error.PeerChanged;
    const canonical_origin = try transport.origin(arena, peer.url);
    const reply = try transport.postSigned(arena, app.io, canonical_origin, request);
    if (!try codes.run(app, check, sameActivePeer)) return error.PeerChangedAfterSend;
    return reply;
}

fn signLease(arena: Allocator, own: identity.Identity, peer_id: []const u8, task_id: []const u8, member_id: []const u8, action: LeaseAction, now: i64, entropy: [16]u8) !transport.SignedPost {
    for ([_][]const u8{ task_id, member_id }) |id| {
        if (id.len == 0 or id.len > 400) return error.InvalidLeaseRequest;
        const length = std.unicode.utf8CountCodepoints(id) catch return error.InvalidLeaseRequest;
        if (length > 100) return error.InvalidLeaseRequest;
    }
    const target = switch (action) {
        .grant => |grant| blk: {
            if (grant.ttl_ms < 1 or grant.ttl_ms > max_safe_integer) return error.InvalidLeaseRequest;
            break :blk transport.lease_path;
        },
        .release => transport.lease_release_path,
    };
    const grant = if (action == .grant) action.grant else null;
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .taskId = task_id,
        .memberId = member_id,
        .ttlMs = if (grant) |value| @as(?i64, value.ttl_ms) else null,
        .renew = if (grant != null and grant.?.renew) @as(?bool, true) else null,
    }, .{ .emit_null_optional_fields = false });
    return .{ .signed = try signRequest(arena, own, peer_id, "POST", target, body, now, entropy), .body = body };
}

fn sign(arena: Allocator, own: identity.Identity, peer_id: []const u8, since: i64, limit: u16, now: i64, entropy: [16]u8) !transport.SignedRequest {
    const target = try std.fmt.allocPrint(arena, transport.feed_path ++ "?since={d}&limit={d}", .{ since, limit });
    return signRequest(arena, own, peer_id, "GET", target, "", now, entropy);
}

fn signRequest(arena: Allocator, own: identity.Identity, peer_id: []const u8, method: []const u8, target: []const u8, body: []const u8, now: i64, entropy: [16]u8) !transport.SignedRequest {
    const timestamp = try std.fmt.allocPrint(arena, "{d}", .{now});
    const nonce = encoder.encode(try arena.alloc(u8, encoder.calcSize(entropy.len)), &entropy);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
    const body_hash = std.fmt.bytesToHex(digest, .lower);
    const message = try std.fmt.allocPrint(arena, "{s}\n{s}\n{s}\n{s}\n{s}\n{s}\n{s}", .{
        method, target, timestamp, nonce, &body_hash, own.instance_id, peer_id,
    });
    const sig = (try own.key_pair.sign(message, null)).toBytes();
    return .{
        .target = target,
        .instance = own.instance_id,
        .timestamp = timestamp,
        .nonce = nonce,
        .signature = encoder.encode(try arena.alloc(u8, encoder.calcSize(sig.len)), &sig),
    };
}

const WireChange = struct {
    seq: Value,
    projectId: []const u8,
    table: []const u8,
    rowId: []const u8,
    op: []const u8,
    hlc: []const u8,
    origin: []const u8,
    data: ?Value,
};

fn parsePage(arena: Allocator, body: []const u8) !Page {
    const WirePage = struct { changes: []const WireChange, next: Value };
    const normalized = try parity.normalizeJsonSurrogates(arena, body);
    const wire = std.json.parseFromSliceLeaky(WirePage, arena, normalized, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidFeedPage,
    };
    if (wire.changes.len > page_limit) return error.InvalidFeedPage;
    const next = try parseSeq(wire.next);
    const changes = try arena.alloc(Change, wire.changes.len);
    for (changes, wire.changes) |*change, row| {
        if (row.data) |data| {
            if (data != .object) return error.InvalidFeedPage;
            for (data.object.values()) |cell| switch (cell) {
                .integer, .string, .null => {},
                .float => |number| if (!std.math.isFinite(number)) return error.InvalidFeedPage,
                else => return error.InvalidFeedPage,
            };
        }
        change.* = .{
            .seq = try parseSeq(row.seq),
            .projectId = row.projectId,
            .table = row.table,
            .rowId = row.rowId,
            .op = std.meta.stringToEnum(@FieldType(Change, "op"), row.op) orelse return error.InvalidFeedPage,
            .hlc = row.hlc,
            .origin = row.origin,
            .data = row.data,
        };
    }
    return .{ .changes = changes, .next = next };
}

fn parseSeq(value: Value) error{InvalidFeedPage}!i64 {
    switch (value) {
        .integer => |n| {
            if (n < 0 or n > max_safe_integer) return error.InvalidFeedPage;
            return n;
        },
        .float => |n| {
            if (!std.math.isFinite(n) or n < 0 or n > max_safe_integer or n != @trunc(n)) return error.InvalidFeedPage;
            return @intFromFloat(n);
        },
        else => return error.InvalidFeedPage,
    }
}

fn fixtureIdentity() !identity.Identity {
    return .{
        .instance_id = "sender-id",
        .name = "",
        .public_key = "",
        .fingerprint = @splat(0),
        .key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(0)),
    };
}

test "federation outbound: signs the Bun GET feed target and destination instance" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const signed = try sign(arena.allocator(), try fixtureIdentity(), "recipient-id", 42, 500, 1770000000000, @splat(0));
    try std.testing.expectEqualStrings("/federation/changes?since=42&limit=500", signed.target);
    try std.testing.expectEqualStrings("sender-id", signed.instance);
    try std.testing.expectEqualStrings("1770000000000", signed.timestamp);
    try std.testing.expectEqualStrings("AAAAAAAAAAAAAAAAAAAAAA", signed.nonce);
    try std.testing.expectEqualStrings("3O4DXRf0Bwt21aaVAniFNyhdGg_rIhI5Jp_fAuaMnmTmPaL1ibF_P6zyklK9vi8ppehRE7_6wMXa5y5zce4vAg", signed.signature);
}

test "federation outbound: validates feed wire types and requires the nullable data field" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const row =
        \\{"seq":42,"projectId":"p","table":"tasks","rowId":"t","op":"put","hlc":"x","origin":"sender"
    ;
    const page = try parsePage(a, "{\"changes\":[" ++ row ++ ",\"data\":{\"title\":\"A\",\"rank\":1.5,\"other\":null}}],\"next\":99}");
    try std.testing.expectEqual(@as(i64, 99), page.next);
    try std.testing.expectEqual(@as(i64, 42), page.changes[0].seq);
    try std.testing.expectEqual(.put, page.changes[0].op);
    try std.testing.expectEqualStrings("A", page.changes[0].data.?.object.get("title").?.string);
    const null_page = try parsePage(a, "{\"changes\":[" ++ row ++ ",\"data\":null}],\"next\":42}");
    try std.testing.expect(null_page.changes[0].data == null);
    try std.testing.expectError(error.InvalidFeedPage, parsePage(a, "{\"changes\":[" ++ row ++ "}],\"next\":42}"));
    try std.testing.expectError(error.InvalidFeedPage, parsePage(a, "{\"changes\":[" ++ row ++ ",\"data\":{\"bad\":true}}],\"next\":42}"));
    try std.testing.expectError(error.InvalidFeedPage, parsePage(a, "{\"changes\":[],\"next\":\"42\"}"));
    try std.testing.expectError(error.InvalidFeedPage, parsePage(a, "{\"changes\":[],\"next\":9007199254740992}"));
}

test "federation outbound: refuses missing, changed and revoked peers before network access" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = try fixtureIdentity();
    const peer: PeerSnapshot = .{ .url = "invalid URL", .public_key = "fixture-key" };
    try testing.expectError(error.PeerChanged, fetchPeerPage(a, &fixture.app, own, "unknown", peer, 0, page_limit, null));
    try fixture.db.exec(
        \\INSERT INTO peers (id, name, url, public_key, paired_at, revoked_at)
        \\VALUES ('revoked', 'Revoked peer', 'invalid URL', 'fixture-key', 1, 2),
        \\       ('changed', 'Changed peer', 'invalid URL', 'different-key', 1, NULL)
    );
    try testing.expectError(error.PeerChanged, fetchPeerPage(a, &fixture.app, own, "revoked", peer, 0, page_limit, null));
    try testing.expectError(error.PeerChanged, fetchPeerPage(a, &fixture.app, own, "changed", peer, 0, page_limit, null));
}

test "federation outbound: signs serialized grant, renew and release bodies" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const own = try fixtureIdentity();
    const fixtures = [_]struct { action: LeaseAction, path: []const u8, body: []const u8, signature: []const u8 }{
        .{
            .action = .{ .grant = .{ .ttl_ms = 300_000 } },
            .path = "/federation/lease",
            .body = "{\"taskId\":\"task\",\"memberId\":\"member\",\"ttlMs\":300000}",
            .signature = "fN4gYwbe-edT8HaUBDzxU8JCn0okP2Wp18mAE_XP0uQYGoIiKS2VlS82WnG2HJv-gUlPMwO1pMdI_3AUWE7XBw",
        },
        .{
            .action = .{ .grant = .{ .ttl_ms = 300_000, .renew = true } },
            .path = "/federation/lease",
            .body = "{\"taskId\":\"task\",\"memberId\":\"member\",\"ttlMs\":300000,\"renew\":true}",
            .signature = "iTaE7Wo5Kjr8z_oeUcd_qFPVU8GNIV2l7X3i_YMCcGFy9HJ2XIfMPwYIIXUPQ0zDZyQ8jy-_LsS0NN_IvpfvDg",
        },
        .{
            .action = .release,
            .path = "/federation/lease/release",
            .body = "{\"taskId\":\"task\",\"memberId\":\"member\"}",
            .signature = "GvdUsw3Gk7pFLVItTtTAltTsWasxWwxSBO2FhefnUi22x27BcQRPqcvvSB0rJlkbZWHDeIG6zF1KGVSN9j6ABw",
        },
    };
    for (fixtures) |fixture| {
        const signed = try signLease(arena.allocator(), own, "recipient-id", "task", "member", fixture.action, 1770000000000, @splat(0));
        try std.testing.expectEqualStrings(fixture.path, signed.signed.target);
        try std.testing.expectEqualStrings(fixture.body, signed.body);
        try std.testing.expectEqualStrings(fixture.signature, signed.signed.signature);
    }
}

test "federation outbound: lease refuses inactive peers and notices snapshot changes" {
    const testing = std.testing;
    const Fixture = @import("../auth/fixture.zig").Fixture;
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = try fixtureIdentity();
    const peer: PeerSnapshot = .{ .url = "http://localhost:9000", .public_key = "fixture-key" };
    try testing.expectError(error.PeerChanged, sendLease(a, &fixture.app, own, "unknown", peer, "task", "member", .release));
    try fixture.db.exec(
        \\INSERT INTO peers (id, name, url, public_key, paired_at)
        \\VALUES ('peer', 'Peer', 'http://localhost:9000', 'fixture-key', 1)
    );
    const check: PeerCheck = .{ .id = "peer", .peer = peer };
    try testing.expect(try codes.run(&fixture.app, check, sameActivePeer));
    try fixture.db.exec("UPDATE peers SET url = 'http://localhost:9001' WHERE id = 'peer'");
    try testing.expect(!try codes.run(&fixture.app, check, sameActivePeer));
    try fixture.db.exec("UPDATE peers SET url = 'http://localhost:9000', public_key = 'new-key' WHERE id = 'peer'");
    try testing.expect(!try codes.run(&fixture.app, check, sameActivePeer));
    try fixture.db.exec("UPDATE peers SET public_key = 'fixture-key', revoked_at = 2 WHERE id = 'peer'");
    try testing.expect(!try codes.run(&fixture.app, check, sameActivePeer));
    try testing.expectError(error.PeerChanged, sendLease(a, &fixture.app, own, "peer", peer, "task", "member", .release));
}
