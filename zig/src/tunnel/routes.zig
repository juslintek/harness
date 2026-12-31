const std = @import("std");
const auth = @import("../auth/middleware.zig");
const headers = @import("../http/headers.zig");
const http = @import("../http/routes.zig");
const ids = @import("../ids.zig");
const config = @import("config.zig");
const provider_mod = @import("provider.zig");
const service = @import("service.zig");

fn steppedUp(call: *http.Call) !bool {
    const actor = call.actor orelse return error.Unauthorized;
    return auth.requireStepUp(call.res, actor, ids.nowMs(call.services.app.io));
}

pub fn get(call: *http.Call) anyerror!void {
    const tunnel = call.services.tunnel orelse return http.notImplemented(call);
    const arena = call.res.arena;
    const detected = tunnel.detect(arena) catch |err| switch (err) {
        error.CommandCleanupPending => return headers.sendError(call.res, 502, "tunnel provider process exit could not be confirmed"),
        else => return err,
    };
    try headers.sendJson(call.res, StatusView{
        .detected = detected,
        .config = try tunnel.readConfig(arena),
        .state = tunnel.status(),
        .commands = .{
            .@"tailscale-serve" = try tunnel.commands(arena, .@"tailscale-serve"),
            .@"tailscale-funnel" = try tunnel.commands(arena, .@"tailscale-funnel"),
            .cloudflare = try tunnel.commands(arena, .cloudflare),
        },
    });
}

const StatusView = struct {
    detected: provider_mod.Detected,
    config: ?config.Config,
    state: service.Status,
    commands: struct {
        @"tailscale-serve": service.Commands,
        @"tailscale-funnel": service.Commands,
        cloudflare: service.Commands,
    },

    pub fn jsonStringify(self: StatusView, stream: anytype) !void {
        try stream.beginObject();
        try stream.objectField("detected");
        try stream.write(self.detected);
        try stream.objectField("config");
        if (self.config) |choice| {
            if (choice.origin == null) {
                try stream.write(.{ .provider = choice.provider });
            } else {
                try stream.write(choice);
            }
        } else {
            try stream.write(null);
        }
        try stream.objectField("running");
        try stream.write(self.state.running);
        if (self.state.cleanupPending) |kind| {
            try stream.objectField("cleanupPending");
            try stream.write(kind);
        }
        try stream.objectField("commands");
        try stream.write(self.commands);
        try stream.endObject();
    }
};

pub fn setup(call: *http.Call) anyerror!void {
    const tunnel = call.services.tunnel orelse return http.notImplemented(call);
    if (!try steppedUp(call)) return;
    const body = try headers.parseBody(std.json.Value, call.req);
    if (body != .object) return error.InvalidBody;
    const name = body.object.get("provider") orelse return error.InvalidBody;
    if (name != .string) return error.InvalidBody;
    const provider = std.meta.stringToEnum(config.Provider, name.string) orelse return error.InvalidBody;
    const origin = if (body.object.get("hostname")) |hostname|
        if (hostname == .string) try config.setupOrigin(call.res.arena, hostname.string) else return error.InvalidBody
    else
        null;
    switch (try tunnel.setup(call.res.arena, .{ .provider = provider, .origin = origin })) {
        .failed => |failure| try headers.sendError(call.res, failure.status, failure.message),
        .ok => |value| try headers.sendJson(call.res, .{
            .provider = provider,
            .origin = value,
            .restartRequired = false,
            .warning = try originWarning(call.res.arena, value),
        }),
    }
}

pub fn start(call: *http.Call) anyerror!void {
    const tunnel = call.services.tunnel orelse return http.notImplemented(call);
    if (!try steppedUp(call)) return;
    const body = try headers.parseBody(std.json.Value, call.req);
    if (body != .object) return error.InvalidBody;
    const confirm = body.object.get("confirm") orelse return error.InvalidBody;
    if (confirm != .bool or !confirm.bool) return error.InvalidBody;
    const public = body.object.get("confirmPublic");
    if (public != null and public.? != .bool) return error.InvalidBody;
    switch (try tunnel.start(call.res.arena, public != null and public.?.bool)) {
        .failed => |failure| try headers.sendError(call.res, failure.status, failure.message),
        .ok => |value| try headers.sendJson(call.res, .{
            .running = value.provider,
            .origin = value.origin,
            .restartRequired = false,
            .warning = try originWarning(call.res.arena, value.origin),
        }),
    }
}

pub fn stop(call: *http.Call) anyerror!void {
    const tunnel = call.services.tunnel orelse return http.notImplemented(call);
    if (!try steppedUp(call)) return;
    switch (try tunnel.stop(call.res.arena)) {
        .failed => |failure| try headers.sendError(call.res, failure.status, failure.message),
        .ok => try headers.sendJson(call.res, .{ .running = @as(?config.Provider, null) }),
    }
}

fn originWarning(arena: std.mem.Allocator, origin: ?[]const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "The origin applies when the tunnel starts; no restart is needed. Passkeys are bound to the hostname, so a localhost passkey does not work on {s}: enrol a new one there with a recovery code or an email code. Localhost remains available to manage or restart the tunnel.", .{origin orelse "the tunnel origin"});
}
