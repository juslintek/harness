const std = @import("std");
const create_format = @import("../memory/create_format.zig");
const vault = @import("../memory/vault.zig");
const client = @import("client.zig");
const Clock = @import("feed_capture.zig").Clock;

pub const Target = struct {
    id: []const u8,
    org_id: []const u8,
    project_id: []const u8,
    disk: []const u8,
    hash: []const u8,
    peer_id: []const u8,
    now: i64,
};

pub const Revision = struct {
    id: []const u8,
    org_id: []const u8,
    project_id: []const u8,
    disk: []const u8,
    hash: []const u8,
    hlc: []const u8,
    origin: []const u8,
    bytes: []const u8,
};

pub const Tombstone = struct {
    id: []const u8,
    project_id: []const u8,
    origin: []const u8,
    hlc: []const u8,
};

fn field(data: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = data.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

pub fn decode(change: client.Change, target: Target) ?Revision {
    const revision = decodePeer(change, target.peer_id, target.now) orelse return null;
    if (!eq(revision.id, target.id) or !eq(revision.org_id, target.org_id) or
        !eq(revision.project_id, target.project_id) or !eq(revision.disk, target.disk) or
        !eq(revision.hash, target.hash)) return null;
    return revision;
}

pub fn decodePeer(change: client.Change, peer_id: []const u8, now: i64) ?Revision {
    if (change.op != .put or !validChange(change, peer_id, now)) return null;
    const payload = change.data orelse return null;
    if (payload != .object) return null;
    const data = payload.object;
    const id = field(data, "id") orelse return null;
    const scope = field(data, "scope") orelse return null;
    const org_id = field(data, "org_id") orelse return null;
    const project_id = field(data, "project_id") orelse return null;
    const disk = field(data, "disk") orelse return null;
    const hash = field(data, "hash") orelse return null;
    const bytes = field(data, "body") orelse return null;
    if (!eq(id, change.rowId) or !eq(scope, "project") or !eq(project_id, change.projectId)) return null;

    const location = vault.locate(disk) orelse return null;
    if (location != .project or !eq(location.project.org, org_id) or !eq(location.project.project, project_id) or
        !std.unicode.utf8ValidateSlice(bytes) or !vault.matchesHash(bytes, hash)) return null;

    return .{
        .id = id,
        .org_id = org_id,
        .project_id = project_id,
        .disk = disk,
        .hash = hash,
        .hlc = change.hlc,
        .origin = change.origin,
        .bytes = bytes,
    };
}

pub fn decodeDeletion(change: client.Change, peer_id: []const u8, now: i64) ?Tombstone {
    if (change.op != .del or change.data != null or !validChange(change, peer_id, now)) return null;
    return .{ .id = change.rowId, .project_id = change.projectId, .origin = change.origin, .hlc = change.hlc };
}

fn validChange(change: client.Change, peer_id: []const u8, now: i64) bool {
    if (!eq(change.table, "notes") or !eq(change.origin, peer_id) or !create_format.validId(change.rowId) or
        !validProjectId(change.projectId)) return false;
    const clock = Clock.parse(change.hlc) catch return false;
    return eq(change.hlc[19..], change.origin) and clock.ms <= (std.math.cast(u64, now +| 5 * 60_000) orelse 0);
}

fn validProjectId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

fn eq(first: []const u8, second: []const u8) bool {
    return std.mem.eql(u8, first, second);
}

test "note feed revision binds identity, canonical path, stamp and exact bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = "---\nid: note\n---\n\n# Café\r\n";
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const target: Target = .{
        .id = "note",
        .org_id = "source",
        .project_id = "project",
        .disk = "orgs/source/projects/project/nested/note.md",
        .hash = &hash,
        .peer_id = "peer",
        .now = 1,
    };
    var data: std.json.ObjectMap = .empty;
    for ([_]struct { []const u8, []const u8 }{
        .{ "id", target.id },
        .{ "scope", "project" },
        .{ "org_id", target.org_id },
        .{ "project_id", target.project_id },
        .{ "disk", target.disk },
        .{ "hash", target.hash },
        .{ "body", bytes },
    }) |pair| try data.put(arena.allocator(), pair[0], .{ .string = pair[1] });
    const valid: client.Change = .{
        .seq = 1,
        .projectId = target.project_id,
        .table = "notes",
        .rowId = target.id,
        .op = .put,
        .hlc = "0000000000001-0000-peer",
        .origin = target.peer_id,
        .data = .{ .object = data },
    };
    const revision = decode(valid, target).?;
    try std.testing.expectEqualDeep(revision, decodePeer(valid, target.peer_id, target.now).?);
    try std.testing.expect(decodePeer(valid, "other-peer", target.now) == null);
    try std.testing.expectEqualStrings(bytes, revision.bytes);
    try std.testing.expectEqualStrings(&hash, revision.hash);

    var change = valid;
    for ([_][]const u8{ "invalid", "0000000000001-0000-other-peer", "0000000300002-0000-peer" }) |stamp| {
        change.hlc = stamp;
        try std.testing.expect(decode(change, target) == null);
    }

    change = valid;
    change.projectId = "other-project";
    try std.testing.expect(decode(change, target) == null);
    change = valid;
    change.origin = "other-peer";
    try std.testing.expect(decode(change, target) == null);
    change = valid;
    change.op = .del;
    try std.testing.expect(decode(change, target) == null);

    change = valid;
    for ([_]struct { []const u8, []const u8 }{
        .{ "id", "other-note" },
        .{ "scope", "org" },
        .{ "org_id", "other-org" },
        .{ "project_id", "other-project" },
        .{ "disk", "orgs/source/projects/project/../note.md" },
        .{ "hash", "bad-hash" },
        .{ "body", "other body" },
    }) |pair| {
        const value = data.getPtr(pair[0]).?;
        const before = value.*;
        value.* = .{ .string = pair[1] };
        try std.testing.expect(decode(change, target) == null);
        value.* = before;
    }

    for ([_][]const u8{
        "orgs/other-org/projects/project/nested/note.md",
        "orgs/source/projects/other-project/nested/note.md",
        "orgs/source/projects/project/../note.md",
    }) |disk| {
        var unsafe = target;
        unsafe.disk = disk;
        data.getPtr("disk").?.* = .{ .string = disk };
        try std.testing.expect(decode(change, unsafe) == null);
    }

    const invalid_utf8 = "\xff";
    std.crypto.hash.sha2.Sha256.hash(invalid_utf8, &digest, .{});
    const invalid_hash = std.fmt.bytesToHex(digest, .lower);
    var invalid = target;
    invalid.hash = &invalid_hash;
    data.getPtr("disk").?.* = .{ .string = target.disk };
    data.getPtr("body").?.* = .{ .string = invalid_utf8 };
    data.getPtr("hash").?.* = .{ .string = &invalid_hash };
    try std.testing.expect(decode(change, invalid) == null);
}

test "note feed revision deletion requires the pinned origin, canonical labels and null data" {
    const valid: client.Change = .{
        .seq = 2,
        .projectId = "project",
        .table = "notes",
        .rowId = "shared-note",
        .op = .del,
        .hlc = "0000000000001-0000-peer",
        .origin = "peer",
        .data = null,
    };
    const deleted = decodeDeletion(valid, "peer", 1).?;
    try std.testing.expectEqualStrings(valid.rowId, deleted.id);
    try std.testing.expectEqualStrings(valid.projectId, deleted.project_id);
    try std.testing.expectEqualStrings(valid.origin, deleted.origin);
    try std.testing.expectEqualStrings(valid.hlc, deleted.hlc);
    try std.testing.expect(decodeDeletion(valid, "other-peer", 1) == null);

    var change = valid;
    change.data = .{ .object = .empty };
    try std.testing.expect(decodeDeletion(change, "peer", 1) == null);
    change = valid;
    change.op = .put;
    try std.testing.expect(decodeDeletion(change, "peer", 1) == null);
    change = valid;
    change.table = "tasks";
    try std.testing.expect(decodeDeletion(change, "peer", 1) == null);
    change = valid;
    change.rowId = "../shared-note";
    try std.testing.expect(decodeDeletion(change, "peer", 1) == null);
    change = valid;
    change.projectId = "org/project";
    try std.testing.expect(decodeDeletion(change, "peer", 1) == null);
    change = valid;
    for ([_][]const u8{ "0000000000001-0000-other-peer", "0000000300002-0000-peer" }) |stamp| {
        change.hlc = stamp;
        try std.testing.expect(decodeDeletion(change, "peer", 1) == null);
    }
}
