const builtin = @import("builtin");
const std = @import("std");
const State = @import("../app.zig").State;
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const middleware = @import("middleware.zig");

const PublicProvider = struct {
    id: []const u8,
    name: []const u8,
};

const Provider = struct {
    id: []const u8,
    name: []const u8,
    issuer: []const u8,
    clientId: []const u8,
    enabled: bool,
    createdAt: i64,
    hasSecret: bool = false,
};

const Identity = struct {
    userId: []const u8,
    issuer: []const u8,
    sub: []const u8,
    createdAt: i64,
};

const IdentityQuery = struct {
    arena: std.mem.Allocator,
    user_id: []const u8,
};

fn text(stmt: sqlite.Stmt, arena: std.mem.Allocator, column: c_int) ![]const u8 {
    return (try stmt.textAlloc(arena, column)) orelse error.CorruptRow;
}

fn readPublicProviders(arena: std.mem.Allocator, state: *State) ![]PublicProvider {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const stmt = try db.prepare(
        "SELECT id, name FROM oidc_providers WHERE enabled = 1 ORDER BY created_at, id",
    );
    defer stmt.finalize();

    var providers: std.ArrayList(PublicProvider) = .empty;
    while (try stmt.step()) {
        try providers.append(arena, .{
            .id = try text(stmt, arena, 0),
            .name = try text(stmt, arena, 1),
        });
    }
    return providers.items;
}

fn readProviders(arena: std.mem.Allocator, state: *State) ![]Provider {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const stmt = try db.prepare(
        "SELECT id, name, issuer, client_id, enabled, created_at FROM oidc_providers ORDER BY created_at, id",
    );
    defer stmt.finalize();

    var providers: std.ArrayList(Provider) = .empty;
    while (try stmt.step()) {
        try providers.append(arena, .{
            .id = try text(stmt, arena, 0),
            .name = try text(stmt, arena, 1),
            .issuer = try text(stmt, arena, 2),
            .clientId = try text(stmt, arena, 3),
            .enabled = stmt.int(4) == 1,
            .createdAt = stmt.int(5),
        });
    }
    return providers.items;
}

fn readIdentities(query: IdentityQuery, state: *State) ![]Identity {
    const db: sqlite.Db = .{ .handle = state.db orelse return error.DatabaseUnavailable };
    const stmt = try db.prepare("SELECT user_id, issuer, sub, created_at FROM oidc_identities WHERE user_id = ?");
    defer stmt.finalize();
    try stmt.bindText(1, query.user_id);

    var identities: std.ArrayList(Identity) = .empty;
    while (try stmt.step()) {
        try identities.append(query.arena, .{
            .userId = try text(stmt, query.arena, 0),
            .issuer = try text(stmt, query.arena, 1),
            .sub = try text(stmt, query.arena, 2),
            .createdAt = stmt.int(3),
        });
    }
    return identities.items;
}

pub fn listPublicProviders(call: *Call) anyerror!void {
    const providers = try call.services.app.withLock(call.res.arena, readPublicProviders);
    try headers.sendJson(call.res, providers);
}

pub fn listProviders(call: *Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(app.io))) return;
    const arena = call.res.arena;
    const providers = try app.withLock(arena, readProviders);
    for (providers) |*provider| {
        const agents = call.services.agents orelse return error.SecretStoreUnavailable;
        const name = try std.fmt.allocPrint(arena, "oidc.{s}", .{provider.id});
        provider.hasSecret = agents.keys.hasNamed(name) catch |err| {
            if (!builtin.is_test) std.log.err("could not read OIDC secret metadata: {t}", .{err});
            call.res.status = 500;
            call.res.header("content-type", "text/plain; charset=UTF-8");
            call.res.body = "Internal Server Error";
            return;
        };
    }
    try headers.sendJson(call.res, providers);
}

pub fn listIdentities(call: *Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(app.io))) return;
    const raw = call.req.param("userId") orelse return headers.sendHonoNotFound(call.res);
    const user_id = try middleware.percentDecode(call.res.arena, raw);
    const identities = try app.withLock(IdentityQuery{ .arena = call.res.arena, .user_id = user_id }, readIdentities);
    try headers.sendJson(call.res, identities);
}
