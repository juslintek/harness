const std = @import("std");
const Call = @import("../http/routes.zig").Call;
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const codes = @import("codes.zig");
const middleware = @import("middleware.zig");
const mobile = @import("mobile_enroll.zig");

fn resolve(call: *Call, fallback: []const u8) !?[]const u8 {
    var assertion = parity.jsTrim(call.req.header("cf-access-jwt-assertion") orelse "");
    if (assertion.len == 0) {
        const cookies = call.req.header("cookie") orelse "";
        assertion = parity.jsTrim((try middleware.cookieValue(call.res.arena, cookies, "CF_Authorization")) orelse "");
    }
    if (assertion.len == 0) assertion = parity.jsTrim(fallback);
    if (assertion.len == 0) return null;
    return @import("cloudflare_identity.zig").resolve(call, assertion);
}

fn unauthorized(call: *Call) !void {
    return headers.sendError(call.res, 401, "unauthorized");
}

pub fn login(call: *Call) !void {
    const arena = call.res.arena;
    const app = call.services.app;
    call.res.header("cache-control", "no-store");
    if (call.req.method == .GET) call.res.header("referrer-policy", "no-referrer");
    const id = try resolve(call, "") orelse return unauthorized(call);
    const user = try codes.getUser(app, arena, id) orelse return unauthorized(call);
    const agent = if (call.req.header("user-agent")) |raw| try @import("routes.zig").truncateUtf16(arena, raw, 200) else null;
    const plan = try codes.planSession(app.io, .email, agent, ids.nowMs(app.io));
    const cookie = try middleware.sessionCookie(arena, &plan.token, std.mem.startsWith(u8, call.origin, "https:"));
    var location: []const u8 = "/";
    if (call.req.method == .GET) {
        if (try query.only(arena, call.req.url.query, "desktopRequestId")) |raw| {
            if (try @import("oidc_routes.zig").liveDesktopRequest(call, raw)) |request| {
                location = try std.fmt.allocPrint(arena, "/#/desktop/authorize/{s}", .{&request});
            }
        }
    }
    try codes.signInNow(app, .{ .plan = plan, .user = user, .io = app.io, .alloc = arena });
    call.res.header("set-cookie", cookie);
    if (call.req.method == .GET) {
        call.res.status = 302;
        call.res.header("location", location);
        return;
    }
    try headers.sendJson(call.res, .{ .user = user });
}

pub fn options(call: *Call) !void {
    var assertion: []const u8 = "";
    if (call.req.body()) |body| {
        if (body.len > 0) {
            const map = try mobile.parseObject(call.res.arena, call.req);
            if (map.contains("deviceName")) _ = try mobile.label(map, "deviceName");
            if (map.contains("assertion")) assertion = try mobile.requiredString(map, "assertion", 1, 65536);
        }
    }
    const user_id = try resolve(call, assertion) orelse return unauthorized(call);
    try @import("mobile_pair.zig").cloudflareChallenge(call, user_id);
}
