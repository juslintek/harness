const std = @import("std");
const hook_http = @import("guard/hook_http.zig");
const keys = @import("agents/keys.zig");

pub const std_options: std.Options = .{ .http_disable_tls = true };

const max_body_bytes = 1024 * 1024;
const max_batch = 100;
const token_len = std.base64.url_safe_no_pad.Encoder.calcSize(32);
const request_timeout_ms = 6000;

pub fn main(init: std.process.Init) u8 {
    if (run(init)) return 0 else |err| switch (err) {
        error.InvalidConfiguration => {
            std.debug.print("harness-mcp-stdio: invalid MCP URL, bearer or SRT proxy configuration\n", .{});
            return 2;
        },
        error.InvalidDesktopConfiguration => {
            std.debug.print("usage: harness-mcp-stdio --home <harness home> --port <instance port>\n", .{});
            return 2;
        },
        error.DesktopNotLinked => {
            std.debug.print("harness-mcp-stdio: no valid desktop token in secrets.json. Link again from Harness.\n", .{});
            return 1;
        },
        else => {
            std.debug.print("harness-mcp-stdio: {t}\n", .{err});
            return 1;
        },
    }
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 1) {
        if (args.len != 5 or !std.mem.eql(u8, args[1], "--home") or
            !std.fs.path.isAbsolute(args[2]) or !std.mem.eql(u8, args[3], "--port"))
            return error.InvalidDesktopConfiguration;
        const port = hook_http.decimalPort(args[4]) orelse return error.InvalidDesktopConfiguration;
        const token = (try keys.readDesktopToken(init.io, arena, args[2])) orelse return error.DesktopNotLinked;
        if (!isBearer(token)) return error.DesktopNotLinked;
        const local: std.Uri = .{ .scheme = "http", .host = .{ .raw = "127.0.0.1" }, .port = port, .path = .{ .raw = "/mcp/local" } };
        return runTransport(init, local, token, null);
    }

    const env = init.environ_map;
    const url = env.get("HARNESS_MCP_URL") orelse return error.InvalidConfiguration;
    const target = parseTarget(url) orelse return error.InvalidConfiguration;
    const token = env.get("HARNESS_MCP_TOKEN") orelse return error.InvalidConfiguration;
    if (!isBearer(token)) return error.InvalidConfiguration;
    const proxy_url = env.get("HTTP_PROXY") orelse env.get("http_proxy") orelse return error.InvalidConfiguration;
    const srt_proxy = hook_http.parseProxy(proxy_url) orelse return error.InvalidConfiguration;
    const proxy_port = srt_proxy.address.getPort();
    if (proxy_port == target.port.?) return error.InvalidConfiguration;

    var proxy_auth: ["Basic ".len + 684]u8 = undefined;
    @memcpy(proxy_auth[0.."Basic ".len], "Basic ");
    const proxy_authorization = if (srt_proxy.userinfo) |userinfo| auth: {
        const encoded = hook_http.proxyAuthorization(userinfo, proxy_auth["Basic ".len..]) orelse return error.InvalidConfiguration;
        break :auth proxy_auth[0 .. "Basic ".len + encoded.len];
    } else null;
    var proxy: std.http.Client.Proxy = .{
        .protocol = .plain,
        .host = .{ .bytes = "127.0.0.1" },
        .authorization = proxy_authorization,
        .port = proxy_port,
        .supports_connect = false,
    };
    try runTransport(init, target, token, &proxy);
}

fn runTransport(init: std.process.Init, target: std.Uri, token: []const u8, proxy: ?*std.http.Client.Proxy) !void {
    var authorization_buffer: ["Bearer ".len + token_len]u8 = undefined;
    const authorization = try std.fmt.bufPrint(&authorization_buffer, "Bearer {s}", .{token});
    var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io, .http_proxy = proxy };
    defer client.deinit();
    const in_buffer = try init.gpa.alloc(u8, max_body_bytes + 1);
    defer init.gpa.free(in_buffer);
    var out_buffer: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, in_buffer);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    try proxyLines(&client, target, authorization, &stdin.interface, &stdout.interface);
}

fn parseTarget(url: []const u8) ?std.Uri {
    const prefix = "http://127.0.0.1:";
    const path = "/mcp";
    if (!std.mem.startsWith(u8, url, prefix) or !std.mem.endsWith(u8, url, path) or
        url.len <= prefix.len + path.len) return null;
    const port = hook_http.decimalPort(url[prefix.len .. url.len - path.len]) orelse return null;
    return .{ .scheme = "http", .host = .{ .raw = "127.0.0.1" }, .port = port, .path = .{ .raw = path } };
}

fn isBearer(token: []const u8) bool {
    if (token.len != token_len) return false;
    for (token) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn proxyLines(client: *std.http.Client, target: std.Uri, authorization: []const u8, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    while (true) {
        const line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try writeLine(out, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32600,\"message\":\"request too long\"},\"id\":null}");
                _ = try in.discardDelimiterLimit('\n', .limited(2 * max_body_bytes));
                _ = in.takeByte() catch |e| switch (e) {
                    error.EndOfStream => return,
                    else => return e,
                };
                continue;
            },
            else => return err,
        } orelse return;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var arena: std.heap.ArenaAllocator = .init(client.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const input = parseJson(a, trimmed) catch {
            try writeLine(out, try rpcError(a, -32700, "invalid JSON"));
            continue;
        };
        const rpc = RequestIds.init(input) catch |err| {
            try writeLine(out, try rpcError(a, -32600, @errorName(err)));
            continue;
        };
        const answer = exchange(a, client, target, authorization, trimmed, &rpc) catch |err| failed: {
            if (rpc.count == 0) std.debug.print("harness-mcp-stdio: no-reply exchange failed: {t}\n", .{err});
            break :failed try rpc.failure(a, @errorName(err));
        };
        if (answer.len > 0) try writeLine(out, answer);
    }
}

fn writeLine(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeAll(text);
    try out.writeByte('\n');
    try out.flush();
}

const Event = union(enum) {
    response: anyerror![]const u8,
    timeout: std.Io.Cancelable!void,
};

fn exchange(a: std.mem.Allocator, client: *std.http.Client, target: std.Uri, authorization: []const u8, line: []const u8, rpc: *const RequestIds) ![]const u8 {
    var events: [2]Event = undefined;
    var select: std.Io.Select(Event) = .init(client.io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.timeout, wait, .{client.io});
    try select.concurrent(.response, post, .{ a, client, target, authorization, line, rpc });
    return switch (try select.await()) {
        .response => |response| response,
        .timeout => error.ProxyRequestTimedOut,
    };
}

fn wait(io: std.Io) std.Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(request_timeout_ms), .awake);
}

fn post(a: std.mem.Allocator, client: *std.http.Client, target: std.Uri, authorization: []const u8, line: []const u8, rpc: *const RequestIds) ![]const u8 {
    var request = try client.request(.POST, target, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .accept_encoding = .{ .override = "identity" },
            .authorization = .{ .override = authorization },
            .content_type = .{ .override = "application/json" },
        },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
    });
    defer request.deinit();
    request.transfer_encoding = .{ .content_length = line.len };
    var writer = try request.sendBodyUnflushed(&.{});
    try writer.writer.writeAll(line);
    try writer.end();
    try request.connection.?.flush();
    var response = try request.receiveHead(&.{});
    if (response.head.status.class() == .redirect) return error.ProxyRedirectRefused;
    if (response.head.status == .accepted) {
        if (rpc.count == 0) return "";
        return error.MissingProxyResponse;
    }
    const allow_result = response.head.status.class() == .success;
    if (response.head.content_encoding != .identity) return error.UnsupportedResponseEncoding;
    if (response.head.content_length) |length| {
        if (length > max_body_bytes) return error.ResponseTooLong;
    }
    var transfer_buffer: [256]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    const bytes = reader.allocRemaining(a, .limited(max_body_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.ResponseTooLong,
        else => return err,
    };
    const text = std.mem.trim(u8, bytes, " \r\n\t");
    if (std.mem.findAny(u8, text, "\r\n") != null) return error.InvalidProxyResponse;
    const value = try parseJson(a, text);
    if (rpc.matches(value, allow_result)) return text;
    return error.InvalidProxyResponse;
}

fn parseJson(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    var scanner = std.json.Scanner.initCompleteInput(a, text);
    defer scanner.deinit();
    while (try scanner.next() != .end_of_document) {
        if (scanner.stackHeight() > 128) return error.JsonTooDeep;
    }
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

fn isJsonRpc(object: std.json.ObjectMap) bool {
    const version = object.get("jsonrpc") orelse return false;
    return version == .string and std.mem.eql(u8, version.string, "2.0");
}

const Id = union(enum) {
    number: i64,
    string: []const u8,

    fn from(value: std.json.Value) ?Id {
        const max = 9007199254740991;
        return switch (value) {
            .string => |str| .{ .string = str },
            .integer => |n| if (-max <= n and n <= max) .{ .number = n } else null,
            .float => |f| if (@floor(f) == f and @abs(f) <= max) .{ .number = @intFromFloat(f) } else null,
            else => null,
        };
    }

    fn eql(a: Id, b: Id) bool {
        return switch (a) {
            .number => |n| b == .number and n == b.number,
            .string => |str| b == .string and std.mem.eql(u8, str, b.string),
        };
    }
};

const RequestIds = struct {
    batch: bool,
    ids: [max_batch]Id = undefined,
    count: usize = 0,

    fn init(value: std.json.Value) !RequestIds {
        var rpc: RequestIds = .{ .batch = value == .array };
        const items = if (rpc.batch) value.array.items else &.{value};
        if (items.len > max_batch) return error.RequestBatchTooLong;
        var one_way: usize = 0;
        for (items) |item| {
            if (item != .object or !isJsonRpc(item.object)) continue;
            const object = item.object;
            const method = object.get("method") orelse {
                if (responseId(item, true) != null) one_way += 1;
                continue;
            };
            if (method != .string) continue;
            const params = object.get("params");
            if (params != null and params.? != .object) continue;
            const fields: usize = if (params == null) 2 else 3;
            if (object.get("id")) |value_id| {
                if (object.count() != fields + 1) continue;
                const id = Id.from(value_id) orelse continue;
                rpc.ids[rpc.count] = id;
                rpc.count += 1;
            } else if (object.count() == fields) {
                one_way += 1;
            }
        }
        if (rpc.count == 0 and (items.len == 0 or one_way != items.len)) return error.InvalidRequest;
        return rpc;
    }

    fn matches(rpc: *const RequestIds, value: std.json.Value, allow_result: bool) bool {
        if (value == .array and !rpc.batch) return false;
        const items = if (value == .array) value.array.items else &.{value};
        if (items.len != rpc.count or items.len == 0) return false;
        var matched = @as([max_batch]bool, @splat(false));
        for (items) |item| {
            const id = responseId(item, allow_result) orelse return false;
            for (rpc.ids[0..rpc.count], matched[0..rpc.count]) |expected, *used| {
                if (used.* or !id.eql(expected)) continue;
                used.* = true;
                break;
            } else return false;
        }
        return true;
    }

    fn failure(rpc: *const RequestIds, a: std.mem.Allocator, reason: []const u8) ![]const u8 {
        if (rpc.count == 0) return "";
        var out: std.Io.Writer.Allocating = .init(a);
        var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        if (rpc.batch) try jw.beginArray();
        for (rpc.ids[0..rpc.count]) |id| {
            const value: std.json.Value = switch (id) {
                .number => |n| .{ .integer = n },
                .string => |str| .{ .string = str },
            };
            try jw.write(rpcErrorValue(value, -32603, reason));
        }
        if (rpc.batch) try jw.endArray();
        return out.written();
    }
};

fn responseId(value: std.json.Value, allow_result: bool) ?Id {
    if (value != .object or !isJsonRpc(value.object) or value.object.count() != 3) return null;
    const object = value.object;
    const id = Id.from(object.get("id") orelse return null) orelse return null;
    if (object.get("result")) |result| return if (allow_result and result == .object) id else null;
    const err = object.get("error") orelse return null;
    if (err != .object) return null;
    const detail = err.object;
    const code = Id.from(detail.get("code") orelse return null) orelse return null;
    const message = detail.get("message") orelse return null;
    const fields: usize = if (detail.contains("data")) 3 else 2;
    return if (detail.count() == fields and code == .number and message == .string) id else null;
}

fn rpcErrorValue(id: std.json.Value, code: i64, reason: []const u8) struct {
    jsonrpc: []const u8,
    @"error": struct { code: i64, message: []const u8 },
    id: std.json.Value,
} {
    return .{ .jsonrpc = "2.0", .@"error" = .{ .code = code, .message = reason }, .id = id };
}

fn rpcError(a: std.mem.Allocator, code: i64, reason: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, rpcErrorValue(.null, code, reason), .{});
}

test "sandbox MCP destination is an explicit IPv4 loopback endpoint" {
    const expect = std.testing.expect;
    try expect(parseTarget("http://127.0.0.1:8080/mcp").?.port.? == 8080);
    for ([_][]const u8{
        "http://127.0.0.1/mcp",             "http://127.0.0.1:0/mcp",
        "http://127.0.0.1:65536/mcp",       "http://127.0.0.1:08_0/mcp",
        "http://127.0.0.1:80/mcp?x=1",      "http://127.0.0.1:80/mcp#fragment",
        "http://127.0.0.1:80/mcp/other",    "http://localhost:80/mcp",
        "http://127.0.0.2:80/mcp",          "http://[::1]:80/mcp",
        "https://127.0.0.1:80/mcp",         "http://user@127.0.0.1:80/mcp",
        "http://127.0.0.1:80/anything/mcp",
    }) |url| try expect(parseTarget(url) == null);
}

test "sandbox MCP proxy failures retain batch request IDs and omit notifications" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
    const first = "{\"jsonrpc\":\"2.0\",\"id\":\"quoted\\\"id\",\"method\":\"tools/list\"}";
    const second = "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"ping\"}";
    const absent = try RequestIds.init(try parseJson(a, notification));
    try std.testing.expectEqualStrings("", try absent.failure(a, "ProxyRedirectRefused"));
    const rpc = try RequestIds.init(try parseJson(a, "[" ++ first ++ "," ++ notification ++ "," ++ second ++ "]"));
    const errors = try parseJson(a, try rpc.failure(a, "ProxyRedirectRefused"));
    try std.testing.expectEqual(@as(usize, 2), errors.array.items.len);
    try std.testing.expectEqualStrings("quoted\"id", errors.array.items[0].object.get("id").?.string);
    try std.testing.expectEqual(@as(i64, 12), errors.array.items[1].object.get("id").?.integer);
    try std.testing.expectEqual(@as(i64, -32603), errors.array.items[0].object.get("error").?.object.get("code").?.integer);
}

test "sandbox MCP responses correlate a bounded batch once per requested ID" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const batch = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"method\":\"ping\"}]";
    const rpc = try RequestIds.init(try parseJson(a, batch));
    const first = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
    const second = "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"error\":{\"code\":-32601,\"message\":\"unknown method\",\"data\":null}}";
    const invalid = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}";
    try std.testing.expect(rpc.matches(try parseJson(a, "[" ++ second ++ "," ++ first ++ "]"), true));
    try std.testing.expect(!rpc.matches(try parseJson(a, "[" ++ second ++ "," ++ first ++ "]"), false));
    try std.testing.expect(!rpc.matches(try parseJson(a, "[" ++ first ++ "," ++ first ++ "]"), true));
    try std.testing.expect(!rpc.matches(try parseJson(a, "[" ++ first ++ "]"), true));
    try std.testing.expect(!rpc.matches(try parseJson(a, "[" ++ invalid ++ "," ++ second ++ "]"), true));
}

test "sandbox MCP forwards client replies and notifications without expecting a response" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
    const failure = "{\"jsonrpc\":\"2.0\",\"id\":\"remote\",\"error\":{\"code\":-32601,\"message\":\"unknown method\"}}";
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
    const rpc = try RequestIds.init(try parseJson(a, "[" ++ result ++ "," ++ failure ++ "," ++ notification ++ "]"));
    try std.testing.expectEqual(@as(usize, 0), rpc.count);
    try std.testing.expectEqualStrings("", try rpc.failure(a, "ProxyRedirectRefused"));
    const invalid = try parseJson(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}");
    try std.testing.expectError(error.InvalidRequest, RequestIds.init(invalid));
}
