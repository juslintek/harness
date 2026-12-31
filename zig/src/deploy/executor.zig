const std = @import("std");
const agents = @import("../agents/routes.zig");
const App = @import("../app.zig").App;
const identity = @import("../federation/identity.zig");
const pairing = @import("../federation/pair_routes.zig");
const federation_transport = @import("../federation/pair_transport.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const sessions = @import("../auth/sessions.zig");
const plan = @import("plan.zig");
const requests = @import("request_reads.zig");
const targets = @import("targets.zig");
const Transport = @import("ssh_transport.zig").Transport;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const health_timeout: Io.Duration = .fromSeconds(60);
const probe_timeout: Io.Duration = .fromSeconds(2);
const poll_interval: Io.Duration = .fromMilliseconds(250);
const next = "log in to the agents (claude, codex) on the new instance; no login was copied";

pub const Result = struct {
    instanceId: []const u8,
    paired: bool,
    next: []const u8,
    url: ?[]const u8 = null,

    pub fn jsonStringify(self: Result, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("instanceId");
        try writer.write(self.instanceId);
        try writer.objectField("paired");
        try writer.write(self.paired);
        try writer.objectField("next");
        try writer.write(self.next);
        if (self.url) |url| {
            try writer.objectField("url");
            try writer.write(url);
        }
        try writer.endObject();
    }
};

pub fn failureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.Canceled => "deploy interrupted",
        error.InvalidDeployTarget => "invalid deployment target",
        error.DetectOsFailed => "uname failed",
        error.ReadLoginFailed => "printenv HOME failed",
        error.UnsupportedTargetOs => "unsupported target os",
        error.InvalidLoginHome => "unusable login directory",
        error.CopyBinaryFailed => "could not copy the approved binary",
        error.WriteLogDirectoryFailed => "could not prepare the service log directory",
        error.WriteUnitFailed => "could not write the service unit",
        error.WriteInviteFailed => "could not write the pairing invite",
        error.StartServiceFailed => "could not start the service",
        error.HealthTimeout => "the new instance did not answer /api/health in time",
        error.PairingFailed => "could not pair with the new instance",
        error.DeployTransportFailed => "could not connect to the target securely",
        else => "deploy failed",
    };
}

fn stepError(err: anyerror, failure: anyerror) anyerror {
    return switch (err) {
        error.Canceled, error.OutOfMemory => err,
        else => failure,
    };
}

fn requestTarget(req: requests.Request) !targets.Target {
    if (req.target != .object) return error.InvalidDeployTarget;
    const target = req.target.object;
    const kind = try targetText(target, "kind");
    return .{
        .id = try targetText(target, "id"),
        .kind = std.meta.stringToEnum(@FieldType(targets.Target, "kind"), kind) orelse return error.InvalidDeployTarget,
        .name = try targetText(target, "name"),
        .address = try targetText(target, "address"),
        .user = if (target.contains("user")) try targetText(target, "user") else null,
        .port = if (target.get("port")) |value| switch (value) {
            .integer => |port| if (port > 0 and port <= 65535) @intCast(port) else return error.InvalidDeployTarget,
            else => return error.InvalidDeployTarget,
        } else null,
    };
}

fn targetText(target: std.json.ObjectMap, field: []const u8) ![]const u8 {
    return switch (target.get(field) orelse return error.InvalidDeployTarget) {
        .string => |text| text,
        else => error.InvalidDeployTarget,
    };
}

pub fn execute(
    arena: Allocator,
    ctx: *agents.Ctx,
    app: *App,
    own_origin: []const u8,
    instance_id: *const [ids.uuid_len]u8,
    req: requests.Request,
    staged_path: []const u8,
) !Result {
    const admission = try ctx.admitWork();
    defer ctx.releaseWork(admission) catch unreachable;
    return executeAdmitted(arena, ctx, admission, app, own_origin, instance_id, req, staged_path);
}

pub fn executeAdmitted(
    arena: Allocator,
    ctx: *agents.Ctx,
    admission: *const agents.Work,
    app: *App,
    own_origin: []const u8,
    instance_id: *const [ids.uuid_len]u8,
    req: requests.Request,
    staged_path: []const u8,
) !Result {
    try ctx.borrowWork(admission);
    defer ctx.returnWork(admission) catch unreachable;
    const target = try requestTarget(req);
    if (req.port < 1 or req.port > 65535) return error.InvalidDeployTarget;
    const port: u16 = @intCast(req.port);
    const connection = Transport.initAdmitted(arena, ctx, admission, target) catch |err| return stepError(err, error.DeployTransportFailed);
    const loopback = plan.isLoopback(target.address);
    const token = if (loopback) try sessions.newToken(ctx.io) else null;
    const invite: ?[]const u8 = if (token) |*bytes| bytes else null;
    try install(arena, connection, staged_path, port, invite);

    const origin = try plan.localOrigin(arena, port);
    const deployed_id = try waitHealthy(arena, ctx.io, connection, origin, loopback);
    if (invite) |bytes| {
        if (std.mem.eql(u8, deployed_id, instance_id)) return error.PairingFailed;
        const own_url = federation_transport.origin(arena, own_origin) catch |err| return stepError(err, error.PairingFailed);
        const peer_url = federation_transport.origin(arena, origin) catch |err| return stepError(err, error.PairingFailed);
        const own = identity.loadFromStore(&ctx.keys, arena, instance_id) catch |err| return stepError(err, error.PairingFailed);
        const outcome = pairing.pairWith(arena, app, own, own_url, peer_url, bytes, deployed_id) catch |err|
            return stepError(err, error.PairingFailed);
        return switch (outcome) {
            .paired => |peer| .{ .instanceId = peer.instanceId, .paired = true, .next = next, .url = origin },
            else => error.PairingFailed,
        };
    }
    return .{
        .instanceId = deployed_id,
        .paired = false,
        .next = next ++ "; pair it from Federation once it has an https origin",
    };
}

fn install(arena: Allocator, connection: anytype, staged_path: []const u8, port: u16, invite: ?[]const u8) !void {
    const name = connection.run(&.{ "uname", "-s" }) catch |err| return stepError(err, error.DetectOsFailed);
    if (name.code != 0) return error.DetectOsFailed;
    const os_name = parity.jsTrim(name.stdout);
    const os: plan.Os = if (std.mem.eql(u8, os_name, "Linux")) .linux else if (std.mem.eql(u8, os_name, "Darwin")) .darwin else return error.UnsupportedTargetOs;

    const login = connection.run(&.{ "printenv", "HOME" }) catch |err| return stepError(err, error.ReadLoginFailed);
    if (login.code != 0) return error.ReadLoginFailed;
    const layout = try plan.Layout.init(arena, parity.jsTrim(login.stdout), os);
    const unit = try layout.unitText(arena, os, port);
    const commands = try layout.startCommands(arena, os);
    connection.putFile(layout.binary, staged_path, 0o755) catch |err| return stepError(err, error.CopyBinaryFailed);
    if (os == .darwin) {
        const keep = try std.mem.concat(arena, u8, &.{ layout.log_dir, "/.keep" });
        connection.put(keep, "", 0o644) catch |err| return stepError(err, error.WriteLogDirectoryFailed);
    }
    connection.put(layout.unit, unit, 0o644) catch |err| return stepError(err, error.WriteUnitFailed);
    if (invite) |token| connection.put(layout.invite, token, 0o600) catch |err| return stepError(err, error.WriteInviteFailed);
    for (commands) |argv| {
        const result = connection.run(argv) catch |err| return stepError(err, error.StartServiceFailed);
        if (result.code != 0) return error.StartServiceFailed;
    }
}

fn waitHealthy(arena: Allocator, io: Io, connection: Transport, origin: []const u8, loopback: bool) ![]const u8 {
    const deadline = Io.Timeout.toDeadline(.{ .duration = .{ .raw = health_timeout, .clock = .awake } }, io).deadline;
    const url = try std.mem.concat(arena, u8, &.{ origin, "/api/health" });
    while (true) {
        const remaining = deadline.durationFromNow(io).raw.nanoseconds;
        if (remaining <= 0) return error.HealthTimeout;
        const timeout: Io.Duration = .{ .nanoseconds = @min(remaining, probe_timeout.nanoseconds) };
        if (try probeHealth(arena, io, connection, url, loopback, timeout)) |peer_id| {
            if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.HealthTimeout;
            return peer_id;
        }
        const pause = @min(deadline.durationFromNow(io).raw.nanoseconds, poll_interval.nanoseconds);
        if (pause > 0) try io.sleep(.{ .nanoseconds = pause }, .awake);
    }
}

fn probeHealth(arena: Allocator, io: Io, connection: Transport, url: []const u8, loopback: bool, timeout: Io.Duration) !?[]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const probe_arena = scratch.allocator();
    const body = if (loopback)
        localHealth(probe_arena, io, url, timeout)
    else blk: {
        var probe_connection = connection;
        probe_connection.arena = probe_arena;
        const reply = probe_connection.runBounded(&.{ "curl", "-fsS", "--max-time", "2", url }, timeout) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => return null,
        };
        if (reply.code != 0) return null;
        break :blk reply.stdout;
    };
    const bytes = body catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return null,
    };
    const peer_id = (try healthPeer(probe_arena, bytes)) orelse return null;
    return try arena.dupe(u8, peer_id);
}

fn healthPeer(arena: Allocator, bytes: []const u8) !?[]const u8 {
    const Health = struct { ok: bool, instanceId: json.Str };
    const health = std.json.parseFromSliceLeaky(Health, arena, bytes, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return if (health.ok and health.instanceId.text.len > 0) health.instanceId.text else null;
}

const ProbeEvent = union(enum) {
    deadline: Io.Cancelable!void,
    reply: anyerror![]const u8,
};

fn localHealth(arena: Allocator, io: Io, url: []const u8, timeout: Io.Duration) ![]const u8 {
    var events: [2]ProbeEvent = undefined;
    var select: Io.Select(ProbeEvent) = .init(io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.deadline, Io.sleep, .{ io, timeout, .awake });
    try select.concurrent(.reply, readLocalHealth, .{ arena, io, url });
    return switch (try select.await()) {
        .deadline => |result| blk: {
            try result;
            break :blk error.Timeout;
        },
        .reply => |result| result,
    };
}

fn readLocalHealth(arena: Allocator, io: Io, url: []const u8) ![]const u8 {
    const uri = try std.Uri.parse(url);
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const connection = try client.connectTcp(.{ .bytes = "127.0.0.1" }, uri.port orelse 80, .plain);
    var request = try client.request(.GET, uri, .{
        .connection = connection,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
    });
    defer request.deinit();
    try request.sendBodiless();
    var response = try request.receiveHead(&.{});
    if (response.head.status.class() != .success or response.head.content_encoding != .identity)
        return error.InvalidHealthResponse;
    var buffer: [256]u8 = undefined;
    return response.reader(&buffer).allocRemaining(arena, .limited(16 * 1024));
}

test "deploy executor installs the pinned artifact and omits the invite for a remote target" {
    const Fake = struct {
        events: usize = 0,

        fn run(self: *@This(), argv: []const []const u8) !struct { code: u8, stdout: []const u8 } {
            defer self.events += 1;
            const literal: []const []const u8 = switch (self.events) {
                0 => &.{ "uname", "-s" },
                1 => &.{ "printenv", "HOME" },
                5 => &.{ "launchctl", "load", "-w", "/Users/test/Library/LaunchAgents/dev.harness.instance.plist" },
                else => return error.UnexpectedCommand,
            };
            try std.testing.expectEqual(literal.len, argv.len);
            for (literal, argv) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
            return .{ .code = 0, .stdout = switch (self.events) {
                0 => "Darwin\n",
                1 => "/Users/test\n",
                else => "",
            } };
        }

        fn putFile(self: *@This(), path: []const u8, source: []const u8, mode: u16) !void {
            try std.testing.expectEqual(@as(usize, 2), self.events);
            try std.testing.expectEqualStrings("/private/staging/approved", source);
            try std.testing.expectEqualStrings("/Users/test/.harness/bin/harness", path);
            try std.testing.expectEqual(@as(u16, 0o755), mode);
            self.events += 1;
        }

        fn put(self: *@This(), path: []const u8, content: []const u8, mode: u16) !void {
            try std.testing.expectEqual(@as(u16, 0o644), mode);
            switch (self.events) {
                3 => {
                    try std.testing.expectEqualStrings("/Users/test/.harness/logs/.keep", path);
                    try std.testing.expectEqualStrings("", content);
                },
                4 => {
                    try std.testing.expectEqualStrings("/Users/test/Library/LaunchAgents/dev.harness.instance.plist", path);
                    try std.testing.expect(std.mem.find(u8, content, "/Users/test/.harness/bin/harness") != null);
                    try std.testing.expect(std.mem.find(u8, content, "<string>127.0.0.1</string>") != null);
                },
                else => return error.UnexpectedUpload,
            }
            self.events += 1;
        }
    };
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    var fake: Fake = .{};
    try install(storage.allocator(), &fake, "/private/staging/approved", 8123, null);
    try std.testing.expectEqual(@as(usize, 6), fake.events);
}

test "deploy executor rejects malformed health bodies" {
    var storage: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    for ([_][]const u8{
        "",
        "{\"ok\":false,\"instanceId\":\"id\"}",
        "{\"ok\":true,\"instanceId\":\"\"}",
        "{\"ok\":true,\"instanceId\":[65]}",
        "{\"ok\":\"true\",\"instanceId\":\"id\"}",
    }) |bad| try std.testing.expectEqual(null, try healthPeer(arena, bad));
    try std.testing.expectEqualStrings("id", (try healthPeer(arena, "{\"ok\":true,\"instanceId\":\"id\",\"version\":\"0.1.0\"}")).?);
}
