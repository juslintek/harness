const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const middleware = @import("middleware.zig");

const Allocator = std.mem.Allocator;
pub const AuthRequest = struct {
    client_id: ?[]const u8 = null,
    redirect_uri: ?[]const u8 = null,
    response_type: ?[]const u8 = null,
    code_challenge: ?[]const u8 = null,
    code_challenge_method: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    state: ?[]const u8 = null,
    resource: ?[]const u8 = null,
};
pub const Client = struct { id: []const u8, name: []const u8, redirect_uris: []const []const u8 };
pub const Approved = struct { client: Client, redirect_uri: []const u8, scopes: []const []const u8, state: ?[]const u8 };
pub const Problem = struct { redirect_uri: []const u8, state: ?[]const u8, error_code: []const u8, description: []const u8 };
pub const AuthCheck = union(enum) { ok: Approved, fatal: []const u8, problem: Problem };
pub const scopes = &[_][]const u8{ "board", "chat" };

pub fn resourceUrl(arena: Allocator, origin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/mcp/remote", .{origin});
}

pub fn client(db: sqlite.Db, arena: Allocator, id: []const u8) !?Client {
    const stmt = try db.prepare("SELECT id, name, redirect_uris FROM oauth_clients WHERE id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, id);
    if (!try stmt.step()) return null;
    const raw = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow;
    const uris = try std.json.parseFromSliceLeaky([]const json.Str, arena, raw, json.parse_options);
    const redirects = try arena.alloc([]const u8, uris.len);
    for (uris, redirects) |uri, *redirect| redirect.* = uri.text;
    return .{
        .id = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
        .name = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
        .redirect_uris = redirects,
    };
}

pub fn parseScopes(arena: Allocator, raw: ?[]const u8) !?[]const []const u8 {
    const text = parity.jsTrim(raw orelse return scopes);
    if (text.len == 0) return scopes;
    var parsed: std.ArrayList([]const u8) = .empty;
    var iter = (std.unicode.Utf8View.init(text) catch return null).iterator();
    var start: ?usize = null;
    while (iter.nextCodepoint()) |cp| {
        const offset = iter.i - @as(usize, std.unicode.utf8CodepointSequenceLength(cp) catch unreachable);
        if (parity.jsTrim(text[offset..iter.i]).len == 0) {
            if (start) |at| {
                if (!try addScope(arena, &parsed, text[at..offset])) return null;
                start = null;
            }
        } else if (start == null) start = offset;
    }
    if (start) |at| if (!try addScope(arena, &parsed, text[at..])) return null;
    return parsed.items;
}

fn addScope(arena: Allocator, parsed: *std.ArrayList([]const u8), value: []const u8) !bool {
    if (!std.mem.eql(u8, value, "board") and !std.mem.eql(u8, value, "chat")) return false;
    for (parsed.items) |scope| if (std.mem.eql(u8, value, scope)) return true;
    try parsed.append(arena, value);
    return true;
}

fn equal(value: ?[]const u8, expected: []const u8) bool {
    return if (value) |text| std.mem.eql(u8, text, expected) else false;
}

fn challengeValid(raw: ?[]const u8) bool {
    const value = raw orelse return false;
    if (value.len != 43) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return true;
}

pub fn check(db: sqlite.Db, arena: Allocator, origin: []const u8, request: AuthRequest) !AuthCheck {
    const fatal: AuthCheck = .{ .fatal = "unknown client or unregistered redirect_uri" };
    const known = (try client(db, arena, request.client_id orelse return fatal)) orelse return fatal;
    const redirect = request.redirect_uri orelse return fatal;
    var matched = false;
    for (known.redirect_uris) |uri| if (std.mem.eql(u8, uri, redirect)) {
        matched = true;
        break;
    };
    if (!matched) return fatal;
    var problem: ?struct { []const u8, []const u8 } = null;
    if (!equal(request.response_type, "code")) {
        problem = .{ "unsupported_response_type", "response_type must be code" };
    } else if (!equal(request.code_challenge_method, "S256")) {
        problem = .{ "invalid_request", "code_challenge_method must be S256" };
    } else if (!challengeValid(request.code_challenge)) {
        problem = .{ "invalid_request", "code_challenge is missing or malformed" };
    } else if (!equal(request.resource, try resourceUrl(arena, origin))) {
        problem = .{ "invalid_target", "resource must be the MCP resource" };
    } else if (try parseScopes(arena, request.scope) == null) {
        problem = .{ "invalid_scope", "unknown scope" };
    }
    if (problem) |found| return .{ .problem = .{ .redirect_uri = redirect, .state = request.state, .error_code = found[0], .description = found[1] } };
    return .{ .ok = .{ .client = known, .redirect_uri = redirect, .scopes = (try parseScopes(arena, request.scope)).?, .state = request.state } };
}

pub fn fromQuery(arena: Allocator, raw: []const u8) !AuthRequest {
    var request: AuthRequest = .{};
    var pairs = std.mem.splitScalar(u8, raw, '&');
    while (pairs.next()) |pair| {
        const at = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        const key = try decode(arena, pair[0..at]);
        inline for (@typeInfo(AuthRequest).@"struct".field_names) |name| {
            if (std.mem.eql(u8, key, name) and @field(request, name) == null)
                @field(request, name) = try decode(arena, if (at < pair.len) pair[at + 1 ..] else "");
        }
    }
    return request;
}

fn decode(arena: Allocator, raw: []const u8) ![]const u8 {
    const spaced = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    return middleware.percentDecode(arena, spaced);
}

test "oauth request: scopes use JavaScript whitespace and preserve unique order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = (try parseScopes(a, "\u{FEFF}chat\u{00A0}board\u{2028}chat\u{3000}")).?;
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("chat", parsed[0]);
    try std.testing.expectEqualStrings("board", parsed[1]);
    try std.testing.expectEqualDeep(scopes, (try parseScopes(a, null)).?);
    try std.testing.expectEqualDeep(scopes, (try parseScopes(a, "\u{FEFF}\t")).?);
    try std.testing.expectEqual(@as(?[]const []const u8, null), try parseScopes(a, "Board"));
    try std.testing.expectEqual(@as(?[]const []const u8, null), try parseScopes(a, "board\u{0085}chat"));
}

test "oauth request: client and exact redirect precede all later errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = try sqlite.Db.open(a, ":memory:");
    defer db.close();
    try db.exec("CREATE TABLE oauth_clients (id TEXT, name TEXT, redirect_uris TEXT); INSERT INTO oauth_clients VALUES ('client', 'Desktop', '[\"https://EXAMPLE.com:443/cb\"]')");
    var asked: AuthRequest = .{ .client_id = "client", .redirect_uri = "https://example.com/cb", .response_type = "token" };
    try std.testing.expect((try check(db, a, "https://harness.example", asked)) == .fatal);
    asked.redirect_uri = "https://EXAMPLE.com:443/cb";
    try std.testing.expectEqualStrings("unsupported_response_type", (try check(db, a, "https://harness.example", asked)).problem.error_code);
    asked.response_type = "code";
    try std.testing.expectEqualStrings("code_challenge_method must be S256", (try check(db, a, "https://harness.example", asked)).problem.description);
    asked.code_challenge_method = "S256";
    try std.testing.expectEqualStrings("code_challenge is missing or malformed", (try check(db, a, "https://harness.example", asked)).problem.description);
    asked.code_challenge = &@as([43]u8, @splat('A'));
    try std.testing.expectEqualStrings("invalid_target", (try check(db, a, "https://harness.example", asked)).problem.error_code);
    asked.resource = "https://harness.example/mcp/remote";
    asked.scope = "unknown";
    try std.testing.expectEqualStrings("invalid_scope", (try check(db, a, "https://harness.example", asked)).problem.error_code);
    asked.scope = "chat board chat";
    const approved = (try check(db, a, "https://harness.example", asked)).ok;
    try std.testing.expectEqualStrings("Desktop", approved.client.name);
    try std.testing.expectEqualStrings("chat", approved.scopes[0]);
    try std.testing.expectEqualStrings("board", approved.scopes[1]);
}

test "oauth request: first decoded query value wins without forwarding extra fields" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try fromQuery(arena.allocator(), "%63lient_id=one&client_id=two&state=a+%2B%26%3D&scope&response_type=code&extra=ignored");
    try std.testing.expectEqualStrings("one", parsed.client_id.?);
    try std.testing.expectEqualStrings("a +&=", parsed.state.?);
    try std.testing.expectEqualStrings("", parsed.scope.?);
    try std.testing.expectEqualStrings("code", parsed.response_type.?);
}
