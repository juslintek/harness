const std = @import("std");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const Call = @import("../http/routes.zig").Call;
const config = @import("cloudflare_config.zig");
const codes = @import("codes.zig");
const token = @import("oidc_token.zig");
const transport = @import("oidc_transport.zig");

const Pin = struct {
    arena: std.mem.Allocator,
    team_domain: []const u8,
    audience: []const u8,
    issuer: []const u8,
    identity: token.Identity,
    now: i64,

    fn commit(db: sqlite.Db, args: Pin) !?[]const u8 {
        if (!try codes.exists(
            db,
            "SELECT 1 FROM cloudflare_access_config WHERE id = 1 AND enabled = 1 AND team_domain = ? AND aud = ?",
            &.{ .{ .text = args.team_domain }, .{ .text = args.audience } },
        )) return null;
        const user = (try codes.userByEmail(db, args.arena, args.identity.email)) orelse return null;
        const pin = [_]codes.Param{ .{ .text = user.id }, .{ .text = args.issuer }, .{ .text = args.identity.sub } };
        try codes.execute(db, "INSERT OR IGNORE INTO oidc_identities (user_id, issuer, sub, created_at) VALUES (?, ?, ?, ?)", &(pin ++ [_]codes.Param{.{ .int = args.now }}));
        if (!try codes.exists(db, "SELECT 1 FROM oidc_identities WHERE user_id = ? AND issuer = ? AND sub = ?", &pin)) return null;
        return user.id;
    }
};

pub fn resolve(call: *Call, assertion: []const u8) !?[]const u8 {
    if (assertion.len == 0) return null;
    const cfg = (try config.read(call)) orelse return null;
    if (!cfg.enabled) return null;
    const app = call.services.app;
    const arena = call.res.arena;
    const issuer = (try config.trustedIssuer(call, cfg.teamDomain)) orelse return null;
    const url = try std.fmt.allocPrint(arena, "{s}/cdn-cgi/access/certs", .{issuer});
    const endpoint = transport.endpoint(arena, url) catch return null;
    const keys = transport.request(struct { keys: []std.json.Value }, app.gpa, arena, app.io, endpoint, null) catch return null;
    const now = ids.nowMs(app.io);
    const identity = (try token.verifyCloudflare(arena, assertion, keys.keys, issuer, cfg.aud, now)) orelse return null;
    return codes.runTx(app, Pin{
        .arena = arena,
        .team_domain = cfg.teamDomain,
        .audience = cfg.aud,
        .issuer = issuer,
        .identity = identity,
        .now = now,
    }, Pin.commit);
}

test "Cloudflare Access pins only a known email under the still-enabled configuration" {
    var ctx = try @import("codes_test.zig").Ctx.init();
    defer ctx.deinit();
    const app = &ctx.fx.app;
    try ctx.sql("INSERT INTO cloudflare_access_config (id, enabled, team_domain, aud, updated_at) VALUES (1,1,'team.cloudflareaccess.com','app',1)");
    var pin: Pin = .{
        .arena = ctx.alloc(),
        .team_domain = "team.cloudflareaccess.com",
        .audience = "app",
        .issuer = "https://team.cloudflareaccess.com",
        .identity = .{ .email = "Alice@example.com", .sub = "first" },
        .now = 1,
    };
    try std.testing.expectEqual(null, try codes.runTx(app, pin, Pin.commit));
    const alice = try ctx.user("alice@example.com", false);
    try std.testing.expectEqualStrings(alice, (try codes.runTx(app, pin, Pin.commit)).?);
    try std.testing.expectEqualStrings(alice, (try codes.runTx(app, pin, Pin.commit)).?);
    pin.identity.sub = "second";
    try std.testing.expectEqual(null, try codes.runTx(app, pin, Pin.commit));
    _ = try ctx.user("bob@example.com", false);
    pin.identity = .{ .email = "bob@example.com", .sub = "first" };
    try std.testing.expectEqual(null, try codes.runTx(app, pin, Pin.commit));
    pin.identity.sub = "second";
    try ctx.sql("UPDATE cloudflare_access_config SET aud = 'changed'");
    try std.testing.expectEqual(null, try codes.runTx(app, pin, Pin.commit));
    try ctx.sql("UPDATE cloudflare_access_config SET aud = 'app', enabled = 0");
    try std.testing.expectEqual(null, try codes.runTx(app, pin, Pin.commit));
}
