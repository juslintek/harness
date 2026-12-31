const builtin = @import("builtin");
const std = @import("std");
const keys = @import("../agents/keys.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Actor = @import("../http/policy.zig").Actor;
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const parity = @import("../parity.zig");
const codes = @import("codes.zig");
const middleware = @import("middleware.zig");
const sessions = @import("sessions.zig");
const transport = @import("oidc_transport.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const ProviderInput = struct {
    name: []const u8,
    issuer: []const u8,
    client_id: []const u8,
    client_secret: ?[]const u8,
    enabled: bool,
};

fn boundedString(value: Value, comptime trim: bool, max: usize) ![]const u8 {
    if (value != .string) return error.InvalidBody;
    const text = if (trim) parity.jsTrim(value.string) else value.string;
    const len = parity.codePoints(text) catch return error.InvalidBody;
    if (len == 0 or len > max) return error.InvalidBody;
    return text;
}

fn readInput(call: *Call) !ProviderInput {
    const value = try headers.parseBody(Value, call.req);
    if (value != .object) return error.InvalidBody;
    const map = value.object;
    const issuer = try boundedString(map.get("issuer") orelse return error.InvalidBody, false, 300);
    _ = transport.endpoint(call.res.arena, issuer) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    const flag = map.get("enabled") orelse Value{ .bool = true };
    if (flag != .bool) return error.InvalidBody;
    return .{
        .name = try boundedString(map.get("name") orelse return error.InvalidBody, true, 80),
        .issuer = issuer,
        .client_id = try boundedString(map.get("clientId") orelse return error.InvalidBody, false, 300),
        .client_secret = if (map.get("clientSecret")) |raw| try boundedString(raw, false, 1000) else null,
        .enabled = flag.bool,
    };
}

const Admin = struct {
    actor: Actor,
    io: std.Io,

    fn fromCall(call: *Call) !?Admin {
        const actor = call.actor orelse return error.Unauthorized;
        if (!actor.instance_admin) return error.Forbidden;
        const io = call.services.app.io;
        if (!try middleware.requireStepUp(call.res, actor, ids.nowMs(io))) return null;
        return .{ .actor = actor, .io = io };
    }

    fn validate(admin: Admin, db: sqlite.Db) !void {
        const now = ids.nowMs(admin.io);
        if (!(try sessions.currentInstanceAdmin(db, admin.actor, now) orelse return error.Unauthorized))
            return error.Forbidden;
        const stamp = try codes.prepared(db, "SELECT step_up_at FROM sessions WHERE id = ?", &.{.{ .text = admin.actor.session_id }});
        defer stamp.finalize();
        if (!try stamp.step()) return error.Unauthorized;
        if (stamp.isNull(0) or !sessions.hasFreshStepUp(stamp.int(0), now)) return error.StepUpRequired;
    }
};

fn mutationFailure(call: *Call, err: anyerror) !void {
    switch (err) {
        error.Unauthorized, error.Forbidden => return err,
        error.StepUpRequired => return middleware.sendStepUpRequired(call.res),
        else => {},
    }
    if (!builtin.is_test) std.log.err("could not update OIDC administration state: {t}", .{err});
    call.res.status = 500;
    call.res.header("content-type", "text/plain; charset=UTF-8");
    call.res.body = "Internal Server Error";
}

const ProviderSecret = struct {
    store: *keys.Store,
    arena: Allocator,
    name: []const u8,

    fn put(secret: ProviderSecret, value: []const u8) !void {
        var diag: keys.Diag = .{};
        try secret.store.putNamed(secret.arena, &diag, secret.name, value);
    }

    fn remove(secret: ProviderSecret) !void {
        return secret.store.removeOidcSecret(secret.arena, secret.name);
    }

    fn rollbackCreate(secret: ProviderSecret) void {
        secret.remove() catch |err| {
            std.log.err("could not roll back the staged OIDC secret: {t}", .{err});
            return;
        };
    }
};

fn providerSecret(call: *Call, id: []const u8) !ProviderSecret {
    const agents = call.services.agents orelse return error.SecretStoreUnavailable;
    return .{
        .store = &agents.keys,
        .arena = call.res.arena,
        .name = try std.fmt.allocPrint(call.res.arena, "oidc.{s}", .{id}),
    };
}

const Create = struct {
    admin: Admin,
    input: ProviderInput,
    id: []const u8,
    created_at: i64,

    fn insert(db: sqlite.Db, args: Create) !void {
        try args.admin.validate(db);
        try codes.execute(db, "INSERT INTO oidc_providers (id, name, issuer, client_id, enabled, created_at) VALUES (?, ?, ?, ?, ?, ?)", &.{
            .{ .text = args.id },
            .{ .text = args.input.name },
            .{ .text = args.input.issuer },
            .{ .text = args.input.client_id },
            .{ .int = @intFromBool(args.input.enabled) },
            .{ .int = args.created_at },
        });
    }

    fn save(args: Create, call: *Call) !void {
        const secret = try providerSecret(call, args.id);
        if (try secret.store.hasNamed(secret.name)) return error.SecretNameExists;
        var staged = false;
        errdefer if (staged) secret.rollbackCreate();
        if (args.input.client_secret) |value| {
            secret.put(value) catch |err| {
                staged = err == error.PostRenameSyncFailure;
                return err;
            };
            staged = true;
        }
        try codes.runTx(call.services.app, args, insert);
    }
};

pub fn createProvider(call: *Call) anyerror!void {
    const admin = try Admin.fromCall(call) orelse return;
    const app = call.services.app;
    const input = try readInput(call);
    const id = ids.uuidV7(app.io);
    const now = ids.nowMs(app.io);
    const response = try std.json.Stringify.valueAlloc(call.res.arena, .{
        .id = id[0..],
        .name = input.name,
        .issuer = input.issuer,
        .clientId = input.client_id,
        .enabled = input.enabled,
        .createdAt = now,
        .hasSecret = input.client_secret != null,
    }, .{});
    (Create{ .admin = admin, .input = input, .id = &id, .created_at = now }).save(call) catch |err|
        return mutationFailure(call, err);
    call.res.status = 201;
    call.res.header("content-type", "application/json");
    call.res.body = response;
}

const Delete = struct {
    admin: Admin,
    id: []const u8,

    fn run(db: sqlite.Db, args: Delete) !bool {
        try args.admin.validate(db);
        const count = try codes.touched(db, "DELETE FROM oidc_providers WHERE id = ? RETURNING id", &.{.{ .text = args.id }});
        if (count == 0) return false;
        try args.admin.validate(db);
        return true;
    }
};

fn decodedParam(call: *Call, name: []const u8) !?[]const u8 {
    const raw = call.req.param(name) orelse return null;
    return try middleware.percentDecode(call.res.arena, raw);
}

pub fn deleteProvider(call: *Call) anyerror!void {
    const admin = try Admin.fromCall(call) orelse return;
    const id = (try decodedParam(call, "id")) orelse return headers.sendHonoNotFound(call.res);
    const secret = try providerSecret(call, id);
    const removed = codes.runTx(call.services.app, Delete{ .admin = admin, .id = id }, Delete.run) catch |err|
        return mutationFailure(call, err);
    secret.remove() catch |err| {
        if (removed) return mutationFailure(call, err);
        if (err != error.InvalidSecretName) std.log.err("could not clean up an inactive OIDC secret: {t}", .{err});
    };
    if (!removed) return headers.sendError(call.res, 404, "unknown provider");
    try headers.sendJson(call.res, .{ .ok = true });
}

const ClearIdentity = struct {
    admin: Admin,
    id: []const u8,

    fn run(db: sqlite.Db, args: ClearIdentity) !bool {
        try args.admin.validate(db);
        return (try codes.touched(db, "DELETE FROM oidc_identities WHERE user_id = ? RETURNING user_id", &.{.{ .text = args.id }})) != 0;
    }
};

pub fn deleteIdentity(call: *Call) anyerror!void {
    const admin = try Admin.fromCall(call) orelse return;
    const id = (try decodedParam(call, "userId")) orelse return headers.sendHonoNotFound(call.res);
    const removed = codes.runTx(call.services.app, ClearIdentity{ .admin = admin, .id = id }, ClearIdentity.run) catch |err|
        return mutationFailure(call, err);
    if (!removed) return headers.sendError(call.res, 404, "no pin");
    try headers.sendJson(call.res, .{ .ok = true });
}
