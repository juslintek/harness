const std = @import("std");
const Call = @import("../http/routes.zig").Call;
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const sqlite = @import("../db/sqlite.zig");
const auth_body = @import("body.zig");
const codes = @import("codes.zig");
const passkeys = @import("passkeys.zig");
const sessions = @import("sessions.zig");
const request = @import("oauth_request.zig");
const urls = @import("oauth_url.zig");
const auth_routes = @import("routes.zig");
const orgs = @import("../orgs/repo.zig");

const Allocator = std.mem.Allocator;
const Grant = struct {
    client_id: []const u8,
    redirect_uri: []const u8,
    code_challenge: []const u8,
    code_challenge_method: []const u8,
    scope: ?[]const u8,
    state: ?[]const u8,
    resource: []const u8,
    org_id: []const u8,
    granted: []const []const u8,

    fn auth(self: Grant) request.AuthRequest {
        return .{ .client_id = self.client_id, .redirect_uri = self.redirect_uri, .response_type = "code", .code_challenge = self.code_challenge, .code_challenge_method = self.code_challenge_method, .scope = self.scope, .state = self.state, .resource = self.resource };
    }

    fn hash(self: Grant, arena: Allocator) ![64]u8 {
        const canonical = try std.json.Stringify.valueAlloc(arena, .{ self.client_id, self.redirect_uri, self.code_challenge, self.code_challenge_method, self.scope, self.state, self.resource, self.org_id, self.granted }, .{});
        return sessions.tokenHash(canonical);
    }
};

fn root(call: *Call) !std.json.ObjectMap {
    const raw = call.req.body() orelse return error.InvalidBody;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, call.res.arena, raw, json.parse_options) catch return error.InvalidBody;
    return if (parsed == .object) parsed.object else error.InvalidBody;
}

fn string(map: std.json.ObjectMap, name: []const u8, max: usize) ![]const u8 {
    const value = map.get(name) orelse return error.InvalidBody;
    if (value != .string) return error.InvalidBody;
    if ((parity.codePoints(value.string) catch return error.InvalidBody) > max) return error.InvalidBody;
    return value.string;
}

fn optional(map: std.json.ObjectMap, name: []const u8, max: usize) !?[]const u8 {
    if (!map.contains(name)) return null;
    return try string(map, name, max);
}

fn grantFrom(arena: Allocator, map: std.json.ObjectMap) !Grant {
    const client_id = try string(map, "client_id", 100);
    const redirect_uri = try string(map, "redirect_uri", 2000);
    const challenge = try string(map, "code_challenge", 100);
    const method = try string(map, "code_challenge_method", 20);
    const scope = try optional(map, "scope", 200);
    const state = try optional(map, "state", 500);
    const resource = try string(map, "resource", 500);
    const org_id = try string(map, "org_id", 100);
    const granted = map.get("granted") orelse return error.InvalidBody;
    if (granted != .array or granted.array.items.len == 0 or granted.array.items.len > request.scopes.len) return error.InvalidBody;
    const scopes = try arena.alloc([]const u8, granted.array.items.len);
    for (granted.array.items, scopes) |value, *scope_slot| {
        if (value != .string or (!std.mem.eql(u8, value.string, "board") and !std.mem.eql(u8, value.string, "chat"))) return error.InvalidBody;
        scope_slot.* = value.string;
    }
    return .{ .client_id = client_id, .redirect_uri = redirect_uri, .code_challenge = challenge, .code_challenge_method = method, .scope = scope, .state = state, .resource = resource, .org_id = org_id, .granted = scopes };
}

const Validation = union(enum) { ok: struct { approved: request.Approved, member_id: []const u8 }, bad: []const u8, forbidden };
const Validate = struct { arena: Allocator, origin: []const u8, user_id: []const u8, grant: Grant };

fn validate(db: sqlite.Db, args: Validate) anyerror!Validation {
    const approved = switch (try request.check(db, args.arena, args.origin, args.grant.auth())) {
        .ok => |value| value,
        .fatal => |message| return .{ .bad = message },
        .problem => |problem| return .{ .bad = problem.description },
    };
    for (args.grant.granted) |granted| {
        var found = false;
        for (approved.scopes) |scope| if (std.mem.eql(u8, granted, scope)) {
            found = true;
            break;
        };
        if (!found) return .{ .bad = "granted scopes exceed the request" };
    }
    const member = (try orgs.memberForUser(db, args.arena, args.grant.org_id, args.user_id)) orelse return .forbidden;
    return .{ .ok = .{ .approved = approved, .member_id = member.id } };
}

fn checked(call: *Call, grant: Grant) !?Validation {
    const actor = call.actor orelse return error.Unauthorized;
    const outcome = try codes.run(call.services.app, Validate{ .arena = call.res.arena, .origin = call.origin, .user_id = actor.user_id, .grant = grant }, validate);
    switch (outcome) {
        .ok => return outcome,
        .bad => |message| try headers.sendError(call.res, 400, message),
        .forbidden => try headers.sendError(call.res, 403, "forbidden"),
    }
    return null;
}

fn rp(call: *Call) passkeys.Rp {
    return .{ .id = auth_routes.hostnameOf(call.origin), .origin = call.origin };
}

const Binding = struct { challenge_id: []const u8, session_id: []const u8, user_id: []const u8, hash: [64]u8, now: i64 };

fn insertBinding(db: sqlite.Db, binding: Binding) codes.Error!void {
    try codes.execute(db, "DELETE FROM oauth_consent_challenges WHERE expires_at <= ?", &.{.{ .int = binding.now }});
    try codes.execute(db, "INSERT INTO oauth_consent_challenges (challenge_id, session_id, user_id, grant_hash, expires_at) VALUES (?, ?, ?, ?, ?)", &.{ .{ .text = binding.challenge_id }, .{ .text = binding.session_id }, .{ .text = binding.user_id }, .{ .text = &binding.hash }, .{ .int = binding.now + 300_000 } });
}

pub fn options(call: *Call) anyerror!void {
    const grant = try grantFrom(call.res.arena, try root(call));
    _ = (try checked(call, grant)) orelse return;
    const actor = call.actor.?;
    const now = ids.nowMs(call.services.app.io);
    const text = try passkeys.stepUpOptions(call.services.app, call.res.arena, rp(call), actor.user_id, now);
    const parsed = try std.json.parseFromSliceLeaky(struct { challengeId: []const u8 }, call.res.arena, text, json.parse_options);
    try codes.run(call.services.app, Binding{ .challenge_id = parsed.challengeId, .session_id = actor.session_id, .user_id = actor.user_id, .hash = try grant.hash(call.res.arena), .now = now }, insertBinding);
    call.res.body = text;
    call.res.header("content-type", "application/json");
}

fn unverified(db: sqlite.Db, binding: Binding) codes.Error!bool {
    return codes.exists(db, "SELECT 1 FROM oauth_consent_challenges WHERE challenge_id = ? AND session_id = ? AND user_id = ? AND grant_hash = ? AND verified_at IS NULL AND expires_at > ?", &.{ .{ .text = binding.challenge_id }, .{ .text = binding.session_id }, .{ .text = binding.user_id }, .{ .text = &binding.hash }, .{ .int = binding.now } });
}

fn stampVerified(db: sqlite.Db, binding: Binding) codes.Error!bool {
    return try codes.touched(db, "UPDATE oauth_consent_challenges SET verified_at = ? WHERE challenge_id = ? AND verified_at IS NULL AND expires_at > ? RETURNING 1", &.{ .{ .int = binding.now }, .{ .text = binding.challenge_id }, .{ .int = binding.now } }) == 1;
}

fn stepUpRequired(call: *Call) !void {
    try headers.sendError(call.res, 403, "step_up_required");
}

pub fn verify(call: *Call) anyerror!void {
    const grant = try grantFrom(call.res.arena, try root(call));
    const assertion = try auth_body.assertion(call.req);
    const actor = call.actor orelse return error.Unauthorized;
    var binding: Binding = .{ .challenge_id = assertion.challenge_id, .session_id = actor.session_id, .user_id = actor.user_id, .hash = try grant.hash(call.res.arena), .now = ids.nowMs(call.services.app.io) };
    if (!try codes.run(call.services.app, binding, unverified)) return stepUpRequired(call);
    switch (try passkeys.finishStepUp(call.services.app, call.res.arena, rp(call), actor.session_id, actor.user_id, assertion.challenge_id, assertion.response, binding.now)) {
        .failed => return headers.sendError(call.res, 401, "step-up failed"),
        .ok => {},
    }
    binding.now = ids.nowMs(call.services.app.io);
    if (!try codes.run(call.services.app, binding, stampVerified)) return stepUpRequired(call);
    try headers.sendJson(call.res, .{ .ok = true });
}

const Issue = struct { validate: Validate, session_id: []const u8, hash: [64]u8, secret: [sessions.token_len]u8, now: i64 };
const Issued = union(enum) { ok, bad: []const u8, forbidden, step_up };

fn issue(db: sqlite.Db, args: Issue) anyerror!Issued {
    const validation = switch (try validate(db, args.validate)) {
        .ok => |value| value,
        .bad => |message| return .{ .bad = message },
        .forbidden => return .forbidden,
    };
    const consumed = try codes.touched(db, "DELETE FROM oauth_consent_challenges WHERE session_id = ? AND user_id = ? AND grant_hash = ? AND verified_at IS NOT NULL AND expires_at > ? RETURNING challenge_id", &.{ .{ .text = args.session_id }, .{ .text = args.validate.user_id }, .{ .text = &args.hash }, .{ .int = args.now } });
    if (consumed == 0) return .step_up;
    const grant = args.validate.grant;
    const scopes = try std.mem.join(args.validate.arena, " ", grant.granted);
    const hash = sessions.tokenHash(&args.secret);
    try codes.execute(db, "INSERT INTO oauth_codes (hash, client_id, member_id, org_id, redirect_uri, code_challenge, scopes, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", &.{ .{ .text = &hash }, .{ .text = validation.approved.client.id }, .{ .text = validation.member_id }, .{ .text = grant.org_id }, .{ .text = validation.approved.redirect_uri }, .{ .text = grant.code_challenge }, .{ .text = scopes }, .{ .int = args.now + 60_000 } });
    return .ok;
}

pub fn consent(call: *Call) anyerror!void {
    const grant = try grantFrom(call.res.arena, try root(call));
    _ = (try checked(call, grant)) orelse return;
    const actor = call.actor.?;
    const secret = try sessions.newToken(call.services.app.io);
    const redirect = try urls.redirectWith(call.res.arena, grant.redirect_uri, call.origin, grant.state, &.{.{ "code", &secret }});
    switch (try codes.runTx(call.services.app, Issue{ .validate = .{ .arena = call.res.arena, .origin = call.origin, .user_id = actor.user_id, .grant = grant }, .session_id = actor.session_id, .hash = try grant.hash(call.res.arena), .secret = secret, .now = ids.nowMs(call.services.app.io) }, issue)) {
        .ok => try headers.sendJson(call.res, .{ .redirect = redirect }),
        .bad => |message| try headers.sendError(call.res, 400, message),
        .forbidden => try headers.sendError(call.res, 403, "forbidden"),
        .step_up => try stepUpRequired(call),
    }
}

const Match = struct { arena: Allocator, client_id: []const u8, redirect_uri: []const u8 };

fn match(db: sqlite.Db, args: Match) anyerror!bool {
    const client = (try request.client(db, args.arena, args.client_id)) orelse return false;
    for (client.redirect_uris) |uri| if (std.mem.eql(u8, uri, args.redirect_uri)) return true;
    return false;
}

pub fn deny(call: *Call) anyerror!void {
    const map = try root(call);
    const client_id = try string(map, "client_id", 100);
    const redirect_uri = try string(map, "redirect_uri", 2000);
    const state = try optional(map, "state", 500);
    if (!try codes.run(call.services.app, Match{ .arena = call.res.arena, .client_id = client_id, .redirect_uri = redirect_uri }, match)) return headers.sendError(call.res, 400, "unknown client or unregistered redirect_uri");
    const redirect = try urls.redirectWith(call.res.arena, redirect_uri, call.origin, state, &.{.{ "error", "access_denied" }});
    try headers.sendJson(call.res, .{ .redirect = redirect });
}

test "oauth consent: canonical grant is the JSON array including nullable optional fields and granted order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var grant: Grant = .{ .client_id = "client", .redirect_uri = "https://example.com/cb", .code_challenge = "challenge", .code_challenge_method = "S256", .scope = null, .state = null, .resource = "http://localhost/mcp/remote", .org_id = "org", .granted = &.{ "chat", "board" } };
    const expected = sessions.tokenHash("[\"client\",\"https://example.com/cb\",\"challenge\",\"S256\",null,null,\"http://localhost/mcp/remote\",\"org\",[\"chat\",\"board\"]]");
    try std.testing.expectEqualStrings(&expected, &(try grant.hash(allocator)));
    grant.scope = "";
    try std.testing.expect(!std.mem.eql(u8, &expected, &(try grant.hash(allocator))));
}
