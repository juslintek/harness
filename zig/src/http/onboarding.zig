const std = @import("std");
const Call = @import("routes.zig").Call;
const headers = @import("headers.zig");
const health_body = @import("../health.zig");
const config = @import("../tunnel/config.zig");

const Setup = struct { users: bool, cloudflare: bool, providers: i64 };

fn readSetup(_: void, state: *@import("../app.zig").State) !Setup {
    const db: @import("../db/sqlite.zig").Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const stmt = try db.prepare(
        "SELECT EXISTS(SELECT 1 FROM users), EXISTS(SELECT 1 FROM cloudflare_access_config WHERE id=1 AND enabled=1), (SELECT count(*) FROM oidc_providers WHERE enabled=1)",
    );
    defer stmt.finalize();
    if (!try stmt.step()) return error.CorruptRow;
    return .{ .users = stmt.int(0) == 1, .cloudflare = stmt.int(1) == 1, .providers = stmt.int(2) };
}

pub fn status(call: *Call) anyerror!void {
    const services = call.services;
    const setup = try services.app.withLock({}, readSetup);
    const saved = try config.read(services.app.io, call.res.arena, services.home);
    var buffer: [config.origin_capacity]u8 = undefined;
    const active = if (services.tunnel) |tunnel| tunnel.originInto(&buffer) else null;
    const platform = switch (@import("builtin").os.tag) {
        .macos => "darwin",
        .windows => "win32",
        else => @tagName(@import("builtin").os.tag),
    };
    try headers.sendJson(call.res, .{
        .initialized = setup.users,
        .hasUsers = setup.users,
        .instanceId = services.health.instance_id[0..],
        .version = health_body.version,
        .platform = platform,
        .origin = call.origin,
        .tunnel = .{
            .running = if (services.tunnel) |tunnel| tunnel.status().running else null,
            .origin = active orelse if (saved) |entry| entry.origin else null,
        },
        .cloudflareAccessEnabled = setup.cloudflare,
        .oidcProviderCount = setup.providers,
    });
}

pub fn guides(call: *Call) anyerror!void {
    const list = try std.json.parseFromSliceLeaky(std.json.Value, call.res.arena, @embedFile("onboarding_guides_json"), .{});
    try headers.sendJson(call.res, .{ .origin = call.origin, .instanceId = call.services.health.instance_id[0..], .guides = list });
}

fn flag(body: std.json.ObjectMap, field: []const u8) !bool {
    const value = body.get(field) orelse return false;
    return if (value == .bool) value.bool else error.InvalidBody;
}

pub fn complete(call: *Call) anyerror!void {
    const actor = call.actor orelse return error.Unauthorized;
    if (!try @import("../auth/middleware.zig").requireStepUp(call.res, actor, @import("../ids.zig").nowMs(call.services.app.io))) return;
    const body = try headers.parseBody(std.json.Value, call.req);
    if (body != .object) return error.InvalidBody;
    const launch = try flag(body.object, "startTunnel");
    const confirm = try flag(body.object, "confirmPublic");
    const pair = try flag(body.object, "generateMobilePair");
    const hostname = if (body.object.get("tunnelHostname")) |host|
        if (host == .string and host.string.len <= 253) host.string else return error.InvalidBody
    else
        "";
    const tunnel = call.services.tunnel orelse return @import("routes.zig").notImplemented(call);
    const arena = call.res.arena;
    var buffer: [config.origin_capacity]u8 = undefined;
    var origin: ?[]const u8 = null;
    if (body.object.get("tunnelProvider")) |name| {
        if (name != .string) return error.InvalidBody;
        const provider = std.meta.stringToEnum(config.Provider, name.string) orelse return error.InvalidBody;
        const choice = config.Config{ .provider = provider, .origin = if (hostname.len == 0) null else try config.setupOrigin(arena, hostname) };
        switch (try tunnel.configure(arena, choice, launch, confirm)) {
            .failed => |failure| return headers.sendError(call.res, failure.status, failure.message),
            .ok => |value| origin = value.origin,
        }
    } else {
        const saved = try tunnel.readConfig(arena);
        origin = tunnel.originInto(&buffer) orelse if (saved) |entry| entry.origin else null;
    }
    const selected = origin orelse call.origin;
    const state = .{ .running = tunnel.status().running, .origin = origin };
    if (pair) {
        const mobile = try @import("../auth/mobile_pair.zig").create(call, actor.user_id, selected);
        return headers.sendJson(call.res, .{ .ok = true, .origin = selected, .tunnel = state, .mobilePair = mobile });
    }
    try headers.sendJson(call.res, .{ .ok = true, .origin = selected, .tunnel = state });
}
