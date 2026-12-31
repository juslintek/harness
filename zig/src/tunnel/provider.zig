const std = @import("std");
const raw_process = @import("../runtimes/raw_process.zig");
const logs = @import("../logs/api.zig");
const Provider = @import("config.zig").Provider;
const OwnedCleanup = @import("../agents/runner.zig").LogoutCleanup;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Command = struct {
    argv: [6][]const u8 = undefined,
    len: usize,

    fn from(args: []const []const u8) Command {
        var result: Command = .{ .len = args.len };
        @memcpy(result.argv[0..args.len], args);
        return result;
    }

    pub fn render(command: Command, arena: Allocator) ![]const u8 {
        return std.mem.join(arena, " ", command.argv[0..command.len]);
    }
};

pub const Result = union(enum) {
    ok: ?[]const u8,
    failed: struct { status: u16, message: []const u8 },

    pub fn fail(status: u16, message: []const u8) Result {
        return .{ .failed = .{ .status = status, .message = message } };
    }
};

pub fn start(arena: Allocator, provider: Provider, port: u16) !Command {
    if (provider == .cloudflare)
        return .from(&.{ "cloudflared", "tunnel", "--url", try target(arena, port) });
    return .from(&.{ "tailscale", verb(provider), "--bg", try std.fmt.allocPrint(arena, "{d}", .{port}) });
}

pub fn stop(arena: Allocator, provider: Provider, port: u16) !?Command {
    if (provider == .cloudflare) return null;
    return .from(&.{ "tailscale", verb(provider), "--bg", try std.fmt.allocPrint(arena, "{d}", .{port}), "off" });
}

fn verb(provider: Provider) []const u8 {
    return switch (provider) {
        .@"tailscale-serve" => "serve",
        .@"tailscale-funnel" => "funnel",
        .cloudflare => unreachable,
    };
}

fn target(arena: Allocator, port: u16) ![]const u8 {
    return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port});
}

pub fn executable(io: Io, arena: Allocator, env: ?*const std.process.Environ.Map, name: []const u8) !?[]const u8 {
    const path = (env orelse return null).get("PATH") orelse return null;
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const candidate = try std.fs.path.join(arena, &.{ dir, name });
        const resolved = Io.Dir.cwd().realPathFileAlloc(io, candidate, arena) catch continue;
        const stat = Io.Dir.cwd().statFile(io, resolved, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file) continue;
        Io.Dir.accessAbsolute(io, resolved, .{ .execute = true, .follow_symlinks = false }) catch continue;
        return resolved;
    }
    return null;
}

pub const Mapping = enum { absent, exact, foreign, unreadable };

pub const Detected = struct {
    tailscale: struct { installed: bool = false, dnsName: ?[]const u8 = null } = .{},
    cloudflared: struct { installed: bool = false } = .{},
};

pub const Runner = struct {
    gpa: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    home: []const u8,

    pub fn detect(runner: Runner, arena: Allocator, pending: *OwnedCleanup) !Detected {
        const tailscale = try executable(runner.io, arena, runner.env, "tailscale");
        const cloudflared = try executable(runner.io, arena, runner.env, "cloudflared");
        const dns = if (tailscale != null) try runner.dnsName(arena, pending) else null;
        return .{
            .tailscale = .{ .installed = tailscale != null, .dnsName = dns },
            .cloudflared = .{ .installed = cloudflared != null },
        };
    }

    fn bounded(runner: Runner, arena: Allocator, command: Command, timeout_ms: i64, pending: *OwnedCleanup) !?std.process.RunResult {
        _ = pending.retry() catch return error.CommandCleanupPending;
        const env = runner.env orelse return null;
        var argv = command.argv;
        argv[0] = (try executable(runner.io, arena, env, argv[0])) orelse return null;
        const result = raw_process.run(runner.gpa, runner.io, .{
            .argv = argv[0..command.len],
            .env = env,
            .cwd = runner.home,
            .stdout_limit = 64 * 1024,
            .stderr_limit = 4096,
            .timeout = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake },
        });
        return switch (result) {
            .completed => |out| out,
            .failed => |failure| result: {
                if (failure.survivor != null or failure.cleanup_error != null) {
                    pending.failure = failure;
                    return error.CommandCleanupPending;
                }
                break :result null;
            },
        };
    }

    fn freeResult(runner: Runner, result: std.process.RunResult) void {
        runner.gpa.free(result.stdout);
        runner.gpa.free(result.stderr);
    }

    pub fn dnsName(runner: Runner, arena: Allocator, pending: *OwnedCleanup) !?[]const u8 {
        const result = (try runner.bounded(arena, .from(&.{ "tailscale", "status", "--json" }), 5000, pending)) orelse return null;
        defer runner.freeResult(result);
        if (result.term != .exited or result.term.exited != 0) return null;
        const status = std.json.parseFromSliceLeaky(struct { Self: struct { DNSName: @import("../json.zig").Str } }, arena, result.stdout, @import("../json.zig").parse_options) catch return null;
        const dns = status.Self.DNSName.text;
        if (dns.len == 0) return null;
        const name = if (dns[dns.len - 1] == '.') dns[0 .. dns.len - 1] else dns;
        return if (name.len == 0) null else try arena.dupe(u8, name);
    }

    pub fn execute(runner: Runner, arena: Allocator, command: Command, pending: *OwnedCleanup) !Result {
        const bin = command.argv[0];
        const result = (try runner.bounded(arena, command, 10_000, pending)) orelse
            return .fail(502, try std.fmt.allocPrint(arena, "{s} could not be run", .{bin}));
        defer runner.freeResult(result);
        if (result.term != .exited)
            return .fail(502, try std.fmt.allocPrint(arena, "{s} could not be run", .{bin}));
        if (result.term.exited == 0) return .{ .ok = null };
        const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
        const clean = try logs.redactSecrets(arena, stderr);
        return .fail(502, try std.fmt.allocPrint(arena, "{s} exited {d}: {s}", .{
            bin, result.term.exited, clean[0..@min(clean.len, 300)],
        }));
    }

    pub fn mapping(runner: Runner, arena: Allocator, kind: Provider, host: []const u8, port: u16, pending: *OwnedCleanup) !Mapping {
        const result = runner.bounded(arena, .from(&.{ "tailscale", verb(kind), "status", "--json" }), 5000, pending) catch |err| switch (err) {
            error.CommandCleanupPending => return .unreadable,
            else => return err,
        } orelse return .unreadable;
        defer runner.freeResult(result);
        if (result.term != .exited or result.term.exited != 0) return .unreadable;
        const listener = try std.fmt.allocPrint(arena, "{s}:443", .{host});
        return mappingState(arena, result.stdout, listener, try target(arena, port), kind.isPublic());
    }
};

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn member(value: std.json.Value, name: []const u8) std.json.Value {
    return field(value, name) orelse .null;
}

fn isTrue(value: std.json.Value) bool {
    return value == .bool and value.bool;
}

fn mappingState(arena: Allocator, bytes: []const u8, listener: []const u8, wanted: []const u8, public: bool) Mapping {
    const status = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, @import("../json.zig").parse_options) catch return .unreadable;
    if (status == .null) return .absent;
    if (status != .object) return .unreadable;
    for (status.object.keys()) |key| {
        if (!std.mem.eql(u8, key, "TCP") and !std.mem.eql(u8, key, "Web") and
            !std.mem.eql(u8, key, "AllowFunnel") and !std.mem.eql(u8, key, "Foreground") and
            !std.mem.eql(u8, key, "Services")) return .unreadable;
        if (member(status, key) != .object) return .unreadable;
    }
    for ([_][]const u8{ "Foreground", "Services" }) |key| {
        if (field(status, key)) |mappings| if (mappings.object.count() != 0) return .foreign;
    }
    const allow = member(status, "AllowFunnel");
    var funnel_443 = false;
    if (allow == .object) {
        var entries = allow.object.iterator();
        while (entries.next()) |entry| {
            const enabled = entry.value_ptr.*;
            if (enabled != .bool) return .unreadable;
            if (!enabled.bool or !std.mem.endsWith(u8, entry.key_ptr.*, ":443")) continue;
            if (!std.ascii.eqlIgnoreCase(entry.key_ptr.*, listener)) return .foreign;
            funnel_443 = true;
        }
    }
    const tcp = member(status, "TCP");
    if (tcp == .object) for (tcp.object.values()) |config| {
        if (config != .object) return .unreadable;
        if (field(config, "HTTPS")) |https| if (https != .bool) return .unreadable;
    };
    const handler_443 = field(tcp, "443");
    const web = member(status, "Web");
    var owned = false;
    if (web == .object) {
        var entries = web.object.iterator();
        while (entries.next()) |entry| {
            const handlers = member(entry.value_ptr.*, "Handlers");
            if (handlers != .object) return .unreadable;
            for (handlers.object.values()) |handler| {
                if (handler != .object) return .unreadable;
                if (field(handler, "Proxy")) |proxy| if (proxy != .string) return .unreadable;
            }
            const address = entry.key_ptr.*;
            if (!std.mem.endsWith(u8, address, ":443")) continue;
            if (owned or !std.ascii.eqlIgnoreCase(address, listener) or handlers.object.count() != 1)
                return .foreign;
            const root = member(handlers, "/");
            if (root != .object or root.object.count() != 1) return .foreign;
            const proxy = member(root, "Proxy");
            if (proxy != .string or !std.mem.eql(u8, proxy.string, wanted)) return .foreign;
            owned = true;
        }
    }
    if (!owned) return if (handler_443 != null or funnel_443) .foreign else .absent;
    const config = handler_443 orelse return .foreign;
    if (!isTrue(member(config, "HTTPS")) or funnel_443 != public) return .foreign;
    if (config.object.count() != 1) return .foreign;
    return .exact;
}

test "tunnel mapping verifies the configured listener, mode and exact loopback target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const status =
        \\{"TCP":{"443":{"HTTPS":true}},"AllowFunnel":{"example:443":true},"Web":{"example:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4100"}}}}}
    ;
    const expect = std.testing.expectEqual;
    try expect(Mapping.exact, mappingState(a, status, "example:443", "http://127.0.0.1:4100", true));
    try expect(Mapping.foreign, mappingState(a, status, "other:443", "http://127.0.0.1:4100", true));
    try expect(Mapping.foreign, mappingState(a, status, "example:443", "http://127.0.0.1:4101", true));
    try expect(Mapping.foreign, mappingState(a, status, "example:443", "http://127.0.0.1:4100", false));
    try expect(Mapping.absent, mappingState(a, "null", "example:443", "http://127.0.0.1:4100", true));
    try expect(Mapping.absent, mappingState(a, "{}", "example:443", "http://127.0.0.1:4100", true));
    try expect(Mapping.unreadable, mappingState(a, "[]", "example:443", "http://127.0.0.1:4100", true));
}
