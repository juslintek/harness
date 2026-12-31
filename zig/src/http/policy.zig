//! Who may call a route. The flags per route live in routes.zig; the checks here are the Zig side of
//! code/src/server/features/auth/middleware.ts. The session itself is the auth slice's job: it
//! installs an `Authenticator`, and until it does every route that needs a session answers 401.
const std = @import("std");
const httpz = @import("httpz");

pub const Method = enum { GET, POST, PUT, PATCH, DELETE, any };

/// A route is public (no session), loopback (reachable on Host 127.0.0.1:<port> and before the
/// Origin guard) or behind a session. `admin` needs an instance admin on top. `step_up` is
/// metadata for the handlers: TS checks a fresh step-up inside the handler, not in middleware.
/// `origin` on a safe method (only /ws) makes the Origin header mandatory there too; mutations
/// under /api are always checked, see `mutationNeedsOrigin`.
pub const Policy = struct {
    public: bool = false,
    loopback: bool = false,
    session: bool = false,
    admin: bool = false,
    step_up: bool = false,
    origin: bool = false,
};

/// What the session middleware knows about the caller, the `Session` of sessions.ts. The strings
/// live in the request arena. `instance_admin` is what `requireInstanceAdmin` reads; handlers
/// compute step-up freshness against their own clock reading (`hasFreshStepUp`).
pub const Actor = struct {
    instance_admin: bool = false,
    user_id: []const u8 = "",
    session_id: []const u8 = "",
    /// `SessionMethod` as text: passkey, email, recovery or enroll.
    method: []const u8 = "",
    step_up_at: ?i64 = null,
};

/// Installed by the auth slice. `authenticate` returns null for no or an invalid session, and may
/// set a cookie on `res` (TS re-sets it when the stored expiry slid). An error is a failed lookup
/// (database, memory) and becomes a 500, as a throwing query does in TS. It runs on a pool thread
/// and takes the state lock itself.
pub const Authenticator = struct {
    ctx: *anyopaque,
    authenticate: *const fn (ctx: *anyopaque, req: *httpz.Request, res: *httpz.Response, origin: ?[]const u8) anyerror!?Actor,
};

/// The auth rate limiter (rate-limit.ts), asked once per request after the Origin guard. It answers
/// 429 on `res` itself and returns false to stop the chain; paths it does not cover return true.
pub const Throttle = struct {
    ctx: *anyopaque,
    check: *const fn (ctx: *anyopaque, req: *httpz.Request, res: *httpz.Response) anyerror!bool,
    check_desktop: ?*const fn (ctx: *anyopaque, req: *httpz.Request, res: *httpz.Response, matched_path: []const u8) anyerror!bool = null,
};

pub const Verdict = union(enum) {
    allow: Actor,
    /// 401 `{"error":"unauthorized"}`
    unauthorized,
    /// 403 `{"error":"forbidden"}`
    forbidden,
};

/// sessionMiddleware, then requireInstanceAdmin when the route asks for it. With no authenticator
/// installed nobody has a session, so this fails closed.
pub fn sessionGate(auth: ?Authenticator, admin_required: bool, req: *httpz.Request, res: *httpz.Response, origin: []const u8) anyerror!Verdict {
    const installed = auth orelse return .unauthorized;
    const actor = try installed.authenticate(installed.ctx, req, res, origin) orelse return .unauthorized;
    if (admin_required and !actor.instance_admin) return .forbidden;
    return .{ .allow = actor };
}

pub fn matchesRoutePath(path: []const u8, pattern: []const u8) bool {
    var actual = std.mem.splitScalar(u8, path, '/');
    var expected = std.mem.splitScalar(u8, pattern, '/');
    while (expected.next()) |segment| {
        const found = actual.next() orelse return false;
        if (std.mem.startsWith(u8, segment, ":")) {
            if (found.len == 0) return false;
        } else if (!std.mem.eql(u8, found, segment)) return false;
    }
    return actual.next() == null;
}

pub fn unmatchedAdminRequired(path: []const u8) bool {
    inline for (.{
        "/api/runs",       "/api/halt",         "/api/agents", "/api/search",       "/api/usage",  "/api/quota",
        "/api/router",     "/api/policies",     "/api/tunnel", "/api/integrations", "/api/deploy", "/api/federation",
        "/api/selfupdate", "/api/notify/email",
    }) |base| {
        if (std.mem.eql(u8, path, base) or std.mem.startsWith(u8, path, base ++ "/")) return true;
    }
    return false;
}

/// Paths an agent or a local probe may reach by Host 127.0.0.1:<port>.
/// `LOOPBACK_PATHS` in middleware.ts:25.
pub const loopback_paths = [_][]const u8{ "/mcp", "/mcp/local", "/api/guard/hook", "/api/health", "/api/onboarding/status" };

pub fn isLoopbackPath(path: []const u8) bool {
    for (loopback_paths) |allowed| if (std.mem.eql(u8, path, allowed)) return true;
    return false;
}

/// hostGuard, middleware.ts:35-39: the Host must be the origin's host, or 127.0.0.1:<port> on a
/// loopback path. A missing Host is the empty string, which matches nothing.
pub fn hostAllowed(host: ?[]const u8, browser_host: []const u8, port: u16, path: []const u8) bool {
    const value = host orelse "";
    if (std.mem.eql(u8, value, browser_host)) return true;
    var buf: [32]u8 = undefined;
    const loopback_host = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port}) catch return false;
    return std.mem.eql(u8, value, loopback_host) and isLoopbackPath(path);
}

/// `host === "127.0.0.1:<port>"` of the `GET /` redirect, http.ts:109.
pub fn isLoopbackHost(host: ?[]const u8, port: u16) bool {
    var buf: [32]u8 = undefined;
    const loopback_host = std.fmt.bufPrint(&buf, "127.0.0.1:{d}", .{port}) catch return false;
    return std.mem.eql(u8, host orelse return false, loopback_host);
}

pub fn isLoopbackAddress(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |ip| std.mem.eql(u8, &ip.bytes, &.{ 127, 0, 0, 1 }),
        .ip6 => |ip| std.mem.eql(u8, &ip.bytes, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }) or
            std.mem.eql(u8, &ip.bytes, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 127, 0, 0, 1 }),
    };
}

fn proxyHeader(name: []const u8) bool {
    inline for (.{ "forwarded", "via", "x-host", "x-real-ip" }) |exact| {
        if (std.ascii.eqlIgnoreCase(name, exact)) return true;
    }
    inline for (.{ "x-forwarded-", "x-original-", "x-proxy-", "proxy-" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    }
    return false;
}

pub fn isDirectLoopback(req: *const httpz.Request) bool {
    if (req.headers.len == req.headers.keys.len or !isLoopbackAddress(req.address)) return false;
    for (req.headers.keys[0..req.headers.len]) |key| {
        if (proxyHeader(key)) return false;
    }
    return true;
}

/// `SAFE_METHODS`, middleware.ts:22. The method comes off the wire as a token, so compare text.
pub fn isSafeMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD") or std.mem.eql(u8, method, "OPTIONS");
}

/// Hono's `/api/*` also matches `/api` itself.
pub fn isApiPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/api") or std.mem.startsWith(u8, path, "/api/");
}

/// mutationOriginGuard, middleware.ts:45-49, mounted on `/api/*` in http.ts:187: any method that is
/// not GET, HEAD or OPTIONS must carry exactly the configured Origin.
pub fn mutationNeedsOrigin(method: []const u8, path: []const u8) bool {
    return (isApiPath(path) or isOauthSessionPath(path)) and !isSafeMethod(method);
}

pub fn isOauthSessionPath(path: []const u8) bool {
    inline for (.{ "/oauth/consent", "/oauth/consent/options", "/oauth/consent/verify", "/oauth/deny" }) |selected| {
        if (std.mem.eql(u8, path, selected)) return true;
    }
    return false;
}

/// Mobile enrollment may omit Origin only when the explicit mobile header is present and the
/// request does not carry a browser session cookie (`middleware.ts:isAllowedWithoutOrigin`).
pub fn mobileEnrollmentMayOmitOrigin(method: []const u8, path: []const u8, mobile_header: ?[]const u8, cookie_header: ?[]const u8) bool {
    if (!std.mem.eql(u8, method, "POST") or !std.mem.eql(u8, mobile_header orelse return false, "1")) return false;
    if (cookie_header) |cookie| if (cookie.len > 0) return false;
    if (std.mem.eql(u8, path, "/api/auth/mobile/pair/options") or
        std.mem.eql(u8, path, "/api/auth/mobile/pair/verify") or
        std.mem.eql(u8, path, "/api/auth/mobile/cloudflare/options") or
        std.mem.eql(u8, path, "/api/auth/mobile/cloudflare/verify")) return true;

    const prefix = "/api/auth/mobile/enroll/";
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    const remainder = path[prefix.len..];
    const slash = std.mem.findScalar(u8, remainder, '/') orelse return false;
    if (slash == 0) return false;
    const action = remainder[slash + 1 ..];
    return std.mem.eql(u8, action, "options") or std.mem.eql(u8, action, "verify");
}

pub fn mobileBearerMayOmitOrigin(authorization: ?[]const u8) bool {
    const header = authorization orelse return false;
    const prefix = "Bearer hmob_";
    if (!std.mem.startsWith(u8, header, prefix)) return false;
    const token = header[prefix.len..];
    if (token.len < 40 or token.len > 50) return false;
    for (token) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

pub fn mutationOriginAllowed(method: []const u8, path: []const u8, request_origin: ?[]const u8, expected_origin: []const u8, authorization: ?[]const u8, mobile_header: ?[]const u8, cookie_header: ?[]const u8) bool {
    if (!mutationNeedsOrigin(method, path)) return true;
    if (request_origin) |header| return originMatches(header, expected_origin);
    if (mobileBearerMayOmitOrigin(authorization)) return true;
    return mobileEnrollmentMayOmitOrigin(method, path, mobile_header, cookie_header);
}

/// The exact comparison of both origin guards: `c.req.header("origin") !== origin`.
pub fn originMatches(header: ?[]const u8, origin: []const u8) bool {
    return std.mem.eql(u8, header orelse return false, origin);
}

test "policy: host guard accepts the origin host and, on loopback paths only, 127.0.0.1:port" {
    const t = std.testing;
    try t.expect(hostAllowed("localhost:4100", "localhost:4100", 4100, "/api/agents"));
    try t.expect(hostAllowed("127.0.0.1:4100", "localhost:4100", 4100, "/api/health"));
    try t.expect(hostAllowed("127.0.0.1:4100", "localhost:4100", 4100, "/mcp"));
    try t.expect(hostAllowed("127.0.0.1:4100", "localhost:4100", 4100, "/api/guard/hook"));
    try t.expect(!hostAllowed("127.0.0.1:4100", "localhost:4100", 4100, "/api/agents"));
    try t.expect(!hostAllowed("127.0.0.1:4100", "localhost:4100", 4100, "/api/health/"));
    try t.expect(!hostAllowed("127.0.0.1:4101", "localhost:4100", 4100, "/api/health"));
    try t.expect(!hostAllowed("127.0.0.1", "localhost:4100", 4100, "/api/health"));
    try t.expect(!hostAllowed("evil.test", "localhost:4100", 4100, "/api/health"));
    try t.expect(!hostAllowed("localhost", "localhost:4100", 4100, "/api/health"));
    try t.expect(!hostAllowed("LOCALHOST:4100", "localhost:4100", 4100, "/api/health"));
    try t.expect(!hostAllowed(null, "localhost:4100", 4100, "/api/health"));
    try t.expect(!hostAllowed("", "localhost:4100", 4100, "/api/health"));
    try t.expect(hostAllowed("harness.example.com", "harness.example.com", 4100, "/"));
}

test "policy: loopback host is exactly 127.0.0.1:port" {
    try std.testing.expect(isLoopbackHost("127.0.0.1:4100", 4100));
    try std.testing.expect(!isLoopbackHost("127.0.0.1:4101", 4100));
    try std.testing.expect(!isLoopbackHost("localhost:4100", 4100));
    try std.testing.expect(!isLoopbackHost(null, 4100));
}

test "policy: origin guard covers mutations under /api and nothing else" {
    const t = std.testing;
    try t.expect(mutationNeedsOrigin("POST", "/api/tasks"));
    try t.expect(mutationNeedsOrigin("PUT", "/api/x"));
    try t.expect(mutationNeedsOrigin("PATCH", "/api/x"));
    try t.expect(mutationNeedsOrigin("DELETE", "/api/x"));
    try t.expect(mutationNeedsOrigin("POST", "/api"));
    try t.expect(mutationNeedsOrigin("POST", "/api/health"));
    try t.expect(mutationNeedsOrigin("PROPFIND", "/api/x"));
    try t.expect(!mutationNeedsOrigin("GET", "/api/tasks"));
    try t.expect(!mutationNeedsOrigin("HEAD", "/api/tasks"));
    try t.expect(!mutationNeedsOrigin("OPTIONS", "/api/tasks"));
    try t.expect(!mutationNeedsOrigin("POST", "/mcp"));
    try t.expect(!mutationNeedsOrigin("POST", "/apix"));
    try t.expect(!mutationNeedsOrigin("POST", "/"));
}

test "policy: origin must match exactly" {
    const t = std.testing;
    try t.expect(originMatches("http://localhost:4100", "http://localhost:4100"));
    try t.expect(!originMatches("http://localhost:4100/", "http://localhost:4100"));
    try t.expect(!originMatches("http://LOCALHOST:4100", "http://localhost:4100"));
    try t.expect(!originMatches("null", "http://localhost:4100"));
    try t.expect(!originMatches("", "http://localhost:4100"));
    try t.expect(!originMatches(null, "http://localhost:4100"));
}

test "policy: only explicit cookie-free mobile enrollment can omit Origin" {
    const t = std.testing;
    try t.expect(mobileEnrollmentMayOmitOrigin("POST", "/api/auth/mobile/enroll/code/options", "1", null));
    try t.expect(mobileEnrollmentMayOmitOrigin("POST", "/api/auth/mobile/enroll/code/verify", "1", null));
    try t.expect(mobileEnrollmentMayOmitOrigin("POST", "/api/auth/mobile/enroll/code/options", "1", ""));
    try t.expect(!mobileEnrollmentMayOmitOrigin("GET", "/api/auth/mobile/enroll/code/options", "1", null));
    try t.expect(!mobileEnrollmentMayOmitOrigin("POST", "/api/auth/mobile/enroll/code/options", null, null));
    try t.expect(!mobileEnrollmentMayOmitOrigin("POST", "/api/auth/mobile/enroll/code/options", "1", "harness_session=x"));
    try t.expect(!mobileEnrollmentMayOmitOrigin("POST", "/api/auth/mobile/enroll//options", "1", null));
    try t.expect(!mobileEnrollmentMayOmitOrigin("POST", "/api/auth/mobile/enroll/code/extra/options", "1", null));
    try t.expect(!mobileEnrollmentMayOmitOrigin("POST", "/api/auth/enroll/code/options", "1", null));
    try t.expect(mobileBearerMayOmitOrigin("Bearer hmob_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK"));
    try t.expect(!mobileBearerMayOmitOrigin("Bearer hmob_short"));
    try t.expect(!mobileBearerMayOmitOrigin("bearer hmob_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK"));
    try t.expect(!mobileBearerMayOmitOrigin("Bearer hmob_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ,"));
    try t.expect(mutationOriginAllowed("POST", "/api/auth/orgs", "https://harness.test", "https://harness.test", null, null, null));
    try t.expect(!mutationOriginAllowed("POST", "/api/auth/mobile/enroll/code/options", "https://evil.test", "https://harness.test", "Bearer hmob_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK", "1", null));
    try t.expect(mutationOriginAllowed("POST", "/api/auth/mobile/enroll/code/options", null, "https://harness.test", null, "1", null));
    try t.expect(mutationOriginAllowed("POST", "/api/orgs", null, "https://harness.test", "Bearer hmob_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK", null, null));
}

test "policy: a session route fails closed when no authenticator is installed" {
    var web = httpz.testing.init(.{});
    defer web.deinit();
    const verdict = try sessionGate(null, false, web.req, web.res, "http://localhost:4100");
    try std.testing.expectEqual(Verdict.unauthorized, verdict);
}

const FakeAuth = struct {
    actor: ?Actor,

    fn authenticate(ctx: *anyopaque, _: *httpz.Request, _: *httpz.Response, _: ?[]const u8) anyerror!?Actor {
        const self: *FakeAuth = @ptrCast(@alignCast(ctx));
        return self.actor;
    }

    fn installed(self: *FakeAuth) Authenticator {
        return .{ .ctx = self, .authenticate = authenticate };
    }
};

test "policy: session gate maps the authenticator's answer" {
    var web = httpz.testing.init(.{});
    defer web.deinit();

    var nobody: FakeAuth = .{ .actor = null };
    try std.testing.expectEqual(Verdict.unauthorized, try sessionGate(nobody.installed(), false, web.req, web.res, "http://localhost:4100"));

    var member: FakeAuth = .{ .actor = .{} };
    try std.testing.expectEqual(Verdict{ .allow = .{} }, try sessionGate(member.installed(), false, web.req, web.res, "http://localhost:4100"));
    try std.testing.expectEqual(Verdict.forbidden, try sessionGate(member.installed(), true, web.req, web.res, "http://localhost:4100"));

    var admin: FakeAuth = .{ .actor = .{ .instance_admin = true } };
    try std.testing.expectEqual(Verdict{ .allow = .{ .instance_admin = true } }, try sessionGate(admin.installed(), true, web.req, web.res, "http://localhost:4100"));
}
