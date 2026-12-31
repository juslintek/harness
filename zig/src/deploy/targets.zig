const std = @import("std");
const ssh_config = @import("ssh_config.zig");
const agents = @import("../agents/routes.zig");
const headers = @import("../http/headers.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const routes = @import("../http/routes.zig");
const raw_process = @import("../runtimes/raw_process.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Dir = std.Io.Dir;
const Kind = enum { ssh, tailscale, docker };
const Provider = enum { tailscale, docker };
const probe_timeout_ms = 5000;

fn homeDirectory(arena: Allocator, ctx: *const agents.Ctx) !?[]const u8 {
    if (ctx.env.get("HOME")) |home| {
        if (std.fs.path.isAbsolute(home)) return home;
        const cwd = try std.process.currentPathAlloc(ctx.io, arena);
        return try std.fs.path.join(arena, &.{ cwd, home });
    }
    var record: std.c.passwd = undefined;
    var buffer: [16 * 1024]u8 = undefined;
    var found: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(std.c.geteuid(), &record, &buffer, buffer.len, &found) != 0) return null;
    const directory = (found orelse return null).dir orelse return null;
    return try arena.dupe(u8, std.mem.span(directory));
}

pub const Target = struct {
    id: []const u8,
    kind: Kind,
    name: []const u8,
    address: []const u8,
    user: ?[]const u8 = null,
    port: ?u16 = null,
    note: ?[]const u8 = null,

    pub fn jsonStringify(self: Target, writer: anytype) !void {
        try writer.beginObject();
        inline for (@typeInfo(Target).@"struct".field_names) |name| {
            const value = @field(self, name);
            if (@typeInfo(@TypeOf(value)) != .optional or value != null) {
                try writer.objectField(name);
                try writer.write(value);
            }
        }
        try writer.endObject();
    }
};

fn target(arena: Allocator, kind: Kind, id: []const u8, name: []const u8, address: []const u8) !Target {
    return .{
        .id = try std.fmt.allocPrint(arena, "{s}:{s}", .{ @tagName(kind), id }),
        .kind = kind,
        .name = name,
        .address = address,
    };
}

fn executable(arena: Allocator, ctx: *const agents.Ctx, name: []const u8) !?[]const u8 {
    var dirs = std.mem.splitScalar(u8, ctx.env.get("PATH") orelse return null, ':');
    var cwd: ?[]const u8 = null;
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir) and cwd == null) cwd = try std.process.currentPathAlloc(ctx.io, arena);
        const path = if (std.fs.path.isAbsolute(dir))
            try std.fs.path.join(arena, &.{ dir, name })
        else
            try std.fs.path.join(arena, &.{ cwd.?, dir, name });
        const stat = Dir.cwd().statFile(ctx.io, path, .{}) catch continue;
        if (stat.kind != .file) continue;
        Dir.accessAbsolute(ctx.io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return null;
}

const Probe = struct {
    arena: std.heap.ArenaAllocator,
    output: anyerror![]const u8 = "",

    fn run(self: *Probe, ctx: *agents.Ctx, provider: Provider) void {
        self.output = readOutput(self.arena.allocator(), ctx, provider, false);
    }

    fn readOutput(arena: Allocator, ctx: *agents.Ctx, provider: Provider, required: bool) ![]const u8 {
        const gate = &ctx.deploy_probes[@backingInt(provider)];
        const started = std.Io.Clock.awake.now(ctx.io);
        while (!gate.mutex.tryLock()) {
            if (!required) return "";
            if (started.durationTo(std.Io.Clock.awake.now(ctx.io)).toMilliseconds() >= probe_timeout_ms)
                return error.TargetDiscoveryUnavailable;
            try ctx.io.sleep(.fromMilliseconds(20), .awake);
        }
        defer gate.mutex.unlock(ctx.io);
        if (!gate.clear()) return if (required) error.TargetDiscoveryUnavailable else "";
        const args: []const []const u8 = switch (provider) {
            .tailscale => &.{ "status", "--json" },
            .docker => &.{ "context", "ls", "--format", "json" },
        };
        const name = @tagName(provider);
        const path = (try executable(arena, ctx, name)) orelse return "";
        const quiet = [_][]const u8{ "/bin/sh", "-c", "exec \"$@\" 2>/dev/null", "deploy-target-discovery", path };
        const argv = try arena.alloc([]const u8, quiet.len + args.len);
        @memcpy(argv[0..quiet.len], &quiet);
        @memcpy(argv[quiet.len..], args);
        const result = raw_process.run(ctx.gpa, ctx.io, .{
            .argv = argv,
            .cwd = ".",
            .env = ctx.env,
            .stdout_limit = 1024 * 1024,
            .stderr_limit = 0,
            .timeout = .{ .raw = .fromMilliseconds(probe_timeout_ms), .clock = .awake },
        });
        switch (result) {
            .completed => |out| {
                defer ctx.gpa.free(out.stdout);
                defer ctx.gpa.free(out.stderr);
                return if (out.term == .exited and out.term.exited == 0) try arena.dupe(u8, out.stdout) else "";
            },
            .failed => |failure| {
                gate.pending = failure;
                if (!gate.clear())
                    std.log.err("{s} discovery process cleanup could not be confirmed", .{name});
                if (!required) return "";
                return switch (failure.cause) {
                    error.Canceled, error.OutOfMemory => failure.cause,
                    else => error.TargetDiscoveryUnavailable,
                };
            },
        }
    }
};

fn parse(arena: Allocator, bytes: []const u8) !?std.json.ObjectMap {
    if (bytes.len == 0) return null;
    const normalized = try parity.normalizeJsonSurrogates(arena, bytes);
    const value = std.json.parseFromSliceLeaky(Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return if (value == .object) value.object else null;
}

fn string(object: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    const value = object.get(field) orelse return "";
    return if (value == .string) value.string else null;
}

fn propertyOrder(keys: []const []const u8, lhs: usize, rhs: usize) bool {
    const left = propertyIndex(keys[lhs]);
    const right = propertyIndex(keys[rhs]);
    return if (left == right) lhs < rhs else left < right;
}

fn propertyIndex(key: []const u8) u32 {
    const none = std.math.maxInt(u32);
    if (key.len == 0 or (key.len > 1 and key[0] == '0')) return none;
    for (key) |c| if (!std.ascii.isDigit(c)) return none;
    return std.fmt.parseInt(u32, key, 10) catch none;
}

fn appendTailscale(arena: Allocator, output: []const u8, targets: *std.ArrayList(Target)) !void {
    const status = (try parse(arena, output)) orelse return;
    const peers = status.get("Peer") orelse return;
    if (peers != .object) return;
    const keys = peers.object.keys();
    const order = try arena.alloc(usize, keys.len);
    for (order, 0..) |*index, i| index.* = i;
    std.mem.sortUnstable(usize, order, keys, propertyOrder);
    for (order) |index| {
        const raw = peers.object.values()[index];
        if (raw != .object) continue;
        const hostname = string(raw.object, "HostName") orelse continue;
        const dns = string(raw.object, "DNSName") orelse continue;
        const os = string(raw.object, "OS") orelse continue;
        const online = raw.object.get("Online") orelse Value{ .bool = false };
        if (online != .bool) continue;
        const address = if (std.mem.endsWith(u8, dns, ".")) dns[0 .. dns.len - 1] else dns;
        if (address.len == 0) continue;
        const first = address[0 .. std.mem.indexOfScalar(u8, address, '.') orelse address.len];
        const name = if (hostname.len != 0) hostname else if (first.len != 0) first else address;
        var item = try target(arena, .tailscale, address, name, address);
        item.note = try std.fmt.allocPrint(arena, "{s}, {s}", .{
            if (os.len == 0) "unknown os" else os,
            if (online.bool) "online" else "offline",
        });
        try targets.append(arena, item);
    }
}

fn appendDocker(arena: Allocator, output: []const u8, targets: *std.ArrayList(Target)) !void {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const record = (try parse(arena, line)) orelse continue;
        const name = string(record, "Name") orelse continue;
        const address = string(record, "DockerEndpoint") orelse continue;
        const description = string(record, "Description") orelse continue;
        if (name.len == 0 or address.len == 0 or std.mem.startsWith(u8, address, "unix:")) continue;
        var item = try target(arena, .docker, name, name, address);
        item.note = if (description.len > 0) description else null;
        try targets.append(arena, item);
    }
}

fn appendSsh(arena: Allocator, ctx: *agents.Ctx, result: *std.ArrayList(Target)) !void {
    const home = (try homeDirectory(arena, ctx)) orelse return;
    for (try ssh_config.discover(arena, ctx.io, home)) |host| {
        var item = try target(arena, .ssh, host.name, host.name, host.address);
        item.user = host.user;
        item.port = host.port;
        if (host.identity_file) |path| item.note = try std.fmt.allocPrint(arena, "key: {s}", .{path});
        try result.append(arena, item);
    }
}

pub fn find(arena: Allocator, ctx: *agents.Ctx, id: []const u8) !?Target {
    try ctx.beginWork();
    defer ctx.endWork();
    const separator = std.mem.findScalar(u8, id, ':') orelse return null;
    const kind = std.meta.stringToEnum(Kind, id[0..separator]) orelse return null;
    var found: std.ArrayList(Target) = .empty;
    switch (kind) {
        .ssh => try appendSsh(arena, ctx, &found),
        .tailscale => try appendTailscale(arena, try Probe.readOutput(arena, ctx, .tailscale, true), &found),
        .docker => try appendDocker(arena, try Probe.readOutput(arena, ctx, .docker, true), &found),
    }
    for (found.items) |item| if (std.mem.eql(u8, id, item.id)) return item;
    return null;
}

fn discover(arena: Allocator, ctx: *agents.Ctx) ![]Target {
    try ctx.beginWork();
    defer ctx.endWork();
    var tailscale: Probe = .{ .arena = .init(ctx.gpa) };
    defer tailscale.arena.deinit();
    var docker: Probe = .{ .arena = .init(ctx.gpa) };
    defer docker.arena.deinit();
    var group: std.Io.Group = .init;
    defer group.cancel(ctx.io);
    group.concurrent(ctx.io, Probe.run, .{ &tailscale, ctx, Provider.tailscale }) catch tailscale.run(ctx, .tailscale);
    group.concurrent(ctx.io, Probe.run, .{ &docker, ctx, Provider.docker }) catch docker.run(ctx, .docker);
    var targets: std.ArrayList(Target) = .empty;
    try appendSsh(arena, ctx, &targets);
    try group.await(ctx.io);
    try appendTailscale(arena, try tailscale.output, &targets);
    try appendDocker(arena, try docker.output, &targets);
    return targets.items;
}

pub fn list(call: *routes.Call) !void {
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    try headers.sendJson(call.res, try discover(call.res.arena, ctx));
}

test "deploy discovery keeps an unconfirmed cleanup until a later request can prove it" {
    var probe: agents.DeployProbe = .{ .pending = .{
        .cause = error.Timeout,
        .cleanup_error = error.GroupSurvivedKill,
    } };
    try std.testing.expect(!probe.clear());
    try std.testing.expectEqual(error.GroupSurvivedKill, probe.pending.?.cleanup_error.?);
    probe.pending = .{ .cause = error.Timeout };
    try std.testing.expect(probe.clear());
    try std.testing.expect(probe.pending == null);
}
