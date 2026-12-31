const std = @import("std");
const Io = std.Io;
const net = Io.net;
const App = @import("../app.zig").App;
const sessions = @import("../auth/sessions.zig");
const guard = @import("../guard/routes.zig");
const mcp = @import("../mcp/server.zig");
const Hub = @import("../realtime/hub.zig").Hub;
const tokens = @import("../mcp/tokens.zig");
const headers = @import("headers.zig");
const log = std.log.scoped(.run_listener);

const max_connections = 8;
const max_head_bytes = 8 * 1024;
const max_headers = 32;
const max_body_bytes = @import("server.zig").max_request_body_bytes;
const socket_deadline: Io.Duration = .fromSeconds(2);

pub const Context = struct {
    app: *App,
    deps: mcp.Deps,
    hub: ?*Hub = null,
    home: ?[]const u8 = null,
    admission_abort: ?*Io.Event = null,
};

pub const Listener = struct {
    gpa: std.mem.Allocator,
    io: Io,
    context: Context,
    bound: net.Server,
    callback_hash: [64]u8,
    database_token: [tokens.token_len]u8,
    admission: Io.Group = .init,
    connections: Io.Group = .init,
    active: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    serving: std.atomic.Value(bool) = .init(true),

    pub fn start(gpa: std.mem.Allocator, io: Io, context: Context, callback_token: *const [tokens.token_len]u8, database_token: *const [tokens.token_len]u8) !*Listener {
        const self = try gpa.create(Listener);
        errdefer gpa.destroy(self);
        const address: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
        var bound = try address.listen(io, .{ .kernel_backlog = max_connections });
        errdefer bound.deinit(io);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .context = context,
            .bound = bound,
            .callback_hash = sessions.tokenHash(callback_token),
            .database_token = database_token.*,
        };
        errdefer std.crypto.secureZero(u8, &self.database_token);
        self.admission.concurrent(io, accept, .{self}) catch |err| {
            log.warn("could not schedule listener admission: {s}", .{@errorName(err)});
            return err;
        };
        return self;
    }

    pub fn port(self: *const Listener) u16 {
        return self.bound.socket.address.getPort();
    }

    pub fn admissionFailed(self: *const Listener) bool {
        return self.failed.load(.acquire);
    }

    pub fn deinit(self: *Listener) void {
        _ = self.stop();
    }

    pub fn stop(self: *Listener) bool {
        self.quiesce();
        const failed = self.admissionFailed();
        self.bound.deinit(self.io);
        self.gpa.destroy(self);
        return failed;
    }

    pub fn quiesce(self: *Listener) void {
        self.serving.store(false, .release);
        self.admission.cancel(self.io);
        std.crypto.secureZero(u8, &self.database_token);
    }

    fn accept(self: *Listener) Io.Cancelable!void {
        defer self.connections.cancel(self.io);
        self.acceptLoop() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                self.serving.store(false, .release);
                self.failed.store(true, .release);
                if (self.context.admission_abort) |abort| abort.set(self.io);
                log.warn("listener admission stopped: {s}", .{@errorName(err)});
            },
        };
    }

    fn acceptLoop(self: *Listener) !void {
        const io = self.io;
        while (true) {
            try io.checkCancel();
            const stream = self.bound.accept(io) catch |err| switch (err) {
                error.ConnectionAborted => continue,
                else => return err,
            };
            io.checkCancel() catch {
                stream.close(io);
                return error.Canceled;
            };
            if (self.active.load(.monotonic) >= max_connections) {
                stream.close(io);
                continue;
            }
            _ = self.active.fetchAdd(1, .monotonic);
            self.connections.concurrent(io, serve, .{ self, stream }) catch |err| {
                _ = self.active.fetchSub(1, .monotonic);
                stream.close(io);
                return err;
            };
        }
    }

    fn serve(self: *Listener, stream: net.Stream) Io.Cancelable!void {
        const io = self.io;
        defer _ = self.active.fetchSub(1, .monotonic);
        defer stream.close(io);
        if (!self.serving.load(.acquire)) return;

        var deadline: Io.Group = .init;
        const expires: Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = socket_deadline, .clock = .awake }) };
        deadline.concurrent(io, expire, .{ io, stream, expires }) catch |err| {
            log.warn("could not schedule connection deadline: {s}", .{@errorName(err)});
            return;
        };
        defer deadline.cancel(io);

        var read_buf: [max_head_bytes]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http.receiveHead() catch |err| {
            switch (err) {
                error.ReadFailed => if (reader.err != null and reader.err.? == error.Canceled) return error.Canceled,
                error.HttpHeadersOversize => try rejectHead(io, stream, &writer.interface, .request_header_fields_too_large, "too many headers"),
                error.HttpHeadersInvalid => try rejectHead(io, stream, &writer.interface, .bad_request, "invalid request"),
                else => {},
            }
            return;
        };

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const route = Route.parse(request.head.target);
        self.handle(route, &request, &reader, arena_state.allocator()) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.WriteFailed => return,
            else => {
                const mapped = headers.mapError(err);
                if (mapped.status >= 500) log.warn("listener request failed: {s}", .{@errorName(err)});
                route.reject(&request, @fromBackingInt(@intCast(mapped.status)), mapped.message) catch {};
            },
        };
    }

    fn handle(self: *Listener, route: Route, request: *std.http.Server.Request, reader: *const net.Stream.Reader, arena: std.mem.Allocator) !void {
        const had_expectation = request.head.expect != null;
        request.head.expect = null;

        if (route == .unknown) return route.reject(request, .not_found, "not_found");
        if (request.head.method != .POST) return route.reject(request, .method_not_allowed, "method not allowed");

        var host: ?[]const u8 = null;
        var auth: ?[]const u8 = null;
        var metadata: mcp.Headers = .{ .accept = null, .content_type = null, .protocol_version = null };
        var it = request.iterateHeaders();
        var count: usize = 0;
        while (it.next()) |header| {
            count += 1;
            if (count > max_headers) return route.reject(request, .request_header_fields_too_large, "too many headers");
            if (std.ascii.eqlIgnoreCase(header.name, "host")) {
                if (host != null) return route.reject(request, .forbidden, "forbidden host");
                host = header.value;
            } else if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                if (auth != null) return route.reject(request, .unauthorized, "unauthorized");
                auth = header.value;
            } else if (std.ascii.eqlIgnoreCase(header.name, "transfer-encoding") or
                std.ascii.eqlIgnoreCase(header.name, "upgrade"))
            {
                return route.reject(request, .bad_request, "invalid framing");
            } else if (route == .mcp) {
                if (std.ascii.eqlIgnoreCase(header.name, "accept")) metadata.accept = header.value;
                if (std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version")) metadata.protocol_version = header.value;
            }
        }

        var host_buf: [21]u8 = undefined;
        const expected_host = try std.fmt.bufPrint(&host_buf, "127.0.0.1:{d}", .{self.port()});
        if (!std.mem.eql(u8, host orelse "", expected_host)) return route.reject(request, .forbidden, "forbidden host");
        const value = auth orelse return route.reject(request, .unauthorized, "unauthorized");
        const prefix = "Bearer ";
        if (value.len != prefix.len + tokens.token_len or !std.mem.startsWith(u8, value, prefix))
            return route.reject(request, .unauthorized, "unauthorized");
        const token = value[prefix.len..][0..tokens.token_len].*;
        if (!std.crypto.timing_safe.eql([64]u8, self.callback_hash, sessions.tokenHash(&token)))
            return route.reject(request, .unauthorized, "unauthorized");

        if (had_expectation) return route.reject(request, .expectation_failed, "expectation failed");
        if (request.head.transfer_compression != .identity)
            return route.reject(request, .unsupported_media_type, "unsupported content encoding");
        const length = request.head.content_length orelse 0;
        if (length > max_body_bytes) return route.reject(request, .payload_too_large, "body too large");

        if (route == .mcp) {
            metadata.content_type = request.head.content_type;
            if (metadata.accept) |accept_value| metadata.accept = try arena.dupe(u8, accept_value);
            if (metadata.content_type) |content_type| metadata.content_type = try arena.dupe(u8, content_type);
            if (metadata.protocol_version) |version| metadata.protocol_version = try arena.dupe(u8, version);
        }
        const body = try arena.alloc(u8, @intCast(length));
        if (body.len != 0) {
            const input = request.readerExpectNone(&.{});
            input.readSliceAll(body) catch {
                if (reader.err != null and reader.err.? == error.Canceled) return error.Canceled;
                return route.reject(request, .bad_request, "invalid body");
            };
        }
        try self.io.checkCancel();
        const context = &self.context;
        if (!self.serving.load(.acquire)) return;
        const identity = try tokens.verify(context.app, arena, &self.database_token) orelse return route.reject(request, .unauthorized, "unauthorized");
        try self.io.checkCancel();
        if (!self.serving.load(.acquire)) return;
        if (route == .guard_hook) {
            try guard.hookPost(context.app, arena, identity, body);
            return respond(request, .ok, "application/json", "{\"ok\":true}");
        }
        const reply = try mcp.postWithRealtime(.{
            .arena = arena,
            .app = context.app,
            .deps = &context.deps,
            .home = context.home,
            .identity = identity,
            .run_abort = context.admission_abort,
        }, context.hub, metadata, body);
        return respond(request, @fromBackingInt(@intCast(reply.status)), "application/json", reply.body);
    }
};

fn rejectHead(io: Io, stream: net.Stream, writer: *Io.Writer, status: std.http.Status, message: []const u8) Io.Cancelable!void {
    writeHeadError(writer, status, message) catch return;
    stream.shutdown(io, .send) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    var discard: [max_head_bytes]u8 = undefined;
    var reader = stream.reader(io, &.{});
    _ = reader.interface.readSliceShort(&discard) catch {
        if (reader.err != null and reader.err.? == error.Canceled) return error.Canceled;
        return;
    };
}

fn expire(io: Io, stream: net.Stream, expires: Io.Timeout) Io.Cancelable!void {
    try expires.sleep(io);
    stream.shutdown(io, .both) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.ConnectionAborted, error.ConnectionResetByPeer, error.SocketUnconnected => {},
        else => log.warn("could not shut down expired connection: {s}", .{@errorName(err)}),
    };
}

fn respond(request: *std.http.Server.Request, status: std.http.Status, content_type: []const u8, body: []const u8) !void {
    var extra = [_]std.http.Header{
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "content-type", .value = content_type },
        undefined,
    };
    var count: usize = if (body.len > 0) 2 else 1;
    const advised: ?std.http.Header = switch (status) {
        .method_not_allowed => .{ .name = "allow", .value = "POST" },
        .unauthorized => .{ .name = "www-authenticate", .value = "Bearer" },
        else => null,
    };
    if (advised) |header| {
        extra[count] = header;
        count += 1;
    }
    try request.respond(body, .{ .status = status, .keep_alive = false, .extra_headers = extra[0..count] });
}

const Route = enum {
    mcp,
    guard_hook,
    unknown,

    fn parse(target: []const u8) Route {
        if (std.mem.eql(u8, target, "/mcp")) return .mcp;
        if (std.mem.eql(u8, target, "/api/guard/hook")) return .guard_hook;
        return .unknown;
    }

    fn reject(route: Route, request: *std.http.Server.Request, status: std.http.Status, message: []const u8) !void {
        if (route == .mcp) return respond(request, status, "text/plain;charset=utf-8", message);
        var buffer: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&buffer, "{{\"error\":\"{s}\"}}", .{message});
        return respond(request, status, "application/json", body);
    }
};

fn writeHeadError(out: *Io.Writer, status: std.http.Status, message: []const u8) !void {
    try out.print("HTTP/1.1 {d} {s}\r\nconnection: close\r\ncache-control: no-store\r\ncontent-type: text/plain;charset=utf-8\r\ncontent-length: {d}\r\n\r\n{s}", .{
        @backingInt(status), status.phrase() orelse "", message.len, message,
    });
    try out.flush();
}
