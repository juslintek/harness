const std = @import("std");
const Call = @import("../http/routes.zig").Call;
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const codes = @import("codes.zig");
const sessions = @import("sessions.zig");

const Error = codes.Error;
const access_ttl_ms: i64 = 60 * 60 * 1000;
const refresh_ttl_ms: i64 = 30 * 24 * 60 * 60 * 1000;
const Form = struct {
    grant_type: ?[]const u8 = null,
    code: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    redirect_uri: ?[]const u8 = null,
    code_verifier: ?[]const u8 = null,
    resource: ?[]const u8 = null,
    refresh_token: ?[]const u8 = null,

    fn set(self: *Form, key: []const u8, value: ?[]const u8) void {
        inline for (@typeInfo(Form).@"struct".field_names) |field| {
            if (std.mem.eql(u8, key, field)) @field(self, field) = value;
        }
    }
};

const Failure = enum {
    unsupported,
    code_unknown,
    client,
    redirect,
    verifier,
    resource,
    member,
    refresh_unknown,
    refresh_used,
    refresh_expired,

    fn description(self: Failure) []const u8 {
        return switch (self) {
            .unsupported => "unsupported grant_type",
            .code_unknown => "code is unknown, used or expired",
            .client => "client mismatch",
            .redirect => "redirect_uri mismatch",
            .verifier => "code_verifier does not match",
            .resource => "resource must be the MCP resource",
            .member => "member left the org",
            .refresh_unknown => "unknown refresh token",
            .refresh_used => "refresh token was already used",
            .refresh_expired => "refresh token expired",
        };
    }

    fn code(self: Failure) []const u8 {
        return switch (self) {
            .unsupported => "unsupported_grant_type",
            .resource => "invalid_target",
            else => "invalid_grant",
        };
    }
};

const Pair = struct {
    access: [sessions.token_len]u8,
    refresh: [sessions.token_len]u8,
    scope: []const u8,
};
const Outcome = union(enum) { failure: Failure, pair: Pair };
const Subject = struct {
    client_id: []const u8,
    member_id: []const u8,
    org_id: []const u8,
    scopes: []const u8,
    family: []const u8,
};
const Request = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    origin: []const u8,
    form: Form,
    now: i64,
};

fn same(actual: ?[]const u8, expected: []const u8) bool {
    return std.mem.eql(u8, actual orelse return false, expected);
}

fn pkceMatches(verifier: ?[]const u8, challenge: []const u8) bool {
    const raw = verifier orelse return false;
    if (raw.len < 43 or raw.len > 128 or challenge.len != sessions.token_len) return false;
    for (raw) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "-._~", byte) == null) return false;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    var encoded: [sessions.token_len]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&encoded, &digest);
    return std.crypto.timing_safe.eql([sessions.token_len]u8, encoded, challenge[0..sessions.token_len].*);
}

fn text(stmt: sqlite.Stmt, arena: std.mem.Allocator, column: c_int) Error![]const u8 {
    return (try stmt.textAlloc(arena, column)) orelse error.CorruptRow;
}

fn revokeFamily(db: sqlite.Db, family: []const u8, now: i64) Error!void {
    try codes.execute(db, "UPDATE oauth_tokens SET revoked_at = ? WHERE family = ? AND revoked_at IS NULL", &.{ .{ .int = now }, .{ .text = family } });
}

const InsertPair = struct { subject: Subject, pair: Pair, now: i64 };

fn insertPair(args: InsertPair, db: sqlite.Db) Error!void {
    const kinds = [_][]const u8{ "access", "refresh" };
    const tokens = [_][]const u8{ &args.pair.access, &args.pair.refresh };
    const ttls = [_]i64{ access_ttl_ms, refresh_ttl_ms };
    for (kinds, tokens, ttls) |kind, secret, ttl| {
        const hash = sessions.tokenHash(secret);
        try codes.execute(db, "INSERT INTO oauth_tokens (hash, kind, client_id, member_id, org_id, scopes, expires_at, created_at, family) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", &.{ .{ .text = &hash }, .{ .text = kind }, .{ .text = args.subject.client_id }, .{ .text = args.subject.member_id }, .{ .text = args.subject.org_id }, .{ .text = args.subject.scopes }, .{ .int = args.now + ttl }, .{ .int = args.now }, .{ .text = args.subject.family } });
    }
}

fn issuePair(db: sqlite.Db, request: Request, subject: Subject) Error!Outcome {
    if (!try codes.exists(db, "SELECT 1 FROM members m JOIN users u ON u.id = m.user_id WHERE m.id = ? AND m.org_id = ? AND m.kind = 'human'", &.{ .{ .text = subject.member_id }, .{ .text = subject.org_id } })) return .{ .failure = .member };
    const pair: Pair = .{
        .access = try sessions.newToken(request.io),
        .refresh = try sessions.newToken(request.io),
        .scope = subject.scopes,
    };
    try db.transaction(InsertPair{ .subject = subject, .pair = pair, .now = request.now }, insertPair);
    return .{ .pair = pair };
}

fn exchangeCode(db: sqlite.Db, request: Request) Error!Outcome {
    const secret = request.form.code orelse return .{ .failure = .code_unknown };
    const hash = sessions.tokenHash(secret);
    const stmt = try codes.prepared(db, "SELECT client_id, member_id, org_id, redirect_uri, code_challenge, scopes, expires_at FROM oauth_codes WHERE hash = ?", &.{.{ .text = &hash }});
    defer stmt.finalize();
    if (!try stmt.step()) return .{ .failure = .code_unknown };
    const subject: Subject = .{
        .client_id = try text(stmt, request.arena, 0),
        .member_id = try text(stmt, request.arena, 1),
        .org_id = try text(stmt, request.arena, 2),
        .scopes = try text(stmt, request.arena, 5),
        .family = &hash,
    };
    const redirect = try text(stmt, request.arena, 3);
    const challenge = try text(stmt, request.arena, 4);
    const expires_at = stmt.int(6);
    while (try stmt.step()) {}
    const claimed = try codes.prepared(db, "UPDATE oauth_codes SET used_at = ? WHERE hash = ? AND used_at IS NULL RETURNING hash", &.{ .{ .int = request.now }, .{ .text = &hash } });
    const changed = blk: {
        defer claimed.finalize();
        const changed = try claimed.step();
        while (try claimed.step()) {}
        break :blk changed;
    };
    if (!changed) {
        try revokeFamily(db, &hash, request.now);
        return .{ .failure = .code_unknown };
    }
    if (expires_at <= request.now) return .{ .failure = .code_unknown };
    if (!same(request.form.client_id, subject.client_id)) return .{ .failure = .client };
    if (!same(request.form.redirect_uri, redirect)) return .{ .failure = .redirect };
    if (!pkceMatches(request.form.code_verifier, challenge)) return .{ .failure = .verifier };
    if (request.form.resource) |resource| {
        const expected = try std.fmt.allocPrint(request.arena, "{s}/mcp/remote", .{request.origin});
        if (!std.mem.eql(u8, resource, expected)) return .{ .failure = .resource };
    }
    return issuePair(db, request, subject);
}

fn rotate(db: sqlite.Db, request: Request) Error!Outcome {
    const presented = request.form.refresh_token orelse return .{ .failure = .refresh_unknown };
    if (presented.len == 0) return .{ .failure = .refresh_unknown };
    const hash = sessions.tokenHash(presented);
    const stmt = try codes.prepared(db, "SELECT kind, client_id, member_id, org_id, scopes, expires_at, family, revoked_at FROM oauth_tokens WHERE hash = ?", &.{.{ .text = &hash }});
    defer stmt.finalize();
    if (!try stmt.step() or !same(try stmt.text(0), "refresh")) return .{ .failure = .refresh_unknown };
    const subject: Subject = .{
        .client_id = try text(stmt, request.arena, 1),
        .member_id = try text(stmt, request.arena, 2),
        .org_id = try text(stmt, request.arena, 3),
        .scopes = try text(stmt, request.arena, 4),
        .family = try text(stmt, request.arena, 6),
    };
    const expires_at = stmt.int(5);
    const revoked = !stmt.isNull(7);
    while (try stmt.step()) {}
    if (!same(request.form.client_id, subject.client_id)) return .{ .failure = if (revoked) .refresh_unknown else .client };
    const claimed = try codes.prepared(db, "UPDATE oauth_tokens SET revoked_at = ? WHERE hash = ? AND revoked_at IS NULL RETURNING hash", &.{ .{ .int = request.now }, .{ .text = &hash } });
    const changed = blk: {
        defer claimed.finalize();
        const changed = try claimed.step();
        while (try claimed.step()) {}
        break :blk changed;
    };
    if (!changed) {
        try revokeFamily(db, subject.family, request.now);
        return .{ .failure = .refresh_used };
    }
    if (expires_at <= request.now) return .{ .failure = .refresh_expired };
    return issuePair(db, request, subject);
}

fn exchange(db: sqlite.Db, request: Request) Error!Outcome {
    if (same(request.form.grant_type, "authorization_code")) return exchangeCode(db, request);
    if (same(request.form.grant_type, "refresh_token")) return rotate(db, request);
    return .{ .failure = .unsupported };
}

fn decode(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        if (raw[index] == '%' and index + 2 < raw.len and std.ascii.isHex(raw[index + 1]) and std.ascii.isHex(raw[index + 2])) {
            if (std.fmt.parseInt(u8, raw[index + 1 ..][0..2], 16)) |byte| {
                try bytes.append(arena, byte);
                index += 2;
                continue;
            } else |_| {}
        }
        try bytes.append(arena, if (raw[index] == '+') ' ' else raw[index]);
    }
    return utf8Text(arena, bytes.items);
}

fn utf8Text(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < bytes.len) {
        const first = bytes[index];
        if (first < 0x80) {
            try out.append(arena, first);
            index += 1;
            continue;
        }
        const length: usize = if (first >= 0xc2 and first <= 0xdf) 2 else if (first >= 0xe0 and first <= 0xef) 3 else if (first >= 0xf0 and first <= 0xf4) 4 else 0;
        var consumed: usize = 1;
        while (consumed < length and index + consumed < bytes.len) : (consumed += 1) {
            const byte = bytes[index + consumed];
            const lower: u8 = if (consumed == 1 and first == 0xe0) 0xa0 else if (consumed == 1 and first == 0xf0) 0x90 else 0x80;
            const upper: u8 = if (consumed == 1 and first == 0xed) 0x9f else if (consumed == 1 and first == 0xf4) 0x8f else 0xbf;
            if (byte < lower or byte > upper) break;
        }
        if (length != 0 and consumed == length) {
            try out.appendSlice(arena, bytes[index .. index + length]);
        } else {
            try out.appendSlice(arena, "\xef\xbf\xbd");
        }
        index += consumed;
    }
    return out.items;
}

fn multipartBoundary(content_type: []const u8) ?[]const u8 {
    var parameters = std.mem.splitScalar(u8, content_type, ';');
    _ = parameters.next();
    while (parameters.next()) |parameter| {
        const at = std.mem.findScalar(u8, parameter, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, parameter[0..at], " \t"), "boundary")) continue;
        var value = std.mem.trim(u8, parameter[at + 1 ..], " \t");
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
        return if (value.len > 0 and value.len <= 70) value else null;
    }
    return null;
}

fn multipartBytes(arena: std.mem.Allocator, raw: []const u8, boundary: []const u8) !?[]u8 {
    const marker = try std.fmt.allocPrint(arena, "--{s}", .{boundary});
    const line_marker = try std.fmt.allocPrint(arena, "\r\n{s}", .{marker});
    const start = if (std.mem.startsWith(u8, raw, marker)) 0 else (std.mem.find(u8, raw, line_marker) orelse return null) + 2;
    const closing = try std.fmt.allocPrint(arena, "{s}--", .{line_marker});
    if (std.mem.startsWith(u8, raw[start..][marker.len..], "--")) return try std.fmt.allocPrint(arena, "{s}--\r\n", .{marker});
    if (!std.mem.startsWith(u8, raw[start..][marker.len..], "\r\n")) return null;
    var offset = start;
    while (std.mem.find(u8, raw[offset..], closing)) |relative| {
        const end = offset + relative + closing.len;
        if (end == raw.len or std.mem.startsWith(u8, raw[end..], "\r\n")) {
            return try std.fmt.allocPrint(arena, "{s}\r\n", .{raw[start..end]});
        }
        offset = end;
    }
    return null;
}

fn parseForm(call: *Call) !Form {
    const content_type = call.req.header("content-type") orelse return .{};
    var parts = std.mem.splitScalar(u8, content_type, ';');
    const media_type = std.mem.trim(u8, parts.first(), " \t\r\n");
    var form: Form = .{};
    if (std.ascii.eqlIgnoreCase(media_type, "application/x-www-form-urlencoded")) {
        var pairs = std.mem.splitScalar(u8, call.req.body() orelse "", '&');
        while (pairs.next()) |pair| {
            const at = std.mem.findScalar(u8, pair, '=') orelse pair.len;
            form.set(try decode(call.res.arena, pair[0..at]), try decode(call.res.arena, if (at < pair.len) pair[at + 1 ..] else ""));
        }
    } else if (std.ascii.eqlIgnoreCase(media_type, "multipart/form-data")) {
        const boundary = multipartBoundary(content_type) orelse return .{};
        var request = call.req.*;
        const raw = try multipartBytes(call.res.arena, request.body() orelse "", boundary) orelse return .{};
        var fields = try @TypeOf(request.mfd.*).init(call.res.arena, std.mem.count(u8, raw, "\r\n") + 1);
        var request_headers = try @TypeOf(request.headers.*).init(call.res.arena, 1);
        request_headers.add("content-type", try std.fmt.allocPrint(call.res.arena, "multipart/form-data; boundary={s}", .{boundary}));
        request.headers = &request_headers;
        request.mfd = &fields;
        request.fd_read = false;
        request.body_buffer = .{ .type = .arena, .data = raw };
        request.body_len = raw.len;
        const parsed = request.multiFormData() catch return .{};
        var entries = parsed.iterator();
        while (entries.next()) |entry| form.set(try utf8Text(call.res.arena, entry.key), if (entry.value.filename == null) try utf8Text(call.res.arena, entry.value.value) else null);
    }
    return form;
}

pub fn token(call: *Call) !void {
    call.res.header("cache-control", "no-store");
    call.res.header("pragma", "no-cache");
    const app = call.services.app;
    const outcome = try codes.run(app, Request{
        .arena = call.res.arena,
        .io = app.io,
        .origin = call.origin,
        .form = try parseForm(call),
        .now = ids.nowMs(app.io),
    }, exchange);
    switch (outcome) {
        .failure => |failure| {
            call.res.status = 400;
            try headers.sendJson(call.res, .{ .@"error" = failure.code(), .error_description = failure.description() });
        },
        .pair => |pair| try headers.sendJson(call.res, .{
            .access_token = &pair.access,
            .token_type = "Bearer",
            .expires_in = @divExact(access_ttl_ms, 1000),
            .refresh_token = &pair.refresh,
            .scope = pair.scope,
        }),
    }
}
