//! The hook's telemetry POST: a plain HTTP/1.1 request to the harness server on loopback. It is
//! best effort like the `report` function of guard-hook.ts: no failure here changes the decision,
//! and the whole exchange is cut off after a second.
const std = @import("std");

pub const timeout_ms: i64 = 1000;

pub const Target = struct {
    address: std.Io.net.IpAddress,
    /// `host[:port]` exactly as the URL spelled it.
    authority: []const u8,
    path: []const u8,
};

const proxy_hook_path = "/api/guard/hook";

const Proxy = struct {
    address: std.Io.net.IpAddress,
    userinfo: ?[]const u8,
};

pub fn decimalPort(text: []const u8) ?u16 {
    if (text.len == 0) return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (port == 0) null else port;
}

pub fn parseProxy(url: []const u8) ?Proxy {
    const scheme = "http://";
    if (!std.mem.startsWith(u8, url, scheme)) return null;
    const authority = url[scheme.len..];
    const at = std.mem.findScalar(u8, authority, '@');
    const userinfo = if (at) |i| authority[0..i] else null;
    const host_port = if (at) |i| authority[i + 1 ..] else authority;
    const prefix = "localhost:";
    if (!std.mem.startsWith(u8, host_port, prefix)) return null;
    const port = decimalPort(host_port[prefix.len..]) orelse return null;
    return .{ .address = .{ .ip4 = .loopback(port) }, .userinfo = userinfo };
}

fn decodeUserInfo(input: []const u8, output: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        if (len == output.len) return null;
        const byte = decode: {
            if (input[i] != '%') {
                const byte = input[i];
                if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "-._~!$&'()*+,;=:", byte) == null) return null;
                break :decode byte;
            }
            if (i + 2 >= input.len or !std.ascii.isHex(input[i + 1]) or !std.ascii.isHex(input[i + 2])) return null;
            const escaped = std.fmt.parseInt(u8, input[i + 1 ..][0..2], 16) catch return null;
            i += 2;
            break :decode escaped;
        };
        if (byte <= ' ' or byte >= 0x7f) return null;
        output[len] = byte;
        len += 1;
    }
    return output[0..len];
}

/// `http://127.0.0.1:4100/api/guard/hook`, `http://localhost:4100/...` and `http://[::1]:4100/...`;
/// anything else is not a target.
pub fn parseUrl(url: []const u8) ?Target {
    const scheme = "http://";
    if (!std.mem.startsWith(u8, url, scheme)) return null;
    const rest = url[scheme.len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const path = if (slash < rest.len) rest[slash..] else "/";
    if (std.mem.findAny(u8, url, "\r\n ") != null or authority.len == 0) return null;
    // The run token goes in the request, so only loopback is a target: 127.0.0.0/8, ::1, localhost.
    // TS fetches whatever HARNESS_HOOK_URL says; the server only ever hands out its loopback URL.
    var host: []const u8 = authority;
    var port_text: ?[]const u8 = null;
    var v6 = false;
    if (std.mem.startsWith(u8, authority, "[")) {
        const close = std.mem.findScalar(u8, authority, ']') orelse return null;
        host = authority[1..close];
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return null;
            port_text = after[1..];
        }
        v6 = true;
    } else if (std.mem.findScalarLast(u8, authority, ':')) |c| {
        host = authority[0..c];
        port_text = authority[c + 1 ..];
    }
    const port: u16 = if (port_text) |t| std.fmt.parseInt(u16, t, 10) catch return null else 80;
    const address: std.Io.net.IpAddress = if (v6)
        (if (std.mem.eql(u8, host, "::1")) .{ .ip6 = .loopback(port) } else return null)
    else if (std.mem.eql(u8, host, "localhost"))
        .{ .ip4 = .loopback(port) }
    else blk: {
        const ip = std.Io.net.IpAddress.parseIp4(host, port) catch return null;
        if (ip.ip4.bytes[0] != 127) return null;
        break :blk ip;
    };
    return .{ .address = address, .authority = authority, .path = path };
}

const Event = union(enum) {
    work: void,
    timer: std.Io.Cancelable!void,
};

pub fn proxyAuthorization(userinfo: []const u8, encoded: *[684]u8) ?[]const u8 {
    const separator = std.mem.findScalar(u8, userinfo, ':') orelse return null;
    if (separator == 0 or separator + 1 == userinfo.len) return null;
    var credentials: [513]u8 = undefined;
    const username = decodeUserInfo(userinfo[0..separator], credentials[0..256]) orelse return null;
    if (std.mem.findScalar(u8, username, ':') != null) return null;
    credentials[username.len] = ':';
    const password = decodeUserInfo(userinfo[separator + 1 ..], credentials[username.len + 1 ..][0..256]) orelse return null;
    return std.base64.standard.Encoder.encode(encoded, credentials[0 .. username.len + 1 + password.len]);
}

fn exchange(io: std.Io, target: Target, proxy: ?Proxy, token: []const u8, body: []const u8) void {
    var encoded: [684]u8 = undefined;
    const proxy_authorization = if (proxy) |p| if (p.userinfo) |userinfo|
        proxyAuthorization(userinfo, &encoded) orelse return
    else
        null else null;
    const address = if (proxy) |p| p.address else target.address;
    var stream = address.connect(io, .{ .mode = .stream }) catch return;
    defer stream.close(io);
    var read_buffer: [512]u8 = undefined;
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    var reader = stream.reader(io, &read_buffer);
    const w = &writer.interface;
    if (proxy != null) {
        w.print("POST http://{s}{s} HTTP/1.1\r\nHost: {s}\r\n", .{ target.authority, target.path, target.authority }) catch return;
    } else {
        w.print("POST {s} HTTP/1.1\r\nHost: {s}\r\n", .{ target.path, target.authority }) catch return;
    }
    if (proxy_authorization) |authorization| w.print("Proxy-Authorization: Basic {s}\r\n", .{authorization}) catch return;
    w.print(
        "content-type: application/json\r\nauthorization: Bearer {s}\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n",
        .{ token, body.len },
    ) catch return;
    w.writeAll(body) catch return;
    w.flush() catch return;
    // Wait for the status line so the server has the request before the process exits.
    _ = reader.interface.takeDelimiter('\n') catch return;
}

fn wait(io: std.Io) std.Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(timeout_ms), .awake);
}

/// Sends the report; returns when the server answered, the connection failed or the time is up.
fn post(io: std.Io, target: Target, proxy: ?Proxy, token: []const u8, body: []const u8) void {
    if (std.mem.findAny(u8, token, "\r\n") != null) return;
    var buffer: [2]Event = undefined;
    var select: std.Io.Select(Event) = .init(io, &buffer);
    defer select.cancelDiscard();
    select.concurrent(.work, exchange, .{ io, target, proxy, token, body }) catch return;
    select.concurrent(.timer, wait, .{io}) catch return;
    _ = select.await() catch return;
}

pub fn run(io: std.Io, url: []const u8, token: []const u8, body: []const u8) void {
    const target = parseUrl(url) orelse return;
    post(io, target, null, token, body);
}

pub fn runViaProxy(io: std.Io, url: []const u8, proxy_url: []const u8, token: []const u8, body: []const u8) void {
    const prefix = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, url, prefix) or !std.mem.endsWith(u8, url, proxy_hook_path) or url.len <= prefix.len + proxy_hook_path.len) return;
    const authority_end = url.len - proxy_hook_path.len;
    const port = decimalPort(url[prefix.len..authority_end]) orelse return;
    const proxy = parseProxy(proxy_url) orelse return;
    const target: Target = .{ .address = .{ .ip4 = .loopback(port) }, .authority = url["http://".len..authority_end], .path = proxy_hook_path };
    post(io, target, proxy, token, body);
}
