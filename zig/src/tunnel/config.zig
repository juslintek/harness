const std = @import("std");
const json = @import("../json.zig");

pub const Provider = enum {
    @"tailscale-serve",
    @"tailscale-funnel",
    cloudflare,

    pub fn isPublic(provider: Provider) bool {
        return provider != .@"tailscale-serve";
    }
};

pub const Config = struct {
    provider: Provider,
    origin: ?[]const u8 = null,
};

pub const origin_capacity = 512;
const name = "tunnel.json";
const limit = 4096;

pub fn validHostname(host: []const u8) bool {
    if (host.len == 0 or host.len > 253 or std.mem.findScalar(u8, host, '.') == null) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or !std.ascii.isAlphanumeric(label[0]) or !std.ascii.isAlphanumeric(label[label.len - 1]))
            return false;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

pub fn setupOrigin(arena: std.mem.Allocator, hostname: []const u8) ![]const u8 {
    if (!validHostname(hostname)) return error.InvalidBody;
    const lowercase = try arena.alloc(u8, hostname.len);
    _ = std.ascii.lowerString(lowercase, hostname);
    return std.fmt.allocPrint(arena, "https://{s}", .{lowercase});
}

fn normalizeOrigin(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const uri = std.Uri.parse(value) catch return error.InvalidOrigin;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.InvalidOrigin;
    const raw = uri.host orelse return error.InvalidOrigin;
    var host_buffer: [254]u8 = undefined;
    const host = raw.toRaw(&host_buffer) catch return error.InvalidOrigin;
    if (host.len == 0 or host.len > 253) return error.InvalidOrigin;
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return error.InvalidOrigin;
    var lower_buffer: [253]u8 = undefined;
    const lower = std.ascii.lowerString(&lower_buffer, host);
    if (uri.port) |port| if (port != 443)
        return std.fmt.allocPrint(arena, "https://{s}:{d}", .{ lower, port });
    return std.fmt.allocPrint(arena, "https://{s}", .{lower});
}

fn parse(arena: std.mem.Allocator, bytes: []const u8) !Config {
    const object = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, json.parse_options);
    if (object != .object) return error.InvalidConfig;
    const provider = object.object.get("provider") orelse return error.InvalidConfig;
    if (provider != .string) return error.InvalidConfig;
    const origin = object.object.get("origin");
    if (origin != null and origin.? != .string) return error.InvalidConfig;
    return .{
        .provider = std.meta.stringToEnum(Provider, provider.string) orelse return error.InvalidConfig,
        .origin = if (origin) |entry| try normalizeOrigin(arena, entry.string) else null,
    };
}

pub fn read(io: std.Io, arena: std.mem.Allocator, home: []const u8) !?Config {
    const dir = std.Io.Dir.cwd().openDir(io, home, .{}) catch return null;
    defer dir.close(io);
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
    if (stat.kind != .file or stat.size > limit) return null;
    const file = dir.openFile(io, name, .{ .allow_directory = false, .follow_symlinks = false }) catch return null;
    defer file.close(io);
    var buffer: [1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const bytes = reader.interface.allocRemaining(arena, .limited(limit + 1)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return parse(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

pub fn write(io: std.Io, arena: std.mem.Allocator, home: []const u8, config: Config) !void {
    const bytes = try std.json.Stringify.valueAlloc(arena, config, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
    const dir = try std.Io.Dir.cwd().openDir(io, home, .{});
    defer dir.close(io);
    var atomic = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600), .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.writeStreamingAll(io, "\n");
    try atomic.file.sync(io);
    try atomic.replace(io);
}

test "tunnel config normalizes HTTPS and ignores malformed local files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);

    try t.expect((try read(t.io, a, home)) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "{\"provider\":\"cloudflare\",\"origin\":null}" });
    try t.expect((try read(t.io, a, home)) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "{\"provider\":\"cloudflare\",\"origin\":\"https://TUNNEL.example:443/a?b\"}" });
    try t.expectEqualStrings("https://tunnel.example", (try read(t.io, a, home)).?.origin.?);
    try write(t.io, a, home, .{ .provider = .cloudflare });
    try t.expect((try read(t.io, a, home)).?.origin == null);
    try t.expectEqual(@as(std.posix.mode_t, 0o600), (try tmp.dir.statFile(t.io, name, .{})).permissions.toMode() & 0o777);
}
