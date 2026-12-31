const std = @import("std");
const codes = @import("../auth/codes.zig");
const sessions = @import("../auth/sessions.zig");
const middleware = @import("../auth/middleware.zig");
const headers = @import("../http/headers.zig");
const policy = @import("../http/policy.zig");
const routes = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const logs = @import("../logs/api.zig");
const sqlite = @import("../db/sqlite.zig");
const mcp = @import("server.zig");

const Tool = struct { name: []const u8, scope: []const u8 };
const local_tools = [_]Tool{
    .{ .name = "board_list", .scope = "board" },
    .{ .name = "task_get", .scope = "board" },
    .{ .name = "task_create", .scope = "board" },
    .{ .name = "task_move", .scope = "board" },
    .{ .name = "task_comment", .scope = "board" },
    .{ .name = "chat_channels", .scope = "chat" },
    .{ .name = "chat_read", .scope = "chat" },
    .{ .name = "chat_post", .scope = "chat" },
};

pub const CredentialKind = enum { local, remote };

pub const Grant = struct {
    hash: [64]u8,
    member: []const u8,
    org: []const u8,
    scopes: []const u8,
    credential_kind: CredentialKind = .local,

    pub fn toolNames(grant: Grant, arena: std.mem.Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (local_tools) |tool| {
            if (grant.hasScope(tool.scope)) try names.append(arena, tool.name);
        }
        return names.items;
    }

    pub fn hasTools(grant: Grant) bool {
        return grant.hasScope("board") or grant.hasScope("chat");
    }

    pub fn exposes(grant: Grant, name: []const u8) bool {
        for (local_tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) return grant.hasScope(tool.scope);
        }
        return false;
    }

    fn hasScope(grant: Grant, scope: []const u8) bool {
        var scopes = std.mem.splitScalar(u8, grant.scopes, ' ');
        while (scopes.next()) |held| {
            if (std.mem.eql(u8, held, scope)) return true;
        }
        return false;
    }

    pub fn refusal(grant: Grant, db: sqlite.Db, arena: std.mem.Allocator, io: std.Io, name: []const u8) !?[]const u8 {
        const live = try lookup(db, arena, &grant.hash, ids.nowMs(io), grant.credential_kind) orelse return "token no longer valid";
        if (!std.mem.eql(u8, grant.member, live.member) or !std.mem.eql(u8, grant.org, live.org)) return "token no longer valid";
        for (local_tools) |tool| {
            if (!std.mem.eql(u8, tool.name, name)) continue;
            if (live.hasScope(tool.scope)) return null;
            return try std.fmt.allocPrint(arena, "token lacks {s} scope", .{tool.scope});
        }
        return try std.fmt.allocPrint(arena, "token lacks {s} scope", .{name});
    }

    pub fn projectInOrg(grant: Grant, db: sqlite.Db, project: []const u8) !bool {
        return codes.exists(db,
            \\SELECT 1 FROM projects p WHERE p.id = ?1
            \\ AND (p.org_id = ?2 OR EXISTS (SELECT 1 FROM grants g WHERE g.project_id = p.id AND g.org_id = ?2))
        , &.{ .{ .text = project }, .{ .text = grant.org } });
    }

    pub fn attribute(grant: Grant, db: sqlite.Db, arena: std.mem.Allocator, io: std.Io, name: []const u8) !void {
        const id = ids.uuidV7(io);
        _ = try logs.appendEvent(arena, db, &id, ids.nowMs(io), .{
            .kind = .tool_call,
            .tool_name = name,
            .agent = grant.member,
            .source = "remote_mcp",
        });
    }
};

fn lookup(db: sqlite.Db, arena: std.mem.Allocator, hash: *const [64]u8, now: i64, kind: CredentialKind) !?Grant {
    const stmt = try codes.prepared(db,
        \\SELECT t.member_id, t.org_id, t.scopes
        \\ FROM oauth_tokens t JOIN oauth_clients c ON c.id = t.client_id
        \\ JOIN members m ON m.id = t.member_id AND m.org_id = t.org_id
        \\ JOIN users u ON u.id = m.user_id
        \\ WHERE t.hash = ?1 AND t.expires_at > ?2 AND t.revoked_at IS NULL
        \\ AND t.kind = 'access' AND m.kind = 'human'
        \\ AND ((c.name = 'Claude Desktop (local)' AND c.redirect_uris = '[]') = ?3)
    , &.{ .{ .text = hash }, .{ .int = now }, .{ .int = @intFromBool(kind == .local) } });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{
        .hash = hash.*,
        .member = (try stmt.textAlloc(arena, 0)) orelse return error.CorruptRow,
        .org = (try stmt.textAlloc(arena, 1)) orelse return error.CorruptRow,
        .scopes = (try stmt.textAlloc(arena, 2)) orelse return error.CorruptRow,
        .credential_kind = kind,
    };
}

const Lookup = struct { arena: std.mem.Allocator, hash: [64]u8, now: i64, kind: CredentialKind };

fn authenticate(db: sqlite.Db, args: Lookup) !?Grant {
    return lookup(db, args.arena, &args.hash, args.now, args.kind);
}

fn directPeer(call: *routes.Call) !bool {
    const req = call.req;
    const host = try middleware.joinedHeader(call.res.arena, req, "host");
    return policy.isLoopbackHost(host, call.port) and policy.isDirectLoopback(req);
}

pub fn handle(call: *routes.Call) anyerror!void {
    return handleKind(call, .local);
}

pub fn remote(call: *routes.Call) anyerror!void {
    return handleKind(call, .remote);
}

fn handleKind(call: *routes.Call, kind: CredentialKind) anyerror!void {
    const req = call.req;
    const res = call.res;
    if (kind == .local and !try directPeer(call)) return headers.sendError(res, 403, "forbidden host");
    if (req.method != .POST) {
        res.header("allow", "POST");
        return mcp.plain(res, 405, "method not allowed");
    }
    const server = call.services.app;
    const arena = res.arena;
    const auth = try middleware.joinedHeader(arena, req, "authorization");
    const grant = if (mcp.bearer(auth)) |token|
        try codes.run(server, Lookup{ .arena = arena, .hash = sessions.tokenHash(token), .now = ids.nowMs(server.io), .kind = kind }, authenticate)
    else
        null;
    const local = grant orelse {
        res.header("www-authenticate", if (kind == .remote)
            try std.fmt.allocPrint(arena, "Bearer resource_metadata=\"{s}/.well-known/oauth-protected-resource/mcp/remote\"", .{call.origin})
        else
            "Bearer");
        return mcp.plain(res, 401, "unauthorized");
    };
    var scopes: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "board", "chat" }) |scope| {
        if (local.hasScope(scope)) try scopes.append(arena, scope);
    }
    const reply = try mcp.postWithRealtime(.{
        .arena = arena,
        .app = server,
        .deps = &call.services.mcp,
        .identity = .{ .run_id = "", .member_id = local.member, .org_id = local.org, .candidate_id = null, .scopes = scopes.items },
        .local_grant = local,
        .home = call.services.home,
        .triage = call.services.triage,
        .chat_email = call.services.chat_email,
        .origin = call.origin,
    }, call.services.hub, .{
        .accept = try middleware.joinedHeader(arena, req, "accept"),
        .content_type = try middleware.joinedHeader(arena, req, "content-type"),
        .protocol_version = try middleware.joinedHeader(arena, req, "mcp-protocol-version"),
    }, req.body() orelse "");
    mcp.sendReply(res, reply);
}

test "mcp local: only direct loopback peer addresses qualify" {
    for ([_][]const u8{ "127.0.0.1", "::1", "::ffff:127.0.0.1" }) |address| {
        try std.testing.expect(policy.isLoopbackAddress(try std.Io.net.IpAddress.parse(address, 9123)));
    }
    for ([_][]const u8{ "127.0.0.2", "192.0.2.1", "::2", "::ffff:192.0.2.1" }) |address| {
        try std.testing.expect(!policy.isLoopbackAddress(try std.Io.net.IpAddress.parse(address, 9123)));
    }
}
