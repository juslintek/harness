const std = @import("std");
const Call = @import("../http/routes.zig").Call;
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const Db = @import("../db/sqlite.zig").Db;
const codes = @import("codes.zig");
const middleware = @import("middleware.zig");
const Allocator = std.mem.Allocator;

pub const Config = struct {
    enabled: bool,
    name: []const u8,
    teamDomain: []const u8,
    aud: []const u8,
    updatedAt: i64,
};

pub fn issuer(arena: Allocator, team_domain: []const u8) !?[]const u8 {
    const suffix = ".cloudflareaccess.com";
    const host = try std.ascii.allocLowerString(arena, team_domain);
    if (host.len <= suffix.len or !std.mem.endsWith(u8, host, suffix)) return null;
    const label = host[0 .. host.len - suffix.len];
    if (label[0] == '-' or label[label.len - 1] == '-') return null;
    for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return null;
    return try std.fmt.allocPrint(arena, "https://{s}", .{host});
}

pub fn trustedIssuer(call: *Call, domain: []const u8) !?[]const u8 {
    if (try issuer(call.res.arena, domain)) |url| return url;
    const agents = call.services.agents orelse return null;
    if (!std.mem.eql(u8, agents.env.get("HARNESS_TEST") orelse "", "1")) return null;
    inline for (.{ "http://127.0.0.1:", "http://localhost:" }) |prefix| {
        if (std.mem.startsWith(u8, domain, prefix)) {
            const port = domain[prefix.len..];
            if (port.len == 0) return null;
            for (port) |c| if (!std.ascii.isDigit(c)) return null;
            _ = std.fmt.parseInt(u16, port, 10) catch return null;
            return domain;
        }
    }
    return null;
}

fn load(db: Db, arena: Allocator) codes.Error!?Config {
    const row = try db.prepare("SELECT enabled, name, team_domain, aud, updated_at FROM cloudflare_access_config WHERE id = 1");
    defer row.finalize();
    if (!try row.step()) return null;
    return .{
        .enabled = row.int(0) == 1,
        .name = try row.textAlloc(arena, 1) orelse return error.CorruptRow,
        .teamDomain = try row.textAlloc(arena, 2) orelse return error.CorruptRow,
        .aud = try row.textAlloc(arena, 3) orelse return error.CorruptRow,
        .updatedAt = row.int(4),
    };
}

pub fn read(call: *Call) !?Config {
    return codes.run(call.services.app, call.res.arena, load);
}

pub fn status(call: *Call) !void {
    const cfg = try read(call);
    const enabled = if (cfg) |entry| entry.enabled else false;
    try headers.sendJson(call.res, .{
        .enabled = enabled,
        .name = if (cfg) |entry| entry.name else "Cloudflare Access",
        .teamDomain = if (enabled) cfg.?.teamDomain else null,
    });
}

fn save(db: Db, cfg: Config) !void {
    try codes.execute(db, "INSERT INTO cloudflare_access_config (id, enabled, name, team_domain, aud, updated_at) VALUES (1, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET enabled=excluded.enabled, name=excluded.name, team_domain=excluded.team_domain, aud=excluded.aud, updated_at=excluded.updated_at", &.{
        .{ .int = @intFromBool(cfg.enabled) }, .{ .text = cfg.name }, .{ .text = cfg.teamDomain }, .{ .text = cfg.aud }, .{ .int = cfg.updatedAt },
    });
}

fn remove(db: Db, _: void) !bool {
    return try codes.touched(db, "DELETE FROM cloudflare_access_config WHERE id=1 RETURNING id", &.{}) == 1;
}

fn field(map: std.json.ObjectMap, name: []const u8, limit: usize) ![]const u8 {
    const raw = map.get(name) orelse return error.InvalidBody;
    if (raw != .string) return error.InvalidBody;
    const value = parity.jsTrim(raw.string);
    if (value.len == 0 or (parity.codePoints(value) catch return error.InvalidBody) > limit) return error.InvalidBody;
    return value;
}

pub fn admin(call: *Call) !void {
    const app = call.services.app;
    const actor = call.actor orelse return error.Unauthorized;
    const now = ids.nowMs(app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    switch (call.req.method) {
        .GET => return headers.sendJson(call.res, try read(call)),
        .DELETE => return headers.sendJson(call.res, .{ .ok = try codes.run(app, {}, remove) }),
        .PUT => {},
        else => return error.InvalidBody,
    }
    const body = try headers.parseBody(std.json.Value, call.req);
    if (body != .object) return error.InvalidBody;
    const map = body.object;
    const cfg: Config = .{
        .enabled = if (map.get("enabled")) |v| if (v == .bool) v.bool else return error.InvalidBody else true,
        .name = if (map.contains("name")) try field(map, "name", 80) else "Cloudflare Access",
        .teamDomain = try field(map, "teamDomain", 255),
        .aud = try field(map, "aud", 256),
        .updatedAt = now,
    };
    if (try trustedIssuer(call, cfg.teamDomain) == null) return error.InvalidBody;
    try codes.run(app, cfg, save);
    try headers.sendJson(call.res, cfg);
}
