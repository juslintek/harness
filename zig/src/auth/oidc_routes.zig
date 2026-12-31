const std = @import("std");
const State = @import("../app.zig").State;
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const codes = @import("codes.zig");
const desktop = @import("desktop_requests.zig");
const middleware = @import("middleware.zig");
const pending = @import("oidc_pending.zig");
const token = @import("oidc_token.zig");
const transport = @import("oidc_transport.zig");
const sessions = @import("sessions.zig");

const cookie_name = "harness_oidc";
const cookie_path = "/api/auth/oidc";
const Sha256 = std.crypto.hash.sha2.Sha256;
const Provider = struct { id: []const u8, issuer: []const u8, client_id: []const u8 };
const Lookup = struct { arena: std.mem.Allocator, id: []const u8 };

fn providerById(db: sqlite.Db, args: Lookup) !?Provider {
    const stmt = try codes.prepared(db, "SELECT issuer, client_id FROM oidc_providers WHERE id = ? AND enabled = 1", &.{.{ .text = args.id }});
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{
        .id = args.id,
        .issuer = (try stmt.textAlloc(args.arena, 0)) orelse return error.CorruptRow,
        .client_id = (try stmt.textAlloc(args.arena, 1)) orelse return error.CorruptRow,
    };
}

fn noCache(call: *Call) void {
    call.res.header("cache-control", "no-store");
}

fn unauthorized(call: *Call) !void {
    return headers.sendError(call.res, 401, "unauthorized");
}

fn redirect(call: *Call, location: []const u8) void {
    call.res.status = 302;
    call.res.header("location", location);
}

fn secure(call: *Call) bool {
    return std.mem.startsWith(u8, call.origin, "https:");
}

fn callbackUri(call: *Call) ![]const u8 {
    return std.fmt.allocPrint(call.res.arena, "{s}" ++ cookie_path ++ "/callback", .{call.origin});
}

pub fn liveDesktopRequest(call: *Call, raw: []const u8) !?pending.Token {
    if (!desktop.validBase64Url(raw)) return null;
    if (try desktop.pendingDescription(call.services.app, call.origin, raw, null) == null) return null;
    return raw[0..sessions.token_len].*;
}

const Start = struct {
    state: pending.Token,
    entry: pending.Entry,
    now: i64,

    fn save(args: Start, locked: *State) !bool {
        return locked.oidc.put(locked.gpa, args.state, args.entry, args.now);
    }
};

pub fn start(call: *Call) !void {
    noCache(call);
    const app = call.services.app;
    const arena = call.res.arena;
    const provider_id = try middleware.percentDecode(arena, call.req.param("id") orelse "");
    const provider = (try codes.run(app, Lookup{ .arena = arena, .id = provider_id }, providerById)) orelse {
        return headers.sendError(call.res, 404, "not found");
    };
    const candidate = try query.only(arena, call.req.url.query, "desktopRequestId");
    const desktop_request = if (candidate) |value| try liveDesktopRequest(call, value) else null;
    const discovered = transport.discover(app.gpa, arena, app.io, provider.issuer) catch {
        return headers.sendError(call.res, 502, "provider unavailable");
    };
    const state = try sessions.newToken(app.io);
    const nonce = try sessions.newToken(app.io);
    const verifier = try sessions.newToken(app.io);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&verifier, &digest, .{});
    var challenge: pending.Token = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &digest);
    const location = try transport.authorizationUrl(arena, discovered.authorization, &.{
        .{ "response_type", "code" },
        .{ "client_id", provider.client_id },
        .{ "redirect_uri", try callbackUri(call) },
        .{ "scope", "openid email" },
        .{ "state", &state },
        .{ "nonce", &nonce },
        .{ "code_challenge", &challenge },
        .{ "code_challenge_method", "S256" },
    });
    const args: Start = .{
        .state = state,
        .entry = .{
            .provider_id = provider.id,
            .origin = call.origin,
            .nonce = nonce,
            .verifier = verifier,
            .desktop_request = desktop_request,
            .expires_at = 0,
        },
        .now = ids.nowMs(app.io),
    };
    if (!try app.withLock(args, Start.save)) return headers.sendError(call.res, 502, "provider unavailable");
    try call.res.setCookie(cookie_name, &state, .{
        .path = cookie_path,
        .max_age = 600,
        .secure = secure(call),
        .http_only = true,
        .same_site = .lax,
    });
    redirect(call, location);
}

const Take = struct {
    state: pending.Token,
    origin: []const u8,
    now: i64,

    fn read(args: Take, locked: *State) ?pending.Entry {
        return locked.oidc.take(locked.gpa, args.state, args.origin, args.now);
    }
};

fn stateFromBrowser(call: *Call) !?pending.Token {
    const arena = call.res.arena;
    const value = (try query.first(arena, call.req.url.query, "state")) orelse return null;
    const cookies = (try middleware.joinedHeader(arena, call.req, "cookie")) orelse return null;
    const bound = (try middleware.cookieValue(arena, cookies, cookie_name)) orelse return null;
    if (!desktop.validBase64Url(value) or bound.len != sessions.token_len) return null;
    const state = value[0..sessions.token_len].*;
    return if (std.crypto.timing_safe.eql(pending.Token, state, bound[0..sessions.token_len].*)) state else null;
}

fn providerSecret(call: *Call, provider: Provider) !?[]const u8 {
    const arena = call.res.arena;
    const agents = call.services.agents orelse return error.SecretStoreUnavailable;
    const name = try std.fmt.allocPrint(arena, "oidc.{s}", .{provider.id});
    return agents.keys.getNamed(arena, name);
}

fn redeem(call: *Call, provider: Provider, entry: pending.Entry, code: []const u8, secret: ?[]const u8) !?token.Identity {
    const arena = call.res.arena;
    const app = call.services.app;
    const endpoints = try transport.discover(app.gpa, arena, app.io, provider.issuer);
    const fields = [_]transport.Field{
        .{ "grant_type", "authorization_code" },
        .{ "code", code },
        .{ "redirect_uri", try callbackUri(call) },
        .{ "client_id", provider.client_id },
        .{ "code_verifier", &entry.verifier },
        .{ "client_secret", secret orelse "" },
    };
    const data = try transport.form(arena, fields[0..if (secret == null) fields.len - 1 else fields.len]);
    const result = try transport.request(struct { id_token: json.Str }, app.gpa, arena, app.io, endpoints.token, data);
    const keys = try transport.request(struct { keys: []std.json.Value }, app.gpa, arena, app.io, endpoints.jwks, null);
    return token.verify(arena, result.id_token.text, keys.keys, .{
        .issuer = provider.issuer,
        .audience = provider.client_id,
        .nonce = &entry.nonce,
        .now = ids.nowMs(app.io),
    });
}

const LogIn = struct {
    provider: Provider,
    identity: token.Identity,
    signin: codes.SignIn,

    fn commit(db: sqlite.Db, args: LogIn) !bool {
        if (!try codes.exists(
            db,
            "SELECT 1 FROM oidc_providers WHERE id = ? AND issuer = ? AND client_id = ? AND enabled = 1",
            &.{ .{ .text = args.provider.id }, .{ .text = args.provider.issuer }, .{ .text = args.provider.client_id } },
        )) return false;
        const user = args.signin.user;
        if (!try codes.exists(db, "SELECT 1 FROM users WHERE id = ? AND email = ?", &.{
            .{ .text = user.id }, .{ .text = user.email },
        })) return false;
        const pin = [_]codes.Param{ .{ .text = user.id }, .{ .text = args.provider.issuer }, .{ .text = args.identity.sub } };
        try codes.execute(db, "INSERT OR IGNORE INTO oidc_identities (user_id, issuer, sub, created_at) VALUES (?, ?, ?, ?)", &(pin ++ [_]codes.Param{.{ .int = args.signin.plan.now }}));
        if (!try codes.exists(db, "SELECT 1 FROM oidc_identities WHERE user_id = ? AND issuer = ? AND sub = ?", &pin)) return false;
        try codes.signInInTx(db, args.signin);
        return true;
    }
};

fn finish(call: *Call, provider: Provider, identity: token.Identity, desktop_request: ?pending.Token) !void {
    const app = call.services.app;
    const arena = call.res.arena;
    const user = (try codes.findUserByEmail(app, arena, identity.email)) orelse
        (try codes.findUserByEmail(app, arena, try std.ascii.allocLowerString(arena, identity.email))) orelse
        return unauthorized(call);
    const agent_header = call.req.header("user-agent");
    const agent = if (agent_header) |raw| try @import("routes.zig").truncateUtf16(arena, raw, 200) else null;
    const plan = try codes.planSession(app.io, .email, agent, ids.nowMs(app.io));
    const cookie = try middleware.sessionCookie(arena, &plan.token, secure(call));
    const resume_id = if (desktop_request) |value| try liveDesktopRequest(call, &value) else null;
    const location = if (resume_id) |value| try std.fmt.allocPrint(arena, "/#/desktop/authorize/{s}", .{&value}) else "/";
    const args: LogIn = .{
        .provider = provider,
        .identity = identity,
        .signin = .{ .plan = plan, .user = user, .io = app.io, .alloc = arena },
    };
    if (!try codes.runTx(app, args, LogIn.commit)) return unauthorized(call);
    call.res.header("set-cookie", cookie);
    redirect(call, location);
}

pub fn callback(call: *Call) !void {
    noCache(call);
    const app = call.services.app;
    const arena = call.res.arena;
    const code = (try query.first(arena, call.req.url.query, "code")) orelse return unauthorized(call);
    if (code.len == 0) return unauthorized(call);
    const state = (try stateFromBrowser(call)) orelse return unauthorized(call);
    const args: Take = .{ .state = state, .origin = call.origin, .now = ids.nowMs(app.io) };
    const entry = app.withLock(args, Take.read) orelse return unauthorized(call);
    defer entry.deinit(app.gpa);
    try call.res.setCookie(cookie_name, "", .{ .path = cookie_path, .max_age = 0, .secure = secure(call) });
    const provider = (try codes.run(app, Lookup{ .arena = arena, .id = entry.provider_id }, providerById)) orelse {
        return unauthorized(call);
    };
    const secret = try providerSecret(call, provider);
    const verified = redeem(call, provider, entry, code, secret) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return unauthorized(call),
    };
    return finish(call, provider, verified orelse return unauthorized(call), entry.desktop_request);
}
