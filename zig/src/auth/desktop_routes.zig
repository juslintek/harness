const std = @import("std");
const body = @import("body.zig");
const store = @import("desktop_requests.zig");
const middleware = @import("middleware.zig");
const passkeys = @import("passkeys.zig");
const sessions = @import("sessions.zig");
const routes = @import("../http/routes.zig");
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");

const Call = routes.Call;
const Create = struct {
    purpose: []const u8,
    codeChallengeMethod: []const u8,
    codeChallenge: []const u8,
    state: []const u8,
    callbackUri: []const u8,
};
const Redeem = struct {
    code: []const u8,
    codeVerifier: []const u8,
    state: []const u8,
    callbackUri: []const u8,
};

fn parse(comptime T: type, call: *Call) !T {
    const bytes = call.req.body() orelse return error.InvalidBody;
    if (bytes.len > 64 * 1024) return error.InvalidBody;
    return std.json.parseFromSliceLeaky(T, call.res.arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidBody,
    };
}

fn fail(call: *Call, status: u16, message: []const u8) !void {
    return headers.sendError(call.res, status, message);
}

fn storeError(call: *Call, err: store.Error, invalid: u16) !void {
    return switch (err) {
        error.ExistingSession, error.Forbidden => fail(call, 403, "forbidden"),
        error.Unavailable => fail(call, 404, "not_found"),
        error.Conflict => fail(call, 409, "conflict"),
        error.InvalidInput => fail(call, invalid, if (invalid == 409) "conflict" else "invalid_body"),
        error.Capacity => {
            call.res.header("retry-after", "60");
            return fail(call, 429, "rate_limited");
        },
        else => err,
    };
}

fn sessionCookie(call: *Call) !?[]const u8 {
    const value = try middleware.joinedHeader(call.res.arena, call.req, "cookie") orelse return null;
    return middleware.cookieValue(call.res.arena, value, middleware.cookie_name);
}

fn loginCookiePresent(call: *Call) bool {
    for (call.req.headers.keys[0..call.req.headers.len], call.req.headers.values[0..call.req.headers.len]) |key, value| {
        if (!std.mem.eql(u8, key, "cookie")) continue;
        var parts = std.mem.splitScalar(u8, value, ';');
        while (parts.next()) |part| {
            const name = part[0 .. std.mem.indexOfScalar(u8, part, '=') orelse part.len];
            if (std.mem.eql(u8, std.mem.trim(u8, name, " \t"), middleware.cookie_name)) return true;
        }
    }
    return false;
}

fn requestId(call: *Call) !?[]const u8 {
    const raw = call.req.param("id") orelse return null;
    const id = try middleware.percentDecode(call.res.arena, raw);
    return if (store.validBase64Url(id)) id else null;
}

fn object(call: *Call) !std.json.ObjectMap {
    return switch (try parse(std.json.Value, call)) {
        .object => |map| map,
        else => error.InvalidBody,
    };
}

fn emptyBody(call: *Call) !bool {
    const map = object(call) catch |err| switch (err) {
        error.InvalidBody => return false,
        else => return err,
    };
    return map.count() == 0;
}

const Browser = struct { actor: routes.Actor, json: bool };

fn browser(call: *Call) !?Browser {
    const actor = call.actor orelse {
        try fail(call, 401, "unauthorized");
        return null;
    };
    const accept = try middleware.joinedHeader(call.res.arena, call.req, "accept");
    const wants_json = if (accept) |value| std.mem.eql(u8, value, "application/json") else false;
    const binding = try middleware.joinedHeader(call.res.arena, call.req, "x-harness-browser-session");
    if (wants_json or binding != null) {
        if (!std.mem.eql(u8, binding orelse "", actor.session_id)) {
            try fail(call, 403, "forbidden");
            return null;
        }
    }
    return .{ .actor = actor, .json = wants_json };
}

pub fn create(call: *Call) anyerror!void {
    const parsed = parse(Create, call) catch |err| switch (err) {
        error.InvalidBody => return fail(call, 400, "invalid_body"),
        else => return err,
    };
    if (!std.mem.eql(u8, parsed.codeChallengeMethod, "S256") or
        !store.validBase64Url(parsed.codeChallenge) or !store.validBase64Url(parsed.state) or
        !store.callbackAllowed(call.origin, parsed.callbackUri))
        return fail(call, 400, "invalid_body");

    const purpose = std.meta.stringToEnum(store.Purpose, parsed.purpose) orelse
        return fail(call, 400, "invalid_body");
    const app = call.services.app;
    var input: store.CreateInput = .{
        .origin = call.origin,
        .purpose = purpose,
        .callback_uri = parsed.callbackUri,
        .state = parsed.state,
        .code_challenge = parsed.codeChallenge,
    };
    switch (purpose) {
        .login => if (loginCookiePresent(call)) return fail(call, 403, "forbidden"),
        .step_up => {
            const token = try sessionCookie(call) orelse return fail(call, 401, "unauthorized");
            const target = try sessions.lookup(app, call.res.arena, token, ids.nowMs(app.io)) orelse
                return fail(call, 401, "unauthorized");
            input.target_session_id = target.id;
            input.native_cookie = token;
        },
    }
    const made = store.create(app, call.res.arena, input) catch |err| return storeError(call, err, 400);
    call.res.status = 201;
    try headers.sendJson(call.res, .{ .requestId = &made.request_id, .authorizationUrl = made.authorization_url, .expiresAt = made.expires_at });
}

pub fn describe(call: *Call) anyerror!void {
    if (try middleware.joinedHeader(call.res.arena, call.req, "origin")) |origin| {
        if (!std.mem.eql(u8, call.origin, origin)) return fail(call, 404, "not_found");
    }
    const id = try requestId(call) orelse return fail(call, 404, "not_found");
    const known = try store.pendingDescription(call.services.app, call.origin, id, null) orelse
        return fail(call, 404, "not_found");
    try headers.sendJson(call.res, .{ .purpose = known.purpose, .expiresAt = known.expires_at });
}

fn relyingParty(call: *Call) !passkeys.Rp {
    return .{ .id = store.canonicalOrigin(call.origin) orelse return error.InvalidIssuer, .origin = call.origin };
}

pub fn options(call: *Call) anyerror!void {
    const consent = try browser(call) orelse return;
    if (!try emptyBody(call)) return fail(call, 400, "invalid_body");
    const id = try requestId(call) orelse return fail(call, 404, "not_found");
    const app = call.services.app;
    const known = try store.pendingDescription(app, call.origin, id, null) orelse
        return fail(call, 404, "not_found");
    if (known.purpose != .step_up) return fail(call, 403, "forbidden");
    const json = try passkeys.stepUpOptions(app, call.res.arena, try relyingParty(call), consent.actor.user_id, ids.nowMs(app.io));
    const option = try std.json.parseFromSliceLeaky(struct { challengeId: []const u8 }, call.res.arena, json, .{ .ignore_unknown_fields = true });
    store.bind(app, call.origin, id, consent.actor.session_id, option.challengeId, null) catch |err|
        return storeError(call, err, 409);
    call.res.header("content-type", "application/json");
    call.res.body = json;
}

fn decision(call: *Call, consent: Browser, id: []const u8) !?store.Purpose {
    switch (try store.decisionPurpose(call.services.app, call.origin, id, consent.actor.session_id, null)) {
        .pending => |purpose| return purpose,
        .conflict => try fail(call, 409, "conflict"),
        .unavailable => try fail(call, 404, "not_found"),
    }
    return null;
}

fn redirect(call: *Call, consent: Browser, callback_uri: []const u8, state: []const u8, code: ?[]const u8) !void {
    const address = try std.fmt.allocPrint(call.res.arena, "{s}?{s}={s}&state={s}", .{
        callback_uri, if (code != null) "code" else "error", code orelse "access_denied", state,
    });
    call.res.header("vary", "Accept");
    if (consent.json) return headers.sendJson(call.res, .{ .redirect = address });
    call.res.status = 302;
    call.res.header("location", address);
}

pub fn approve(call: *Call) anyerror!void {
    const consent = try browser(call) orelse return;
    const id = try requestId(call) orelse return fail(call, 404, "not_found");
    const purpose = try decision(call, consent, id) orelse return;
    const app = call.services.app;
    const arena = call.res.arena;
    const approved = switch (purpose) {
        .login => blk: {
            if (!try emptyBody(call)) return fail(call, 400, "invalid_body");
            break :blk store.approveLogin(app, arena, call.origin, id, consent.actor.session_id, null) catch |err|
                return storeError(call, err, 409);
        },
        .step_up => blk: {
            const map = object(call) catch |err| switch (err) {
                error.InvalidBody => return fail(call, 400, "invalid_body"),
                else => return err,
            };
            const assertion = body.desktopAssertion(map) catch return fail(call, 400, "invalid_body");
            const verified = store.approveStepUp(app, arena, try relyingParty(call), id, consent.actor.session_id, assertion.challenge_id, assertion.response, null) catch |err| switch (err) {
                error.InvalidInput, error.ExistingSession, error.Conflict, error.Forbidden, error.Unavailable, error.Capacity => return storeError(call, @errorCast(err), 409),
                else => return err,
            };
            break :blk switch (verified) {
                .ok => |value| value,
                .failed => return fail(call, 401, "step_up_failed"),
            };
        },
    };
    try redirect(call, consent, approved.callback_uri, approved.state, &approved.code);
}

pub fn deny(call: *Call) anyerror!void {
    const consent = try browser(call) orelse return;
    if (!try emptyBody(call)) return fail(call, 400, "invalid_body");
    const id = try requestId(call) orelse return fail(call, 404, "not_found");
    _ = try decision(call, consent, id) orelse return;
    const denied = store.deny(call.services.app, call.res.arena, call.origin, id, consent.actor.session_id, null) catch |err|
        return storeError(call, err, 409);
    const value = denied orelse return fail(call, 404, "not_found");
    try redirect(call, consent, value.callback_uri, value.state, null);
}

pub fn redeem(call: *Call) anyerror!void {
    const parsed = parse(Redeem, call) catch |err| switch (err) {
        error.InvalidBody => return fail(call, 400, "invalid_grant"),
        else => return err,
    };
    const agent = call.req.header("user-agent") orelse "";
    const redeemed = store.redeem(call.services.app, call.res.arena, .{
        .origin = call.origin,
        .code = parsed.code,
        .code_verifier = parsed.codeVerifier,
        .state = parsed.state,
        .callback_uri = parsed.callbackUri,
        .native_cookie = try sessionCookie(call),
        .user_agent = if (call.req.header("user-agent") != null) agent[0..@min(200, agent.len)] else null,
    }) catch |err| switch (err) {
        error.InvalidInput, error.ExistingSession, error.Conflict, error.Forbidden, error.Unavailable => return fail(call, 400, "invalid_grant"),
        else => return err,
    };
    if (redeemed == .login) {
        const cookie = try middleware.sessionCookie(call.res.arena, &redeemed.login.token, std.mem.startsWith(u8, call.origin, "https://"));
        call.res.header("set-cookie", cookie);
    }
    call.res.header("content-type", "application/json");
    call.res.body = "{\"ok\":true}";
}
