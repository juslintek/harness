const std = @import("std");
const builtin = @import("builtin");
const transfer = @import("home_transfer.zig");
const transport = @import("../selfupdate/update_transport.zig");
const wire = transport.wire;
const fs_identity = @import("../fs_identity.zig");

test "controller: public authority is opaque and lacks a metadata constructor" {
    try std.testing.expect(@typeInfo(transfer.Controller) == .@"opaque");
    try std.testing.expect(@typeInfo(transfer.Authorization) == .@"opaque");
    try std.testing.expect(!@hasDecl(transfer.Authorization, "init"));
    try std.testing.expect(!@hasDecl(transfer.Controller, "fromPlan"));
}

test "controller: serialized binding cannot authorize a closed unobserved transport" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    const identity = try fs_identity.descriptorIdentity(home.dir);
    var device_buffer: [32]u8 = undefined;
    var inode_buffer: [32]u8 = undefined;
    const home_id = wire.FsID{
        .device = try std.fmt.bufPrint(&device_buffer, "{d}", .{identity.device}),
        .inode = try std.fmt.bufPrint(&inode_buffer, "{d}", .{identity.inode}),
    };
    const commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const release = wire.Release{ .ref = "v1", .version = "fixture", .commit = commit, .directoryId = home_id };
    const plan = wire.Plan{
        .pin = .{ .id = "pin", .repo = "repo", .branch = "main", .commitSha = commit, .createdBy = "owner", .createdAt = 1, .decidedBy = null, .decidedAt = null, .flaggedPathsJson = "[]" },
        .previous = release,
        .candidate = release,
        .homeId = home_id,
        .instanceId = "01234567-89ab-cdef-0123-456789abcdef",
        .port = 8080,
        .snapshotDirectoryId = home_id,
        .updateRequestsABI = 1,
    };
    const epoch = "0123456789abcdef0123456789abcdef";
    var unobserved = transport.Transport{
        .connection = .{ .io = std.testing.io, .gpa = std.testing.allocator, .fd = -1, .parent = 1, .identity = undefined, .epoch = epoch.*, .generation = 1, .state = .closed },
        .mode = .initial_previous,
        .session = try wire.Session.init(epoch, 1, .previous),
    };
    defer unobserved.deinit();
    const binding = wire.Envelope{ .op = .PREPARED, .epoch = epoch, .tx = "", .generation = 1, .seq = 4, .body = .{ .PREPARED = .{ .reserved = .{ .result = .reserved, .transaction = "11111111111111111111111111111111", .plan = plan } } } };
    try std.testing.expectError(error.ReleaseMismatch, transfer.Controller.create(std.testing.allocator, &unobserved, binding, home.dir, "other", commit));
    try std.testing.expectError(error.Closed, transfer.Controller.create(std.testing.allocator, &unobserved, binding, home.dir, "fixture", commit));
    try std.testing.expect(unobserved.failed);
    try std.testing.expect(!unobserved.binding_claimed);
}
