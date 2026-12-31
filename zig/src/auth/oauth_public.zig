const std = @import("std");
const State = @import("../app.zig").State;
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const parity = @import("../parity.zig");
const request = @import("oauth_request.zig");
const urls = @import("oauth_url.zig");
const transport = @import("oidc_transport.zig");

const Allocator = std.mem.Allocator;
const Registration = struct { name: []const u8, redirect_uris: []const []const u8 };
const RegistrationArgs = struct { arena: Allocator, registration: Registration, now: i64 };
const AuthorizationArgs = struct { arena: Allocator, origin: []const u8, request: request.AuthRequest };

pub fn metadata(call: *Call) anyerror!void {
    const arena = call.res.arena;
    try headers.sendJson(call.res, .{
        .issuer = call.origin,
        .authorization_endpoint = try std.fmt.allocPrint(arena, "{s}/oauth/authorize", .{call.origin}),
        .token_endpoint = try std.fmt.allocPrint(arena, "{s}/oauth/token", .{call.origin}),
        .registration_endpoint = try std.fmt.allocPrint(arena, "{s}/oauth/register", .{call.origin}),
        .scopes_supported = request.scopes,
        .response_types_supported = [_][]const u8{"code"},
        .grant_types_supported = [_][]const u8{ "authorization_code", "refresh_token" },
        .token_endpoint_auth_methods_supported = [_][]const u8{"none"},
        .code_challenge_methods_supported = [_][]const u8{"S256"},
        .authorization_response_iss_parameter_supported = true,
    });
}

pub fn resource(call: *Call) anyerror!void {
    try headers.sendJson(call.res, .{
        .resource = try request.resourceUrl(call.res.arena, call.origin),
        .authorization_servers = [_][]const u8{call.origin},
        .scopes_supported = request.scopes,
        .bearer_methods_supported = [_][]const u8{"header"},
    });
}

fn budget(now: i64, state: *State) bool {
    if (now - state.oauth_register_start >= 60_000) {
        state.oauth_register_start = now;
        state.oauth_register_count = 0;
    }
    state.oauth_register_count +|= 1;
    return state.oauth_register_count <= 30;
}

fn forbiddenName(cp: u21) bool {
    const ranges = [_][2]u21{
        .{ 0, 31 },          .{ 127, 159 },       .{ 173, 173 },       .{ 1536, 1541 },   .{ 1564, 1564 },
        .{ 1757, 1757 },     .{ 1807, 1807 },     .{ 2192, 2193 },     .{ 2274, 2274 },   .{ 6158, 6158 },
        .{ 8203, 8207 },     .{ 8232, 8238 },     .{ 8288, 8292 },     .{ 8294, 8303 },   .{ 65279, 65279 },
        .{ 65529, 65531 },   .{ 69821, 69821 },   .{ 69837, 69837 },   .{ 78896, 78911 }, .{ 113824, 113827 },
        .{ 119155, 119162 }, .{ 917505, 917505 }, .{ 917536, 917631 },
    };
    for (ranges) |range| if (cp >= range[0] and cp <= range[1]) return true;
    return false;
}

fn asString(value: std.json.Value) ![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => error.InvalidMetadata,
    };
}

fn enumArray(value: std.json.Value, choices: []const []const u8) !void {
    if (value != .array) return error.InvalidMetadata;
    for (value.array.items) |entry| {
        const text = try asString(entry);
        var found = false;
        for (choices) |choice| if (std.mem.eql(u8, text, choice)) {
            found = true;
            break;
        };
        if (!found) return error.InvalidMetadata;
    }
}

fn parseRegistration(arena: Allocator, raw: []const u8) !Registration {
    const normalized = try parity.normalizeJsonSurrogates(arena, raw);
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch return error.InvalidMetadata;
    if (root != .object) return error.InvalidMetadata;
    const map = root.object;
    var name: []const u8 = "Unnamed client";
    if (map.get("client_name")) |value| {
        name = parity.jsTrim(try asString(value));
        const count = parity.codePoints(name) catch return error.InvalidMetadata;
        if (count < 1 or count > 100) return error.InvalidMetadata;
        var iter = (std.unicode.Utf8View.init(name) catch return error.InvalidMetadata).iterator();
        while (iter.nextCodepoint()) |cp| if (forbiddenName(cp)) return error.InvalidMetadata;
    }
    const raw_uris = map.get("redirect_uris") orelse return error.InvalidMetadata;
    if (raw_uris != .array or raw_uris.array.items.len == 0 or raw_uris.array.items.len > 5) return error.InvalidMetadata;
    var uris: std.ArrayList([]const u8) = .empty;
    for (raw_uris.array.items) |value| {
        const text = try asString(value);
        if ((parity.codePoints(text) catch return error.InvalidMetadata) > 2000) return error.InvalidMetadata;
        try uris.append(arena, text);
    }
    if (map.get("token_endpoint_auth_method")) |value| if (!std.mem.eql(u8, try asString(value), "none")) return error.InvalidMetadata;
    if (map.get("grant_types")) |value| try enumArray(value, &.{ "authorization_code", "refresh_token" });
    if (map.get("response_types")) |value| try enumArray(value, &.{"code"});
    return .{ .name = name, .redirect_uris = uris.items };
}

fn insert(args: RegistrationArgs, state: *State) !?[]const u8 {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const prune = try db.prepare("DELETE FROM oauth_clients WHERE created_at < ? AND NOT EXISTS (SELECT 1 FROM oauth_codes WHERE client_id = oauth_clients.id) AND NOT EXISTS (SELECT 1 FROM oauth_tokens WHERE client_id = oauth_clients.id)");
    defer prune.finalize();
    try prune.bindInt(1, args.now - 24 * 60 * 60 * 1000);
    _ = try prune.step();
    const count = try db.prepare("SELECT COUNT(*) FROM oauth_clients");
    defer count.finalize();
    if (!try count.step()) return error.CorruptRow;
    if (count.int(0) >= 1000) return null;
    const id = try args.arena.dupe(u8, &ids.uuidV7(state.io));
    const uri_json = try std.json.Stringify.valueAlloc(args.arena, args.registration.redirect_uris, .{});
    const stmt = try db.prepare("INSERT INTO oauth_clients (id, name, redirect_uris, created_at) VALUES (?, ?, ?, ?)");
    defer stmt.finalize();
    try stmt.bindText(1, id);
    try stmt.bindText(2, args.registration.name);
    try stmt.bindText(3, uri_json);
    try stmt.bindInt(4, args.now);
    _ = try stmt.step();
    return id;
}

pub fn register(call: *Call) anyerror!void {
    call.res.header("Cache-Control", "no-store");
    const app = call.services.app;
    const now = ids.nowMs(app.io);
    if (!app.withLock(now, budget)) return headers.sendError(call.res, 429, "temporarily_unavailable");
    const raw = call.req.body() orelse return headers.sendError(call.res, 400, "invalid_client_metadata");
    const arena = call.res.arena;
    var registration = parseRegistration(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return headers.sendError(call.res, 400, "invalid_client_metadata"),
    };
    for (registration.redirect_uris) |uri| if (!urls.validRedirect(uri)) return headers.sendError(call.res, 400, "invalid_redirect_uri");
    var distinct: std.ArrayList([]const u8) = .empty;
    for (registration.redirect_uris) |uri| {
        var duplicate = false;
        for (distinct.items) |known| if (std.mem.eql(u8, uri, known)) {
            duplicate = true;
            break;
        };
        if (!duplicate) try distinct.append(arena, uri);
    }
    registration.redirect_uris = distinct.items;
    const id = (try app.withLock(RegistrationArgs{ .arena = arena, .registration = registration, .now = now }, insert)) orelse
        return headers.sendError(call.res, 503, "temporarily_unavailable");
    call.res.status = 201;
    try headers.sendJson(call.res, .{
        .client_id = id,
        .client_name = registration.name,
        .redirect_uris = registration.redirect_uris,
        .token_endpoint_auth_method = "none",
        .grant_types = [_][]const u8{ "authorization_code", "refresh_token" },
        .response_types = [_][]const u8{"code"},
        .client_id_issued_at = @divFloor(now, 1000),
    });
}

fn checkLocked(args: AuthorizationArgs, state: *State) !request.AuthCheck {
    return request.check(.{ .handle = state.db orelse return error.DatabaseUnavailable }, args.arena, args.origin, args.request);
}

pub fn authorize(call: *Call) anyerror!void {
    call.res.header("Cache-Control", "no-store");
    const arena = call.res.arena;
    const auth_request = try request.fromQuery(arena, call.req.url.query);
    const checked = try call.services.app.withLock(AuthorizationArgs{ .arena = arena, .origin = call.origin, .request = auth_request }, checkLocked);
    switch (checked) {
        .fatal => |description| {
            call.res.status = 400;
            return headers.sendJson(call.res, .{ .@"error" = "invalid_request", .error_description = description });
        },
        .problem => |problem| {
            call.res.status = 400;
            return headers.sendJson(call.res, .{ .@"error" = problem.error_code, .error_description = problem.description });
        },
        .ok => {},
    }
    var fields: std.ArrayList(transport.Field) = .empty;
    inline for (.{ "client_id", "redirect_uri", "code_challenge", "code_challenge_method", "scope", "state", "resource" }) |name| {
        if (@field(auth_request, name)) |value| try fields.append(arena, .{ name, value });
    }
    call.res.status = 302;
    call.res.header("Location", try std.fmt.allocPrint(arena, "/#/oauth/consent?{s}", .{try transport.form(arena, fields.items)}));
}
