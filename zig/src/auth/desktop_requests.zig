const std = @import("std");
const builtin = @import("builtin");
const app_mod = @import("../app.zig");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const codes = @import("codes.zig");
const sessions = @import("sessions.zig");
const passkeys = @import("passkeys.zig");
const webauthn = @import("webauthn.zig");

const App = app_mod.App;
const Allocator = std.mem.Allocator;

pub const request_id_len = std.base64.url_safe_no_pad.Encoder.calcSize(32);
pub const request_ttl_ms: i64 = 5 * 60 * 1000;
pub const max_active_requests: i64 = 1000;
pub const approval_ttl_ms: i64 = 60 * 1000;

pub const Purpose = enum { login, step_up };
pub const Error = sessions.Error || Allocator.Error || error{
    InvalidInput,
    ExistingSession,
    Forbidden,
    Capacity,
    Unavailable,
    Conflict,
};

pub const CreateInput = struct {
    origin: []const u8,
    purpose: Purpose,
    callback_uri: []const u8,
    state: []const u8,
    code_challenge: []const u8,
    target_session_id: ?[]const u8 = null,
    native_cookie: ?[]const u8 = null,
    now_for_test: ?i64 = null,
};

pub const Created = struct {
    request_id: [request_id_len]u8,
    authorization_url: []const u8,
    expires_at: i64,
};

pub const Description = struct {
    purpose: Purpose,
    expires_at: i64,
};

pub const Decision = union(enum) {
    unavailable,
    pending: Purpose,
    conflict,
};

pub const Denied = struct {
    state: []u8,
    callback_uri: []u8,
};

const CreateArgs = struct {
    io: std.Io,
    alloc: Allocator,
    input: CreateInput,
    request_id: [request_id_len]u8,
    authorization_url: []const u8,
};

const ClockArgs = struct { io: std.Io, now_for_test: ?i64 };
const DescriptionArgs = struct { io: std.Io, origin: []const u8, request_id: []const u8, now_for_test: ?i64 };

fn now(io: std.Io, override: ?i64) i64 {
    return if (builtin.is_test) override orelse ids.nowMs(io) else ids.nowMs(io);
}

pub fn validBase64Url(value: []const u8) bool {
    if (value.len != request_id_len) return false;
    for (value) |char| if (!(std.ascii.isAlphanumeric(char) or char == '-' or char == '_')) return false;
    return std.mem.indexOfScalar(u8, "AEIMQUYcgkosw048", value[value.len - 1]) != null;
}

fn numericIpv4Candidate(host: []const u8) bool {
    var value = host;
    if (std.mem.endsWith(u8, value, ".")) value = value[0 .. value.len - 1];
    if (value.len == 0) return false;
    const last_dot = std.mem.lastIndexOfScalar(u8, value, '.') orelse 0;
    const last = if (last_dot == 0 and value[0] != '.') value else value[last_dot + 1 ..];
    if (last.len == 0) return false;
    if (last.len >= 2 and (std.mem.startsWith(u8, last, "0x") or std.mem.startsWith(u8, last, "0X"))) {
        if (last.len == 2) return true;
        for (last[2..]) |char| if (!std.ascii.isHex(char)) return false;
        return true;
    }
    for (last) |char| if (!std.ascii.isDigit(char)) return false;
    return true;
}

fn canonicalIpv4(host: []const u8) bool {
    var labels = std.mem.splitScalar(u8, host, '.');
    var count: usize = 0;
    while (labels.next()) |label| {
        if (count == 4 or label.len == 0 or label.len > 3 or (label.len > 1 and label[0] == '0')) return false;
        count += 1;
        for (label) |char| if (!std.ascii.isDigit(char)) return false;
        const octet = std.fmt.parseInt(u16, label, 10) catch return false;
        if (octet > 255) return false;
    }
    return count == 4;
}

fn canonicalIpv6(host: []const u8) bool {
    if (host.len < 4 or host[0] != '[' or host[host.len - 1] != ']') return false;
    const text = host[1 .. host.len - 1];
    if (std.mem.startsWith(u8, text, "::ffff:")) {
        const groups = text[7..];
        var parts = std.mem.splitScalar(u8, groups, ':');
        const first = parts.next() orelse return false;
        const second = parts.next() orelse return false;
        if (parts.next() != null or !canonicalHextet(first) or !canonicalHextet(second)) return false;
        _ = std.fmt.parseInt(u16, first, 16) catch return false;
        _ = std.fmt.parseInt(u16, second, 16) catch return false;
        return true;
    }
    const address = std.Io.net.IpAddress.parseIp6(text, 0) catch return false;
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    address.ip6.format(&writer) catch return false;
    const formatted = writer.buffered();
    return std.mem.endsWith(u8, formatted, "]:0") and std.mem.eql(u8, host, formatted[0 .. formatted.len - ":0".len]);
}

fn canonicalHextet(value: []const u8) bool {
    if (value.len == 0 or value.len > 4 or (value.len > 1 and value[0] == '0')) return false;
    for (value) |char| if (!(std.ascii.isDigit(char) or (char >= 'a' and char <= 'f'))) return false;
    return true;
}

fn canonicalHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (host[0] == '[') return canonicalIpv6(host);
    if (numericIpv4Candidate(host)) return canonicalIpv4(host);
    for (host) |char| if (std.ascii.isUpper(char)) return false;
    std.Io.net.HostName.validate(host) catch return false;
    return true;
}

pub fn canonicalOrigin(origin: []const u8) ?[]const u8 {
    const parsed = std.Uri.parse(origin) catch return null;
    if (parsed.user != null or parsed.password != null or parsed.query != null or parsed.fragment != null or !parsed.path.isEmpty()) return null;
    const host_component = parsed.host orelse return null;
    const host = switch (host_component) {
        .raw => |raw| raw,
        .percent_encoded => |encoded| if (std.mem.indexOfScalar(u8, encoded, '%') == null) encoded else return null,
    };
    if (!canonicalHost(host)) return null;
    const scheme = if (std.mem.eql(u8, parsed.scheme, "https")) "https" else if (std.mem.eql(u8, parsed.scheme, "http") and std.mem.eql(u8, host, "localhost")) "http" else return null;
    if (parsed.port) |port| {
        if ((std.mem.eql(u8, scheme, "https") and port == 443) or (std.mem.eql(u8, scheme, "http") and port == 80)) return null;
    }
    var buf: [512]u8 = undefined;
    const expected = if (parsed.port) |port|
        std.fmt.bufPrint(&buf, "{s}://{s}:{d}", .{ scheme, host, port }) catch return null
    else
        std.fmt.bufPrint(&buf, "{s}://{s}", .{ scheme, host }) catch return null;
    if (!std.mem.eql(u8, origin, expected)) return null;
    return host;
}

fn backendMatchesLoopback(host: []const u8, loopback: []const u8) bool {
    if (std.mem.eql(u8, loopback, "127.0.0.1")) {
        const address = std.Io.net.IpAddress.parseIp4(host, 0) catch return false;
        return std.mem.eql(u8, &address.ip4.bytes, &.{ 127, 0, 0, 1 });
    }
    if (host.len < 2 or host[0] != '[' or host[host.len - 1] != ']') return false;
    const address = std.Io.net.IpAddress.parseIp6(host[1 .. host.len - 1], 0) catch return false;
    const loopback_bytes = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    return std.mem.eql(u8, &address.ip6.bytes, &loopback_bytes);
}

pub fn callbackAllowed(origin: []const u8, callback_uri: []const u8) bool {
    const backend_host = canonicalOrigin(origin) orelse return false;
    const loopback: []const u8 = if (std.mem.startsWith(u8, callback_uri, "http://127.0.0.1:")) "127.0.0.1" else if (std.mem.startsWith(u8, callback_uri, "http://[::1]:")) "[::1]" else return false;
    const suffix = callback_uri["http://".len + loopback.len + 1 ..];
    const slash = std.mem.indexOfScalar(u8, suffix, '/') orelse return false;
    const port_text = suffix[0..slash];
    if (!std.mem.eql(u8, suffix[slash..], "/desktop/callback") or port_text.len == 0) return false;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return false;
    if (port < 1024 or port > 65535) return false;
    var canonical_port: [5]u8 = undefined;
    const canonical = std.fmt.bufPrint(&canonical_port, "{d}", .{port}) catch return false;
    if (!std.mem.eql(u8, canonical, port_text)) return false;
    return !backendMatchesLoopback(backend_host, loopback);
}

const ActiveSession = struct { user_id: []u8, token_hash: [64]u8, method: sessions.Method };

fn activeSession(db: sqlite.Db, alloc: Allocator, id: []const u8, transaction_now: i64) Error!?ActiveSession {
    const stmt = try db.prepare("SELECT user_id, token_hash, method FROM sessions WHERE id = ? AND method != 'mobile' AND revoked_at IS NULL AND expires_at > ?");
    defer stmt.finalize();
    try stmt.bindText(1, id);
    try stmt.bindInt(2, transaction_now);
    if (!try stmt.step()) return null;
    const user_id = try stmt.textAlloc(alloc, 0) orelse return error.CorruptRow;
    errdefer alloc.free(user_id);
    const stored_hash = (try stmt.text(1)) orelse return error.CorruptRow;
    if (stored_hash.len != 64) return error.CorruptRow;
    var hash: [64]u8 = undefined;
    @memcpy(&hash, stored_hash);
    const method_text = (try stmt.text(2)) orelse return error.CorruptRow;
    const method = std.meta.stringToEnum(sessions.Method, method_text) orelse return error.CorruptRow;
    return .{ .user_id = user_id, .token_hash = hash, .method = method };
}

fn prune(db: sqlite.Db, transaction_now: i64) Error!i64 {
    const stmt = try db.prepare("DELETE FROM desktop_authorizations WHERE expires_at <= ? RETURNING id");
    defer stmt.finalize();
    try stmt.bindInt(1, transaction_now);
    var removed: i64 = 0;
    while (try stmt.step()) removed += 1;
    return removed;
}

fn createLocked(db: sqlite.Db, args: CreateArgs) Error!Created {
    const transaction_now = now(args.io, args.input.now_for_test);
    const expires_at = transaction_now + request_ttl_ms;
    _ = try prune(db, transaction_now);
    const count_stmt = try db.prepare("SELECT count(*) FROM desktop_authorizations");
    defer count_stmt.finalize();
    if (!try count_stmt.step()) return error.Unavailable;
    if (count_stmt.int(0) >= max_active_requests) return error.Capacity;
    if (args.input.purpose == .step_up) {
        const target_id = args.input.target_session_id orelse return error.InvalidInput;
        const cookie = args.input.native_cookie orelse return error.InvalidInput;
        const target = (try activeSession(db, args.alloc, target_id, transaction_now)) orelse return error.Forbidden;
        defer args.alloc.free(target.user_id);
        const cookie_hash = sessions.tokenHash(cookie);
        if (!std.crypto.timing_safe.eql([64]u8, target.token_hash, cookie_hash)) return error.Forbidden;
    }
    const insert = try db.prepare(
        \\INSERT INTO desktop_authorizations
        \\ (id, origin, purpose, callback_uri, state, code_challenge, target_session_id,
        \\  browser_session_id, created_at, expires_at, status)
        \\VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, 'pending')
    );
    defer insert.finalize();
    try insert.bindText(1, &args.request_id);
    try insert.bindText(2, args.input.origin);
    try insert.bindText(3, @tagName(args.input.purpose));
    try insert.bindText(4, args.input.callback_uri);
    try insert.bindText(5, args.input.state);
    try insert.bindText(6, args.input.code_challenge);
    if (args.input.target_session_id) |target_id| try insert.bindText(7, target_id) else try insert.bindNull(7);
    try insert.bindInt(8, transaction_now);
    try insert.bindInt(9, expires_at);
    _ = try insert.step();
    return .{ .request_id = args.request_id, .authorization_url = args.authorization_url, .expires_at = expires_at };
}

fn createTx(db: sqlite.Db, args: CreateArgs) Error!Created {
    return createLocked(db, args);
}

pub fn create(app: *App, alloc: Allocator, input: CreateInput) Error!Created {
    if (!callbackAllowed(input.origin, input.callback_uri) or !validBase64Url(input.state) or !validBase64Url(input.code_challenge)) return error.InvalidInput;
    switch (input.purpose) {
        .login => if (input.target_session_id != null or input.native_cookie != null) return error.ExistingSession,
        .step_up => if (input.target_session_id == null or input.native_cookie == null) return error.InvalidInput,
    }
    const request_id = try sessions.newToken(app.io);
    const authorization_url = try std.fmt.allocPrint(alloc, "{s}/#/desktop/authorize/{s}", .{ input.origin, &request_id });
    errdefer alloc.free(authorization_url);
    return codes.runTx(app, CreateArgs{ .io = app.io, .alloc = alloc, .input = input, .request_id = request_id, .authorization_url = authorization_url }, createTx);
}

pub fn pendingDescription(app: *App, origin: []const u8, request_id: []const u8, now_for_test: ?i64) Error!?Description {
    if (canonicalOrigin(origin) == null or !validBase64Url(request_id)) return null;
    return codes.runTx(app, DescriptionArgs{ .io = app.io, .origin = origin, .request_id = request_id, .now_for_test = now_for_test }, struct {
        fn call(db: sqlite.Db, args: DescriptionArgs) Error!?Description {
            const transaction_now = now(args.io, args.now_for_test);
            const stmt = try db.prepare("SELECT purpose, expires_at FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?");
            defer stmt.finalize();
            try stmt.bindText(1, args.request_id);
            try stmt.bindText(2, args.origin);
            try stmt.bindInt(3, transaction_now);
            if (!try stmt.step()) return null;
            const purpose_text = (try stmt.text(0)) orelse return error.CorruptRow;
            return .{ .purpose = std.meta.stringToEnum(Purpose, purpose_text) orelse return error.CorruptRow, .expires_at = stmt.int(1) };
        }
    }.call);
}

const DecisionArgs = struct { io: std.Io, alloc: Allocator, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, now_for_test: ?i64 };

fn decisionLocked(db: sqlite.Db, args: DecisionArgs, transaction_now: i64) Error!Decision {
    const pending = try db.prepare("SELECT purpose FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?");
    defer pending.finalize();
    try pending.bindText(1, args.request_id);
    try pending.bindText(2, args.origin);
    try pending.bindInt(3, transaction_now);
    if (try pending.step()) {
        const purpose_text = (try pending.text(0)) orelse return error.CorruptRow;
        return .{ .pending = std.meta.stringToEnum(Purpose, purpose_text) orelse return error.CorruptRow };
    }
    const approved = try db.prepare("SELECT purpose, target_session_id, browser_session_id FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'approved' AND expires_at > ?");
    defer approved.finalize();
    try approved.bindText(1, args.request_id);
    try approved.bindText(2, args.origin);
    try approved.bindInt(3, transaction_now);
    if (!try approved.step()) return .unavailable;
    const purpose_text = (try approved.text(0)) orelse return error.CorruptRow;
    const purpose = std.meta.stringToEnum(Purpose, purpose_text) orelse return error.CorruptRow;
    const approved_browser = (try approved.text(2)) orelse return .unavailable;
    if (!std.mem.eql(u8, approved_browser, args.browser_session_id)) return .unavailable;
    const browser = (try activeSession(db, args.alloc, args.browser_session_id, transaction_now)) orelse return .unavailable;
    defer args.alloc.free(browser.user_id);
    if (purpose == .step_up) {
        const target_id = (try approved.text(1)) orelse return .unavailable;
        const target = (try activeSession(db, args.alloc, target_id, transaction_now)) orelse return .unavailable;
        defer args.alloc.free(target.user_id);
        if (std.mem.eql(u8, target_id, args.browser_session_id) or !std.mem.eql(u8, target.user_id, browser.user_id)) return .unavailable;
    }
    return .conflict;
}

pub fn decisionPurpose(app: *App, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, now_for_test: ?i64) Error!Decision {
    if (canonicalOrigin(origin) == null or !validBase64Url(request_id)) return .unavailable;
    const Args = struct { decision: DecisionArgs };
    return codes.runTx(app, Args{ .decision = .{ .io = app.io, .alloc = app.gpa, .origin = origin, .request_id = request_id, .browser_session_id = browser_session_id, .now_for_test = now_for_test } }, struct {
        fn call(db: sqlite.Db, args: Args) Error!Decision {
            return decisionLocked(db, args.decision, now(args.decision.io, args.decision.now_for_test));
        }
    }.call);
}

const CallbackGuard = struct {
    alloc: Allocator,
    state: ?[]u8 = null,
    callback_uri: ?[]u8 = null,

    fn deinit(guard: *CallbackGuard) void {
        if (guard.state) |state| guard.alloc.free(state);
        if (guard.callback_uri) |callback_uri| guard.alloc.free(callback_uri);
    }

    fn disarm(guard: *CallbackGuard) void {
        guard.state = null;
        guard.callback_uri = null;
    }
};

const DenyArgs = struct { origin: []const u8, request_id: []const u8, browser_session_id: []const u8, io: std.Io, now_for_test: ?i64, alloc: Allocator, guard: *CallbackGuard };

fn denyLocked(db: sqlite.Db, args: DenyArgs) Error!?Denied {
    const transaction_now = now(args.io, args.now_for_test);
    const select = try db.prepare("SELECT purpose, state, callback_uri, target_session_id, browser_session_id FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?");
    defer select.finalize();
    try select.bindText(1, args.request_id);
    try select.bindText(2, args.origin);
    try select.bindInt(3, transaction_now);
    if (!try select.step()) {
        const decision = try decisionLocked(db, .{ .io = args.io, .alloc = args.alloc, .origin = args.origin, .request_id = args.request_id, .browser_session_id = args.browser_session_id, .now_for_test = args.now_for_test }, transaction_now);
        return if (decision == .conflict) error.Conflict else null;
    }
    const purpose_text = (try select.text(0)) orelse return error.CorruptRow;
    const purpose = std.meta.stringToEnum(Purpose, purpose_text) orelse return error.CorruptRow;
    const state = (try select.text(1)) orelse return error.CorruptRow;
    const callback_uri = (try select.text(2)) orelse return error.CorruptRow;
    if (!callbackAllowed(args.origin, callback_uri)) return null;
    const target_id = try select.text(3);
    const bound_browser = try select.text(4);
    const browser = (try activeSession(db, args.alloc, args.browser_session_id, transaction_now)) orelse return error.Forbidden;
    defer args.alloc.free(browser.user_id);
    if (purpose == .step_up) {
        const id = target_id orelse return error.Unavailable;
        if (bound_browser) |bound| if (!std.mem.eql(u8, bound, args.browser_session_id)) return error.Forbidden;
        const target = (try activeSession(db, args.alloc, id, transaction_now)) orelse return error.Forbidden;
        defer args.alloc.free(target.user_id);
        if (std.mem.eql(u8, id, args.browser_session_id) or !std.mem.eql(u8, target.user_id, browser.user_id)) return error.Forbidden;
    }
    const consume = try db.prepare("DELETE FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ? RETURNING id");
    defer consume.finalize();
    try consume.bindText(1, args.request_id);
    try consume.bindText(2, args.origin);
    try consume.bindInt(3, transaction_now);
    if (!try consume.step()) return error.Conflict;
    args.guard.state = try args.alloc.dupe(u8, state);
    args.guard.callback_uri = try args.alloc.dupe(u8, callback_uri);
    return .{ .state = args.guard.state.?, .callback_uri = args.guard.callback_uri.? };
}

pub fn deny(app: *App, alloc: Allocator, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, now_for_test: ?i64) Error!?Denied {
    if (canonicalOrigin(origin) == null or !validBase64Url(request_id)) return null;
    var guard: CallbackGuard = .{ .alloc = alloc };
    errdefer guard.deinit();
    const Args = struct { input: DenyArgs };
    const outcome = try codes.runTx(app, Args{ .input = .{ .origin = origin, .request_id = request_id, .browser_session_id = browser_session_id, .io = app.io, .now_for_test = now_for_test, .alloc = alloc, .guard = &guard } }, struct {
        fn call(db: sqlite.Db, args: Args) Error!?Denied {
            return denyLocked(db, args.input);
        }
    }.call);
    guard.disarm();
    return outcome;
}

const StepUpBinding = struct {
    request_id: []const u8,
    origin: []const u8,
    browser_session_id: []const u8,
    target_session_id: []const u8,
    challenge_id: []const u8,
    user_id: []const u8,
};

const ChallengeBindingArgs = struct { decision: DecisionArgs, challenge_id: []const u8 };

fn bindLocked(db: sqlite.Db, args: ChallengeBindingArgs) Error!void {
    const decision = args.decision;
    const transaction_now = now(decision.io, decision.now_for_test);
    const row = try pendingBinding(db, decision, transaction_now);
    defer row.finalize();
    const target_id = (try row.text(0)) orelse return error.Forbidden;
    if (try row.text(1)) |bound_browser| if (!std.mem.eql(u8, bound_browser, decision.browser_session_id)) return error.Forbidden;
    const user_id = try stepUpAccount(db, decision, target_id, transaction_now);
    defer decision.alloc.free(user_id);
    const challenge = try codes.prepared(db, "SELECT user_id FROM challenges WHERE id = ? AND purpose = 'step_up' AND expires_at > ?", &.{
        .{ .text = args.challenge_id }, .{ .int = transaction_now },
    });
    defer challenge.finalize();
    if (!try challenge.step()) return error.InvalidInput;
    const challenge_user = (try challenge.text(0)) orelse return error.Forbidden;
    if (!std.mem.eql(u8, user_id, challenge_user)) return error.Forbidden;
    const bound = try codes.touched(db,
        \\UPDATE desktop_authorizations SET challenge_id = ?, browser_session_id = COALESCE(browser_session_id, ?)
        \\WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?
        \\AND (browser_session_id IS NULL OR browser_session_id = ?)
        \\AND NOT EXISTS (SELECT 1 FROM desktop_authorizations WHERE challenge_id = ? AND id != ?) RETURNING id
    , &.{ .{ .text = args.challenge_id }, .{ .text = decision.browser_session_id }, .{ .text = decision.request_id }, .{ .text = decision.origin }, .{ .int = transaction_now }, .{ .text = decision.browser_session_id }, .{ .text = args.challenge_id }, .{ .text = decision.request_id } });
    if (bound != 1) return error.Conflict;
}

fn newDecision(app: *App, alloc: Allocator, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, now_for_test: ?i64) Error!DecisionArgs {
    if (canonicalOrigin(origin) == null or !validBase64Url(request_id)) return error.Unavailable;
    return .{ .io = app.io, .alloc = alloc, .origin = origin, .request_id = request_id, .browser_session_id = browser_session_id, .now_for_test = now_for_test };
}

pub fn bind(app: *App, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, challenge_id: []const u8, now_for_test: ?i64) Error!void {
    const decision = try newDecision(app, app.gpa, origin, request_id, browser_session_id, now_for_test);
    return codes.runTx(app, ChallengeBindingArgs{ .decision = decision, .challenge_id = challenge_id }, bindLocked);
}

fn pendingBinding(db: sqlite.Db, args: DecisionArgs, transaction_now: i64) Error!sqlite.Stmt {
    const row = try codes.prepared(db,
        \\SELECT target_session_id, browser_session_id, challenge_id
        \\FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?
    , &.{ .{ .text = args.request_id }, .{ .text = args.origin }, .{ .int = transaction_now } });
    errdefer row.finalize();
    if (!try row.step()) return error.Unavailable;
    return row;
}

fn stepUpAccount(db: sqlite.Db, args: DecisionArgs, target_id: []const u8, transaction_now: i64) Error![]u8 {
    if (std.mem.eql(u8, args.browser_session_id, target_id)) return error.Forbidden;
    const browser = (try activeSession(db, args.alloc, args.browser_session_id, transaction_now)) orelse return error.Forbidden;
    errdefer args.alloc.free(browser.user_id);
    const target = (try activeSession(db, args.alloc, target_id, transaction_now)) orelse return error.Forbidden;
    defer args.alloc.free(target.user_id);
    if (!std.mem.eql(u8, browser.user_id, target.user_id)) return error.Forbidden;
    return browser.user_id;
}

const CapturedStepUp = struct {
    binding: StepUpBinding,
    arena: std.heap.ArenaAllocator,

    fn deinit(captured: *CapturedStepUp) void {
        captured.arena.deinit();
    }
};

fn captureLocked(db: sqlite.Db, args: DecisionArgs) Error!StepUpBinding {
    const transaction_now = now(args.io, args.now_for_test);
    const row = try pendingBinding(db, args, transaction_now);
    defer row.finalize();
    const target_id = (try row.text(0)) orelse return error.InvalidInput;
    const challenge_id = (try row.text(2)) orelse return error.InvalidInput;
    const bound_browser = (try row.text(1)) orelse return error.Forbidden;
    if (!std.mem.eql(u8, bound_browser, args.browser_session_id)) return error.Forbidden;
    const user_id = try stepUpAccount(db, args, target_id, transaction_now);
    return .{
        .request_id = try args.alloc.dupe(u8, args.request_id),
        .origin = try args.alloc.dupe(u8, args.origin),
        .browser_session_id = try args.alloc.dupe(u8, bound_browser),
        .target_session_id = try args.alloc.dupe(u8, target_id),
        .challenge_id = try args.alloc.dupe(u8, challenge_id),
        .user_id = user_id,
    };
}

fn capture(app: *App, alloc: Allocator, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, now_for_test: ?i64) Error!CapturedStepUp {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const args = try newDecision(app, arena.allocator(), origin, request_id, browser_session_id, now_for_test);
    const binding = try codes.runTx(app, args, captureLocked);
    return .{ .binding = binding, .arena = arena };
}

fn verifyStepUp(app: *App, rp: passkeys.Rp, captured: *CapturedStepUp, challenge_id: []const u8, response: webauthn.Credential, now_for_test: ?i64) !passkeys.Outcome(VerifiedStepUp) {
    const binding = captured.binding;
    if (!std.mem.eql(u8, rp.origin, binding.origin) or !std.mem.eql(u8, challenge_id, binding.challenge_id)) return error.Conflict;
    return switch (try passkeys.verifyStepUpAssertion(app, captured.arena.allocator(), rp, binding.user_id, binding.challenge_id, response, if (builtin.is_test) now_for_test else null)) {
        .failed => |reason| .{ .failed = reason },
        .ok => .{ .ok = .{ .binding = binding, .verified_at = now(app.io, now_for_test) } },
    };
}

const VerifiedStepUp = struct {
    binding: StepUpBinding,
    verified_at: i64,
};

pub const Approved = struct {
    code: [request_id_len]u8,
    state: []u8,
    callback_uri: []u8,
    expires_at: i64,
};

const ApproveArgs = struct {
    decision: DecisionArgs,
    proof: ?VerifiedStepUp,
    code: [request_id_len]u8,
    guard: *CallbackGuard,
};

fn proofMatches(proof: VerifiedStepUp, binding: StepUpBinding, created_at: i64, transaction_now: i64) bool {
    return proof.verified_at >= created_at and proof.verified_at <= transaction_now and
        std.mem.eql(u8, proof.binding.request_id, binding.request_id) and
        std.mem.eql(u8, proof.binding.origin, binding.origin) and
        std.mem.eql(u8, proof.binding.browser_session_id, binding.browser_session_id) and
        std.mem.eql(u8, proof.binding.target_session_id, binding.target_session_id) and
        std.mem.eql(u8, proof.binding.challenge_id, binding.challenge_id) and
        std.mem.eql(u8, proof.binding.user_id, binding.user_id);
}

fn approvalProof(db: sqlite.Db, args: ApproveArgs, row: sqlite.Stmt, browser: ActiveSession, transaction_now: i64) Error!i64 {
    const decision = args.decision;
    const target_id = (try row.text(3)) orelse return error.Forbidden;
    const bound_browser = (try row.text(4)) orelse return error.Forbidden;
    const challenge_id = (try row.text(5)) orelse return error.Forbidden;
    if (!std.mem.eql(u8, bound_browser, decision.browser_session_id) or std.mem.eql(u8, target_id, bound_browser)) return error.Forbidden;
    const target = (try activeSession(db, decision.alloc, target_id, transaction_now)) orelse return error.Forbidden;
    defer decision.alloc.free(target.user_id);
    if (!std.mem.eql(u8, target.user_id, browser.user_id)) return error.Forbidden;
    const proof = args.proof orelse return error.InvalidInput;
    if (!proofMatches(proof, .{
        .request_id = decision.request_id,
        .origin = decision.origin,
        .browser_session_id = bound_browser,
        .target_session_id = target_id,
        .challenge_id = challenge_id,
        .user_id = browser.user_id,
    }, row.int(6), transaction_now)) return error.InvalidInput;
    if (try codes.exists(db, "SELECT id FROM challenges WHERE id = ?", &.{.{ .text = challenge_id }})) return error.InvalidInput;
    return proof.verified_at;
}

fn approveLocked(db: sqlite.Db, args: ApproveArgs) Error!Approved {
    const decision = args.decision;
    const transaction_now = now(decision.io, decision.now_for_test);
    const row = try codes.prepared(db,
        \\SELECT purpose, state, callback_uri, target_session_id, browser_session_id, challenge_id, created_at, expires_at
        \\FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?
    , &.{ .{ .text = decision.request_id }, .{ .text = decision.origin }, .{ .int = transaction_now } });
    defer row.finalize();
    if (!try row.step()) return if (try decisionLocked(db, decision, transaction_now) == .conflict) error.Conflict else error.Unavailable;
    const purpose = std.meta.stringToEnum(Purpose, (try row.text(0)) orelse return error.CorruptRow) orelse return error.CorruptRow;
    const state = (try row.text(1)) orelse return error.CorruptRow;
    const callback_uri = (try row.text(2)) orelse return error.CorruptRow;
    if (!callbackAllowed(decision.origin, callback_uri)) return error.Unavailable;
    const browser = (try activeSession(db, decision.alloc, decision.browser_session_id, transaction_now)) orelse return error.Forbidden;
    defer decision.alloc.free(browser.user_id);
    const verified_at: codes.Param = switch (purpose) {
        .login => if (args.proof == null) .none else return error.InvalidInput,
        .step_up => .{ .int = try approvalProof(db, args, row, browser, transaction_now) },
    };
    const expires_at = @min(row.int(7), transaction_now +| approval_ttl_ms);
    const hash = sessions.tokenHash(&args.code);
    const updated = try codes.touched(db,
        \\UPDATE desktop_authorizations SET browser_session_id = ?, code_hash = ?, verified_at = ?, expires_at = ?, status = 'approved'
        \\WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ? RETURNING id
    , &.{ .{ .text = decision.browser_session_id }, .{ .text = &hash }, verified_at, .{ .int = expires_at }, .{ .text = decision.request_id }, .{ .text = decision.origin }, .{ .int = transaction_now } });
    if (updated != 1) return error.Conflict;
    args.guard.state = try decision.alloc.dupe(u8, state);
    args.guard.callback_uri = try decision.alloc.dupe(u8, callback_uri);
    return .{ .code = args.code, .state = args.guard.state.?, .callback_uri = args.guard.callback_uri.?, .expires_at = expires_at };
}

fn approve(app: *App, alloc: Allocator, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, proof: ?VerifiedStepUp, now_for_test: ?i64) Error!Approved {
    if (canonicalOrigin(origin) == null or !validBase64Url(request_id)) return error.Unavailable;
    var guard: CallbackGuard = .{ .alloc = alloc };
    errdefer guard.deinit();
    const approved = try codes.runTx(app, ApproveArgs{
        .decision = .{ .io = app.io, .alloc = alloc, .origin = origin, .request_id = request_id, .browser_session_id = browser_session_id, .now_for_test = now_for_test },
        .proof = proof,
        .code = try sessions.newToken(app.io),
        .guard = &guard,
    }, approveLocked);
    return approved;
}

pub fn approveLogin(app: *App, alloc: Allocator, origin: []const u8, request_id: []const u8, browser_session_id: []const u8, now_for_test: ?i64) Error!Approved {
    return approve(app, alloc, origin, request_id, browser_session_id, null, now_for_test);
}

pub fn approveStepUp(app: *App, alloc: Allocator, rp: passkeys.Rp, request_id: []const u8, browser_session_id: []const u8, challenge_id: []const u8, response: webauthn.Credential, now_for_test: ?i64) !passkeys.Outcome(Approved) {
    var captured = try capture(app, alloc, rp.origin, request_id, browser_session_id, now_for_test);
    defer captured.deinit();
    return switch (try verifyStepUp(app, rp, &captured, challenge_id, response, now_for_test)) {
        .failed => |reason| .{ .failed = reason },
        .ok => |proof| .{ .ok = try approve(app, alloc, rp.origin, request_id, browser_session_id, proof, now_for_test) },
    };
}

pub const RedeemInput = struct {
    origin: []const u8,
    code: []const u8,
    code_verifier: []const u8,
    state: []const u8,
    callback_uri: []const u8,
    native_cookie: ?[]const u8 = null,
    user_agent: ?[]const u8 = null,
    now_for_test: ?i64 = null,
};

pub const Redeemed = union(enum) { login: sessions.Created, step_up };

const RedeemArgs = struct {
    io: std.Io,
    alloc: Allocator,
    input: RedeemInput,
    challenge: [request_id_len]u8,
    native_session: ?sessions.Created,
};

fn validVerifier(verifier: []const u8) bool {
    if (verifier.len < 43 or verifier.len > 128) return false;
    for (verifier) |char| if (!(std.ascii.isAlphanumeric(char) or char == '-' or char == '.' or char == '_' or char == '~')) return false;
    return true;
}

fn s256(verifier: []const u8) [request_id_len]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &hash, .{});
    var challenge: [request_id_len]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &hash);
    return challenge;
}

fn redeemLogin(db: sqlite.Db, args: RedeemArgs, browser: ActiveSession, transaction_now: i64) Error!Redeemed {
    const native = args.native_session orelse return error.ExistingSession;
    try sessions.insertRow(db, &.{
        .id = native.id,
        .hash = sessions.tokenHash(&native.token),
        .input = .{ .user_id = browser.user_id, .method = browser.method, .user_agent = args.input.user_agent },
        .now = transaction_now,
    });
    const updated = try codes.touched(db, "UPDATE sessions SET step_up_at = NULL WHERE id = ? RETURNING id", &.{.{ .text = &native.id }});
    if (updated != 1) return error.Unavailable;
    return .{ .login = native };
}

fn redeemStepUp(db: sqlite.Db, args: RedeemArgs, row: sqlite.Stmt, browser: ActiveSession, browser_id: []const u8, transaction_now: i64) Error!Redeemed {
    const target_id = (try row.text(6)) orelse return error.Unavailable;
    const cookie = args.input.native_cookie orelse return error.Unavailable;
    const target = (try activeSession(db, args.alloc, target_id, transaction_now)) orelse return error.Unavailable;
    defer args.alloc.free(target.user_id);
    if (std.mem.eql(u8, browser_id, target_id) or !std.mem.eql(u8, browser.user_id, target.user_id)) return error.Unavailable;
    const hash = sessions.tokenHash(cookie);
    if (!std.crypto.timing_safe.eql([64]u8, hash, target.token_hash)) return error.Unavailable;
    if (row.isNull(7)) return error.Unavailable;
    const verified_at = row.int(7);
    const updated = try codes.touched(db,
        \\UPDATE sessions SET step_up_at = CASE WHEN step_up_at IS NULL OR step_up_at < ? THEN ? ELSE step_up_at END
        \\WHERE id = ? AND token_hash = ? AND method != 'mobile' AND revoked_at IS NULL AND expires_at > ? RETURNING id
    , &.{ .{ .int = verified_at }, .{ .int = verified_at }, .{ .text = target_id }, .{ .text = &hash }, .{ .int = transaction_now } });
    if (updated != 1) return error.Unavailable;
    return .step_up;
}

fn redeemLocked(db: sqlite.Db, args: RedeemArgs) Error!Redeemed {
    const input = args.input;
    const transaction_now = now(args.io, input.now_for_test);
    const hash = sessions.tokenHash(input.code);
    const row = try codes.prepared(db,
        \\SELECT id, purpose, state, callback_uri, code_challenge, browser_session_id, target_session_id, verified_at
        \\FROM desktop_authorizations WHERE code_hash = ? AND origin = ? AND status = 'approved' AND expires_at > ?
    , &.{ .{ .text = &hash }, .{ .text = input.origin }, .{ .int = transaction_now } });
    defer row.finalize();
    if (!try row.step()) return error.Unavailable;
    const state = (try row.text(2)) orelse return error.CorruptRow;
    const callback_uri = (try row.text(3)) orelse return error.CorruptRow;
    const challenge = (try row.text(4)) orelse return error.CorruptRow;
    if (state.len != request_id_len or challenge.len != request_id_len) return error.CorruptRow;
    if (!std.crypto.timing_safe.eql([request_id_len]u8, state[0..request_id_len].*, input.state[0..request_id_len].*) or
        !std.crypto.timing_safe.eql([request_id_len]u8, challenge[0..request_id_len].*, args.challenge) or
        !std.mem.eql(u8, callback_uri, input.callback_uri)) return error.Unavailable;

    const browser_id = (try row.text(5)) orelse return error.Unavailable;
    const browser = (try activeSession(db, args.alloc, browser_id, transaction_now)) orelse return error.Unavailable;
    defer args.alloc.free(browser.user_id);
    const purpose = std.meta.stringToEnum(Purpose, (try row.text(1)) orelse return error.CorruptRow) orelse return error.CorruptRow;
    const redeemed = switch (purpose) {
        .login => try redeemLogin(db, args, browser, transaction_now),
        .step_up => try redeemStepUp(db, args, row, browser, browser_id, transaction_now),
    };
    const request_id = (try row.text(0)) orelse return error.CorruptRow;
    const removed = try codes.touched(db,
        \\DELETE FROM desktop_authorizations WHERE id = ? AND origin = ? AND status = 'approved' AND expires_at > ? RETURNING id
    , &.{ .{ .text = request_id }, .{ .text = input.origin }, .{ .int = transaction_now } });
    if (removed != 1) return error.Unavailable;
    return redeemed;
}

pub fn redeem(app: *App, alloc: Allocator, input: RedeemInput) Error!Redeemed {
    if (!callbackAllowed(input.origin, input.callback_uri) or !validBase64Url(input.code) or !validBase64Url(input.state) or !validVerifier(input.code_verifier)) return error.InvalidInput;
    const native_session: ?sessions.Created = if (input.native_cookie == null)
        .{ .id = ids.uuidV7(app.io), .token = try sessions.newToken(app.io) }
    else
        null;
    return codes.runTx(app, RedeemArgs{ .io = app.io, .alloc = alloc, .input = input, .challenge = s256(input.code_verifier), .native_session = native_session }, redeemLocked);
}

pub fn pruneExpired(app: *App, now_for_test: ?i64) Error!i64 {
    return codes.runTx(app, ClockArgs{ .io = app.io, .now_for_test = now_for_test }, struct {
        fn call(db: sqlite.Db, args: ClockArgs) Error!i64 {
            return prune(db, now(args.io, args.now_for_test));
        }
    }.call);
}

const testing = std.testing;
const Fixture = @import("fixture.zig").Fixture;
const test_now: i64 = 1_700_000_000_000;
const valid_state = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const valid_challenge = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBE";
const loopback_callback = "http://127.0.0.1:49152/desktop/callback";
const test_origin = "https://harness.example.com";

fn testFixture(user_ids: []const []const u8) !*Fixture {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    errdefer fixture.destroy();
    for (user_ids) |user_id| try fixture.addUser(user_id, false);
    return fixture;
}

fn createInput(purpose: Purpose) CreateInput {
    return .{
        .origin = test_origin,
        .purpose = purpose,
        .callback_uri = loopback_callback,
        .state = valid_state,
        .code_challenge = valid_challenge,
        .now_for_test = test_now,
    };
}

test "desktop requests: login creation returns random canonical id and stores only pending protocol state" {
    const fixture = try testFixture(&.{"u1"});
    defer fixture.destroy();
    const first = try create(&fixture.app, testing.allocator, createInput(.login));
    const second = try create(&fixture.app, testing.allocator, createInput(.login));
    defer testing.allocator.free(first.authorization_url);
    defer testing.allocator.free(second.authorization_url);
    try testing.expect(validBase64Url(&first.request_id));
    try testing.expect(validBase64Url(&second.request_id));
    try testing.expect(!std.mem.eql(u8, &first.request_id, &second.request_id));
    try testing.expectEqualStrings("https://harness.example.com/#/desktop/authorize/", first.authorization_url[0.."https://harness.example.com/#/desktop/authorize/".len]);
    try testing.expect(std.mem.endsWith(u8, first.authorization_url, &first.request_id));
    try testing.expectEqual(test_now + request_ttl_ms, first.expires_at);
    const description = (try pendingDescription(&fixture.app, test_origin, &first.request_id, test_now)).?;
    try testing.expectEqual(Purpose.login, description.purpose);
    try testing.expectEqual(first.expires_at, description.expires_at);
    try testing.expectEqual(Decision{ .pending = .login }, try decisionPurpose(&fixture.app, test_origin, &first.request_id, "browser-session", test_now));
    try testing.expect(try pendingDescription(&fixture.app, "https://other.example.com", &first.request_id, test_now) == null);
    try testing.expectEqual(Decision.unavailable, try decisionPurpose(&fixture.app, "https://other.example.com", &first.request_id, "browser-session", test_now));
    try testing.expect(try deny(&fixture.app, testing.allocator, "https://other.example.com", &first.request_id, "browser-session", test_now) == null);
    try testing.expect(try deny(&fixture.app, testing.allocator, test_origin, valid_state, "browser-session", test_now) == null);
    const stored = try fixture.db.prepare("SELECT status, code_hash, target_session_id, browser_session_id FROM desktop_authorizations WHERE id = ?");
    defer stored.finalize();
    try stored.bindText(1, &first.request_id);
    try testing.expect(try stored.step());
    try testing.expectEqualStrings("pending", (try stored.text(0)).?);
    try testing.expect(stored.isNull(1) and stored.isNull(2) and stored.isNull(3));
}

test "desktop requests: step-up creation checks exact live target cookie and denial binds same-account browser" {
    const fixture = try testFixture(&.{ "u1", "u2" });
    defer fixture.destroy();
    const target = try sessions.create(&fixture.app, .{ .user_id = "u1", .method = .passkey, .user_agent = null }, test_now);
    const peer = try sessions.create(&fixture.app, .{ .user_id = "u1", .method = .passkey, .user_agent = null }, test_now);
    const other_peer = try sessions.create(&fixture.app, .{ .user_id = "u1", .method = .passkey, .user_agent = null }, test_now);
    const stranger = try sessions.create(&fixture.app, .{ .user_id = "u2", .method = .passkey, .user_agent = null }, test_now);
    var input = createInput(.step_up);
    input.target_session_id = &target.id;
    input.native_cookie = &target.token;
    const pending = try create(&fixture.app, testing.allocator, input);
    defer testing.allocator.free(pending.authorization_url);
    const binding = try fixture.db.prepare("UPDATE desktop_authorizations SET browser_session_id = ? WHERE id = ?");
    defer binding.finalize();
    try binding.bindText(1, &peer.id);
    try binding.bindText(2, &pending.request_id);
    _ = try binding.step();
    try testing.expectError(error.Forbidden, deny(&fixture.app, testing.allocator, test_origin, &pending.request_id, &other_peer.id, test_now));
    try testing.expectError(error.Forbidden, create(&fixture.app, testing.allocator, blk: {
        var wrong = input;
        wrong.native_cookie = &peer.token;
        break :blk wrong;
    }));
    try testing.expectError(error.Forbidden, deny(&fixture.app, testing.allocator, test_origin, &pending.request_id, &stranger.id, test_now));
    try testing.expectError(error.Forbidden, deny(&fixture.app, testing.allocator, test_origin, &pending.request_id, &target.id, test_now));
    try testing.expect(try deny(&fixture.app, testing.allocator, "https://other.example.com", &pending.request_id, &peer.id, test_now) == null);
    const denied = (try deny(&fixture.app, testing.allocator, test_origin, &pending.request_id, &peer.id, test_now)).?;
    defer testing.allocator.free(denied.state);
    defer testing.allocator.free(denied.callback_uri);
    try testing.expectEqualStrings(valid_state, denied.state);
    try testing.expectEqualStrings(loopback_callback, denied.callback_uri);
    try testing.expect(try deny(&fixture.app, testing.allocator, test_origin, &pending.request_id, &peer.id, test_now) == null);
    try testing.expect(try pendingDescription(&fixture.app, test_origin, &pending.request_id, test_now) == null);

    var expired_target_input = createInput(.step_up);
    expired_target_input.target_session_id = &target.id;
    expired_target_input.native_cookie = &target.token;
    const expired_target_request = try create(&fixture.app, testing.allocator, expired_target_input);
    defer testing.allocator.free(expired_target_request.authorization_url);
    const expire = try fixture.db.prepare("UPDATE sessions SET expires_at = ? WHERE id = ?");
    defer expire.finalize();
    try expire.bindInt(1, test_now);
    try expire.bindText(2, &target.id);
    _ = try expire.step();
    try testing.expectError(error.Forbidden, deny(&fixture.app, testing.allocator, test_origin, &expired_target_request.request_id, &peer.id, test_now));
}

test "desktop requests: pending request expires exclusively and pruning removes it" {
    const fixture = try testFixture(&.{});
    defer fixture.destroy();
    const pending = try create(&fixture.app, testing.allocator, createInput(.login));
    defer testing.allocator.free(pending.authorization_url);
    try testing.expect(try pendingDescription(&fixture.app, test_origin, &pending.request_id, pending.expires_at - 1) != null);
    try testing.expect(try pendingDescription(&fixture.app, test_origin, &pending.request_id, pending.expires_at) == null);
    try testing.expectEqual(@as(i64, 1), try pruneExpired(&fixture.app, pending.expires_at));
    try testing.expect(try pendingDescription(&fixture.app, test_origin, &pending.request_id, pending.expires_at - 1) == null);
}

test "desktop requests: creation prunes expired rows and enforces the global active cap" {
    const fixture = try testFixture(&.{});
    defer fixture.destroy();
    try fixture.db.transaction({}, struct {
        fn insert(_: void, db: sqlite.Db) sqlite.Error!void {
            const statement = try db.prepare(
                \\INSERT INTO desktop_authorizations
                \\ (id, origin, purpose, callback_uri, state, code_challenge, target_session_id,
                \\  browser_session_id, created_at, expires_at, status)
                \\VALUES (?, ?, 'login', ?, ?, ?, NULL, NULL, ?, ?, 'pending')
            );
            defer statement.finalize();
            var raw: [2]u8 = .{ 0, 0 };
            var short_id: [3]u8 = undefined;
            for (0..max_active_requests) |index| {
                raw = .{ @truncate(index >> 8), @truncate(index) };
                _ = std.base64.url_safe_no_pad.Encoder.encode(&short_id, &raw);
                var request_id: [request_id_len]u8 = undefined;
                @memset(request_id[0..40], 'A');
                @memcpy(request_id[40..], &short_id);
                try statement.bindText(1, &request_id);
                try statement.bindText(2, "https://another.example.com");
                try statement.bindText(3, loopback_callback);
                try statement.bindText(4, valid_state);
                try statement.bindText(5, valid_challenge);
                try statement.bindInt(6, if (index == 0) test_now - 1 else test_now);
                try statement.bindInt(7, if (index == 0) test_now else test_now + request_ttl_ms);
                _ = try statement.step();
                try statement.reset();
                statement.clearBindings();
            }
        }
    }.insert);
    const expires_at_boundary = try fixture.db.prepare("SELECT count(*) FROM desktop_authorizations WHERE expires_at = ?");
    defer expires_at_boundary.finalize();
    try expires_at_boundary.bindInt(1, test_now);
    try testing.expect(try expires_at_boundary.step());
    try testing.expectEqual(@as(i64, 1), expires_at_boundary.int(0));
    const created = try create(&fixture.app, testing.allocator, createInput(.login));
    defer testing.allocator.free(created.authorization_url);
    const after_prune = try fixture.db.prepare("SELECT count(*) FROM desktop_authorizations WHERE expires_at <= ?");
    defer after_prune.finalize();
    try after_prune.bindInt(1, test_now);
    try testing.expect(try after_prune.step());
    try testing.expectEqual(@as(i64, 0), after_prune.int(0));
    try testing.expectError(error.Capacity, create(&fixture.app, testing.allocator, createInput(.login)));
}

test "desktop requests: allocation failure rolls back denial and commit failure frees create URL" {
    const fixture = try testFixture(&.{"u1"});
    defer fixture.destroy();
    const browser = try sessions.create(&fixture.app, .{ .user_id = "u1", .method = .passkey, .user_agent = null }, test_now);
    const pending = try create(&fixture.app, testing.allocator, createInput(.login));
    defer testing.allocator.free(pending.authorization_url);
    var deny_failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, deny(&fixture.app, deny_failing.allocator(), test_origin, &pending.request_id, &browser.id, test_now));
    try testing.expectEqual(deny_failing.allocations, deny_failing.deallocations);
    try testing.expect(try pendingDescription(&fixture.app, test_origin, &pending.request_id, test_now) != null);

    try fixture.db.exec(
        \\CREATE TABLE desktop_commit_guard (user_id TEXT NOT NULL REFERENCES users(id) DEFERRABLE INITIALLY DEFERRED) STRICT;
        \\CREATE TRIGGER desktop_commit_failure AFTER INSERT ON desktop_authorizations BEGIN
        \\  INSERT INTO desktop_commit_guard VALUES ('missing-user');
        \\END;
    );
    var create_failing = testing.FailingAllocator.init(testing.allocator, .{});
    try testing.expectError(error.Constraint, create(&fixture.app, create_failing.allocator(), createInput(.login)));
    try testing.expectEqual(create_failing.allocations, create_failing.deallocations);
    const count = try fixture.db.prepare("SELECT count(*) FROM desktop_authorizations");
    defer count.finalize();
    try testing.expect(try count.step());
    try testing.expectEqual(@as(i64, 1), count.int(0));
}

test "desktop requests: decided request conflicts only for its approving live browser and origin" {
    const fixture = try testFixture(&.{"u1"});
    defer fixture.destroy();
    const browser = try sessions.create(&fixture.app, .{ .user_id = "u1", .method = .passkey, .user_agent = null }, test_now);
    const pending = try create(&fixture.app, testing.allocator, createInput(.login));
    defer testing.allocator.free(pending.authorization_url);
    const stmt = try fixture.db.prepare("UPDATE desktop_authorizations SET status = 'approved', browser_session_id = ?, code_hash = ? WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, &browser.id);
    try stmt.bindText(2, "0000000000000000000000000000000000000000000000000000000000000000");
    try stmt.bindText(3, &pending.request_id);
    _ = try stmt.step();
    try testing.expectEqual(Decision.conflict, try decisionPurpose(&fixture.app, test_origin, &pending.request_id, &browser.id, test_now));
    try testing.expectEqual(Decision.unavailable, try decisionPurpose(&fixture.app, test_origin, &pending.request_id, "another-session", test_now));
    try testing.expectEqual(Decision.unavailable, try decisionPurpose(&fixture.app, "https://other.example.com", &pending.request_id, &browser.id, test_now));
}

test "desktop requests: callback and PKCE values use exact canonical input validation" {
    try testing.expect(callbackAllowed(test_origin, loopback_callback));
    try testing.expect(callbackAllowed("http://localhost:4100", "http://[::1]:49152/desktop/callback"));
    for ([_][]const u8{
        "http://localhost:49152/desktop/callback",
        "http://127.0.0.1:049152/desktop/callback",
        "http://127.0.0.1:80/desktop/callback",
        "http://127.0.0.1:65536/desktop/callback",
        "http://127.0.0.1:49152/desktop/callback/",
        "http://127.0.0.1:49152/desktop/%63allback",
        "http://127.0.0.1:49152/desktop/../desktop/callback",
        "http://127.0.0.1:49152\\@evil.test/desktop/callback",
        "http://user@127.0.0.1:49152/desktop/callback",
        "http://127.0.0.1:49152/desktop/callback?x=1",
        "http://127.0.0.1:49152/desktop/callback#x",
        "http://2130706433:49152/desktop/callback",
        "http://127.0.0.1:49152/desktop/callback ",
    }) |callback| try testing.expect(!callbackAllowed(test_origin, callback));
    try testing.expect(!callbackAllowed("https://127.0.0.1", loopback_callback));
    for ([_][]const u8{ "https://2130706433", "https://127.1", "https://0177.0.0.1", "https://0x7f000001", "https://127.0.0.1." }) |origin| try testing.expect(!callbackAllowed(origin, loopback_callback));
    try testing.expect(!callbackAllowed("https://[::1]", "http://[::1]:49152/desktop/callback"));
    try testing.expect(!callbackAllowed("https://[0:0:0:0:0:0:0:1]", "http://[::1]:49152/desktop/callback"));
    try testing.expect(canonicalOrigin("https://harness.example.com") != null);
    try testing.expect(canonicalOrigin("http://localhost:4100") != null);
    try testing.expect(canonicalOrigin("https://192.0.2.1") != null);
    try testing.expect(canonicalOrigin("https://[2001:db8::1]") != null);
    try testing.expect(canonicalOrigin("https://[::ffff:7f00:1]") != null);
    try testing.expect(canonicalIpv4("1.2.3.4"));
    try testing.expect(!canonicalIpv4("+1.2.3.4"));
    try testing.expect(!canonicalIpv4("1_2.3.4"));
    try testing.expect(canonicalOrigin("https://0xg") != null);
    try testing.expect(canonicalOrigin("https://sub.0xg") != null);
    try testing.expect(callbackAllowed("https://[2001:db8::1]", "http://[::1]:49152/desktop/callback"));
    for ([_][]const u8{ "http://example.test", "https://HARNESS.example.com", "https://user@example.test", "https://example.test/", "https://example.test?x=1", "https://example.test:443", "https://2130706433", "https://127.1", "https://0x7f000001", "https://0x", "https://foo.0x", "https://127.0.0.1.", "https://[2001:0db8:0:0:0:0:0:1]", "https://[0:0:0:0:0:ffff:7f00:1]", "https://[::ffff:127.0.0.1]", "https://[::ffff:07f00:1]" }) |origin| try testing.expect(canonicalOrigin(origin) == null);
    try testing.expect(validBase64Url(valid_state));
    try testing.expect(!validBase64Url("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="));
    try testing.expect(!validBase64Url("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB"));
}

test "desktop requests: approval and redemption preserve exact binding and consume only successful grants" {
    const fixture = try testFixture(&.{"u1"});
    defer fixture.destroy();
    const browser = try sessions.create(&fixture.app, .{ .user_id = "u1", .method = .recovery, .user_agent = null }, test_now);
    const verifier = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~";
    const challenge = s256(verifier);
    var input = createInput(.login);
    input.code_challenge = &challenge;
    const pending = try create(&fixture.app, testing.allocator, input);
    defer testing.allocator.free(pending.authorization_url);
    const approved = try approve(&fixture.app, testing.allocator, test_origin, &pending.request_id, &browser.id, null, test_now);
    defer testing.allocator.free(approved.state);
    defer testing.allocator.free(approved.callback_uri);
    try testing.expectEqual(test_now + approval_ttl_ms, approved.expires_at);
    try testing.expectError(error.Conflict, approve(&fixture.app, testing.allocator, test_origin, &pending.request_id, &browser.id, null, test_now));

    var redemption: RedeemInput = .{
        .origin = test_origin,
        .code = &approved.code,
        .code_verifier = verifier,
        .state = valid_challenge,
        .callback_uri = loopback_callback,
        .now_for_test = test_now,
    };
    try testing.expectError(error.Unavailable, redeem(&fixture.app, testing.allocator, redemption));
    redemption.state = approved.state;
    redemption.code_verifier = verifier[1..];
    try testing.expectError(error.Unavailable, redeem(&fixture.app, testing.allocator, redemption));
    redemption.code_verifier = verifier;
    redemption.now_for_test = approved.expires_at;
    try testing.expectError(error.Unavailable, redeem(&fixture.app, testing.allocator, redemption));
    redemption.now_for_test = test_now;
    const db = fixture.db;
    try db.exec("CREATE TRIGGER test_keep_grant BEFORE DELETE ON desktop_authorizations BEGIN SELECT RAISE(IGNORE); END");
    try testing.expectError(error.Unavailable, redeem(&fixture.app, testing.allocator, redemption));
    try testing.expect(!try codes.exists(db, "SELECT id FROM sessions WHERE id != ?", &.{.{ .text = &browser.id }}));
    try db.exec("DROP TRIGGER test_keep_grant");
    const native = (try redeem(&fixture.app, testing.allocator, redemption)).login;
    const native_session = (try sessions.lookup(&fixture.app, testing.allocator, &native.token, test_now)).?;
    defer testing.allocator.free(native_session.id);
    defer testing.allocator.free(native_session.user_id);
    try testing.expectEqual(sessions.Method.recovery, native_session.method);
    try testing.expectEqual(@as(?i64, null), native_session.step_up_at);
    try testing.expectError(error.Unavailable, redeem(&fixture.app, testing.allocator, redemption));

    input.purpose = .step_up;
    input.target_session_id = &native.id;
    input.native_cookie = &native.token;
    const step_up = try create(&fixture.app, testing.allocator, input);
    defer testing.allocator.free(step_up.authorization_url);
    var proof: VerifiedStepUp = .{
        .binding = .{
            .request_id = &step_up.request_id,
            .origin = test_origin,
            .browser_session_id = &browser.id,
            .target_session_id = &native.id,
            .challenge_id = "fixture-consumed-challenge",
            .user_id = "u1",
        },
        .verified_at = test_now + 1,
    };
    try codes.execute(db, "UPDATE desktop_authorizations SET browser_session_id = ?, challenge_id = ? WHERE id = ?", &.{
        .{ .text = &browser.id }, .{ .text = proof.binding.challenge_id }, .{ .text = &step_up.request_id },
    });
    try testing.expectError(error.InvalidInput, approve(&fixture.app, testing.allocator, test_origin, &step_up.request_id, &browser.id, proof, test_now));
    proof.binding.challenge_id = "fixture-replaced-challenge";
    try testing.expectError(error.InvalidInput, approve(&fixture.app, testing.allocator, test_origin, &step_up.request_id, &browser.id, proof, test_now + 1));
    proof.binding.challenge_id = "fixture-consumed-challenge";
    const approved_step_up = try approve(&fixture.app, testing.allocator, test_origin, &step_up.request_id, &browser.id, proof, test_now + 1);
    defer testing.allocator.free(approved_step_up.state);
    defer testing.allocator.free(approved_step_up.callback_uri);
    redemption.code = &approved_step_up.code;
    redemption.native_cookie = &browser.token;
    redemption.now_for_test = test_now + 2;
    try testing.expectError(error.Unavailable, redeem(&fixture.app, testing.allocator, redemption));
    redemption.native_cookie = &native.token;
    try testing.expectEqual(Redeemed.step_up, try redeem(&fixture.app, testing.allocator, redemption));
    const elevated = (try sessions.lookup(&fixture.app, testing.allocator, &native.token, test_now + 2)).?;
    defer testing.allocator.free(elevated.id);
    defer testing.allocator.free(elevated.user_id);
    try testing.expectEqualStrings(&native.id, elevated.id);
    try testing.expectEqual(@as(?i64, test_now + 1), elevated.step_up_at);
}
