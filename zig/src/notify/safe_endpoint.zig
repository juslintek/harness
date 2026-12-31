const std = @import("std");
const parity = @import("../parity.zig");

const c = std.c;
const net = std.Io.net;
const Allocator = std.mem.Allocator;
const url_padding = "\x00\t\n\r ";

fn blockedV4(bytes: [4]u8) bool {
    const a, const b, _, _ = bytes;
    return a == 0 or a == 10 or a == 127 or
        (a == 100 and b >= 64 and b <= 127) or
        (a == 169 and b == 254) or
        (a == 172 and b >= 16 and b <= 31) or
        (a == 192 and b == 168);
}

fn blockedV6(bytes: [16]u8) bool {
    if ((bytes[0] == 0xfe and bytes[1] & 0xc0 == 0x80) or bytes[0] & 0xfe == 0xfc) return true;
    const prefix = bytes[0..10];
    const compatible = std.mem.allEqual(u8, prefix, 0) and
        ((bytes[10] == 0xff and bytes[11] == 0xff) or (bytes[10] == 0 and bytes[11] == 0));
    const nat64 = std.mem.eql(u8, bytes[0..4], &.{ 0, 0x64, 0xff, 0x9b });
    return (compatible or nat64) and blockedV4(bytes[12..16].*);
}

// Reject excess blocking lookups so a slow resolver cannot occupy the HTTP pool.
var dns_in_flight: std.atomic.Value(u32) = .init(0);

const AddressUse = enum { registration, delivery };
const LookupError = Error || error{DnsLookupFailed};

fn addressAllowed(address: net.IpAddress, use: AddressUse) bool {
    return switch (address) {
        .ip4 => |ip| permittedV4(ip.bytes, use),
        .ip6 => |ip| permittedV6(ip, use),
    };
}

fn permittedV4(bytes: [4]u8, use: AddressUse) bool {
    if (blockedV4(bytes)) return false;
    if (use == .registration) return true;
    const first, const second, const third, _ = bytes;
    return first < 224 and
        !(first == 192 and second == 0 and (third == 0 or third == 2)) and
        !(first == 192 and second == 88 and third == 99) and
        !(first == 198 and (second == 18 or second == 19 or (second == 51 and third == 100))) and
        !(first == 203 and second == 0 and third == 113);
}

fn permittedV6(ip: net.Ip6Address, use: AddressUse) bool {
    if (blockedV6(ip.bytes)) return false;
    if (use == .registration) return true;
    const b = ip.bytes;
    return ip.interface.isNone() and (b[0] & 0xe0) == 0x20 and
        !(b[0] == 0x20 and b[1] == 1 and (b[2] <= 1 or (b[2] == 0x0d and b[3] == 0xb8))) and
        !(b[0] == 0x20 and b[1] == 2) and
        !(b[0] == 0x3f and b[1] == 0xff and (b[2] & 0xf0) == 0);
}

fn resolvedAddress(info: *const c.addrinfo, port: u16) Error!net.IpAddress {
    const sock = info.addr orelse return error.InvalidEndpoint;
    return switch (info.family) {
        c.AF.INET => blk: {
            if (info.addrlen < @sizeOf(c.sockaddr.in)) return error.InvalidEndpoint;
            const ipv4: *const c.sockaddr.in = @ptrCast(@alignCast(sock));
            break :blk .{ .ip4 = .{ .bytes = @bitCast(ipv4.addr), .port = port } };
        },
        c.AF.INET6 => blk: {
            if (info.addrlen < @sizeOf(c.sockaddr.in6)) return error.InvalidEndpoint;
            const ipv6: *const c.sockaddr.in6 = @ptrCast(@alignCast(sock));
            break :blk .{ .ip6 = .{ .bytes = ipv6.addr, .port = port, .interface = .{ .index = ipv6.scope_id } } };
        },
        else => error.InvalidEndpoint,
    };
}

fn selectPublicAddress(addresses: ?*c.addrinfo, port: u16, use: AddressUse) Error!net.IpAddress {
    var current = addresses orelse return error.InvalidEndpoint;
    const first = try resolvedAddress(current, port);
    if (!addressAllowed(first, use)) return error.InvalidEndpoint;
    while (current.next) |next| {
        if (!addressAllowed(try resolvedAddress(next, port), use)) return error.InvalidEndpoint;
        current = next;
    }
    return first;
}

fn resolvePublicAddress(host: [:0]const u8, port: u16, use: AddressUse) LookupError!net.IpAddress {
    const active = dns_in_flight.fetchAdd(1, .acq_rel);
    defer _ = dns_in_flight.fetchSub(1, .acq_rel);
    if (active >= 2) return error.DnsLookupFailed;
    const hints: c.addrinfo = .{
        .flags = .{},
        .family = c.AF.UNSPEC,
        .socktype = c.SOCK.STREAM,
        .protocol = 0,
        .addrlen = 0,
        .addr = null,
        .canonname = null,
        .next = null,
    };
    var addresses: ?*c.addrinfo = null;
    if (@backingInt(c.getaddrinfo(host, null, &hints, &addresses)) != 0) return error.DnsLookupFailed;
    const head = addresses orelse return error.InvalidEndpoint;
    defer c.freeaddrinfo(head);
    return selectPublicAddress(head, port, use);
}

fn hostText(uri: std.Uri, buf: *[256:0]u8) ?[:0]const u8 {
    const raw = (uri.host orelse return null).toRaw(buf) catch return null;
    if (raw.len == 0 or raw.len >= buf.len) return null;
    for (raw, 0..) |byte, i| buf[i] = std.ascii.toLower(byte);
    buf[raw.len] = 0;
    return buf[0..raw.len :0];
}

fn validAuthority(raw: []const u8, uri: std.Uri) bool {
    const suffix = raw[uri.scheme.len..];
    if (!std.mem.startsWith(u8, suffix, "://")) return false;
    const rest = suffix[3..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..end];
    const host = (uri.host orelse return false).percent_encoded;
    if (!std.mem.startsWith(u8, authority, host)) return false;
    const port = authority[host.len..];
    if (port.len == 0) return true;
    if (port[0] != ':' or port.len == 1) return false;
    for (port[1..]) |digit| if (!std.ascii.isDigit(digit)) return false;
    return true;
}

const Parsed = struct {
    uri: std.Uri,
    host: [:0]const u8,
    port: u16,
    secure: bool,
    literal: ?net.IpAddress = null,
};

fn parse(raw: []const u8, test_mode: bool, buffer: *[256:0]u8) Error!Parsed {
    if ((parity.utf16Len(raw) catch return error.InvalidEndpoint) > 2048) return error.InvalidEndpoint;
    const trimmed = std.mem.trim(u8, raw, url_padding);
    const uri = std.Uri.parse(trimmed) catch return error.InvalidEndpoint;
    if (uri.user != null or uri.password != null or !validAuthority(trimmed, uri)) return error.InvalidEndpoint;
    const host = hostText(uri, buffer) orelse return error.InvalidEndpoint;
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const default_port: u16 = if (secure) 443 else 80;
    var endpoint: Parsed = .{ .uri = uri, .host = host, .port = uri.port orelse default_port, .secure = secure };
    if (!secure) {
        if (!test_mode or !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InvalidEndpoint;
        if (!std.mem.eql(u8, host, "localhost") and !std.mem.eql(u8, host, "127.0.0.1")) return error.InvalidEndpoint;
        endpoint.literal = .{ .ip4 = net.Ip4Address.loopback(endpoint.port) };
        return endpoint;
    }
    if (host[0] == '[' and host[host.len - 1] == ']') {
        const encoded = uri.host.?.percent_encoded;
        if (encoded[0] != '[' or std.mem.findScalar(u8, encoded, '%') != null) return error.InvalidEndpoint;
        endpoint.literal = net.IpAddress.parseIp6(host[1 .. host.len - 1], endpoint.port) catch return error.InvalidEndpoint;
    } else if (net.IpAddress.parseIp4(host, endpoint.port)) |literal| {
        endpoint.literal = literal;
    } else |_| {
        for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '.' and byte != '_') return error.InvalidEndpoint;
    }
    return endpoint;
}

fn safe(raw: []const u8, test_mode: bool) bool {
    var host_buffer: [256:0]u8 = undefined;
    const parsed = parse(raw, test_mode, &host_buffer) catch return false;
    if (!parsed.secure) return true;
    if (parsed.literal) |address| return addressAllowed(address, .registration);
    _ = resolvePublicAddress(parsed.host, parsed.port, .registration) catch return false;
    return true;
}

pub fn check(_: std.Io, raw: []const u8, test_mode: bool) Error!void {
    if (!safe(raw, test_mode)) return error.InvalidEndpoint;
}

pub const Error = error{InvalidEndpoint};

pub const DeliveryError = LookupError || Allocator.Error;

pub const DeliveryEndpoint = struct {
    address: net.IpAddress,
    tls_host: []const u8,
    origin: []const u8,
    target: []const u8,
    secure: bool,
};

fn deliveryAuthority(parsed: *Parsed, ipv6_buffer: []u8) Error![]const u8 {
    if (parsed.port == 0) return error.InvalidEndpoint;
    if (parsed.secure and parsed.literal == null) {
        const bare = std.mem.trimEnd(u8, parsed.host, ".");
        net.HostName.validate(parsed.host) catch return error.InvalidEndpoint;
        const last = if (std.mem.findScalarLast(u8, bare, '.')) |dot| bare[dot + 1 ..] else bare;
        const hexadecimal = std.mem.startsWith(u8, last, "0x");
        const digits = if (hexadecimal) last[2..] else last;
        const numeric = for (digits) |byte| {
            if (!(if (hexadecimal) std.ascii.isHex(byte) else std.ascii.isDigit(byte))) break false;
        } else true;
        if (numeric) {
            const literal = net.IpAddress.parseIp4(bare, parsed.port) catch return error.InvalidEndpoint;
            if (!addressAllowed(literal, .delivery)) return error.InvalidEndpoint;
            parsed.literal = literal;
            return bare;
        }
    }
    if (parsed.literal) |literal| {
        if (parsed.secure and !addressAllowed(literal, .delivery)) return error.InvalidEndpoint;
        if (literal == .ip6) {
            const ip: net.Ip6Address.Unresolved = .{ .bytes = literal.ip6.bytes, .interface_name = null };
            return std.fmt.bufPrint(ipv6_buffer, "[{f}]", .{ip}) catch unreachable;
        }
    }
    return parsed.host;
}

fn formatOrigin(arena: Allocator, parsed: Parsed, authority: []const u8) Allocator.Error![]const u8 {
    const default_port: u16 = if (parsed.secure) 443 else 80;
    const scheme = if (parsed.secure) "https" else "http";
    if (parsed.port == default_port) return std.fmt.allocPrint(arena, "{s}://{s}", .{ scheme, authority });
    return std.fmt.allocPrint(arena, "{s}://{s}:{d}", .{ scheme, authority, parsed.port });
}

pub fn deliveryOrigin(arena: Allocator, raw: []const u8, test_mode: bool) (Error || Allocator.Error)![]const u8 {
    var host_buffer: [256:0]u8 = undefined;
    var parsed = try parse(raw, test_mode, &host_buffer);
    var ipv6_buffer: [64]u8 = undefined;
    const authority = try deliveryAuthority(&parsed, &ipv6_buffer);
    return formatOrigin(arena, parsed, authority);
}

const RequestTarget = struct {
    uri: std.Uri,

    fn pathChar(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~!$&'()*+,;=:@/%", byte) != null;
    }

    fn queryChar(byte: u8) bool {
        return byte == '?' or (byte != '\'' and pathChar(byte));
    }

    pub fn format(target: RequestTarget, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const path = target.uri.path.percent_encoded;
        if (path.len == 0) try writer.writeByte('/') else try std.Uri.Component.percentEncode(writer, path, pathChar);
        if (target.uri.query) |query| {
            try writer.writeByte('?');
            try std.Uri.Component.percentEncode(writer, query.percent_encoded, queryChar);
        }
    }
};

pub fn resolveDelivery(arena: Allocator, raw: []const u8, test_mode: bool) DeliveryError!DeliveryEndpoint {
    return resolveDeliveryWith(arena, raw, test_mode, resolvePublicAddress);
}

fn resolveDeliveryWith(arena: Allocator, raw: []const u8, test_mode: bool, resolve: fn ([:0]const u8, u16, AddressUse) LookupError!net.IpAddress) DeliveryError!DeliveryEndpoint {
    var host_buffer: [256:0]u8 = undefined;
    var parsed = try parse(raw, test_mode, &host_buffer);
    var ipv6_buffer: [64]u8 = undefined;
    const authority = try deliveryAuthority(&parsed, &ipv6_buffer);
    const address = parsed.literal orelse try resolve(parsed.host, parsed.port, .delivery);
    const tls_host = if (authority[0] == '[') authority[1 .. authority.len - 1] else std.mem.trimEnd(u8, authority, ".");
    const origin = try formatOrigin(arena, parsed, authority);
    errdefer arena.free(origin);
    const host = try arena.dupe(u8, tls_host);
    errdefer arena.free(host);
    return .{
        .address = address,
        .tls_host = host,
        .origin = origin,
        .target = try std.fmt.allocPrint(arena, "{f}", .{RequestTarget{ .uri = parsed.uri }}),
        .secure = parsed.secure,
    };
}

pub fn label(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const uri = std.Uri.parse(std.mem.trim(u8, raw, url_padding)) catch return "browser";
    var buffer: [256:0]u8 = undefined;
    const host = hostText(uri, &buffer) orelse return "browser";
    if (uri.port) |port| {
        if (!((port == 80 and std.ascii.eqlIgnoreCase(uri.scheme, "http")) or
            (port == 443 and std.ascii.eqlIgnoreCase(uri.scheme, "https"))))
            return std.fmt.allocPrint(arena, "{s}:{d}", .{ host, port });
    }
    return arena.dupe(u8, host);
}

test "notify endpoint: public HTTPS and the fixture-only HTTP loopback" {
    const expect = std.testing.expect;
    try expect(safe("https://8.8.8.8/relay", false));
    try expect(safe("https://[2606:4700::1111]/relay", false));
    try expect(safe("http://127.0.0.1:9/relay", true));
    try expect(safe("http://localhost:9/relay", true));
    try expect(!safe("http://127.0.0.1:9/relay", false));
    try expect(!safe("http://localhost:9/relay", false));
    try expect(!safe("http://127.0.0.2:9/relay", true));
    try expect(!safe("http://[::1]:9/relay", true));
    try expect(!safe("https://localhost/relay", true));
    try expect(!safe("https://10.0.0.1/relay", true));
    try expect(!safe("https://[::ffff:10.0.0.1]/relay", true));
    try expect(!safe("https://[64:ff9b::a00:1]/relay", true));
    try expect(!safe("https://[fc00::1]/relay", true));
    try expect(!safe("https://[fe80::1]/relay", true));
    try expect(!safe("https://any@8.8.8.8/relay", true));
    try expect(!safe("https://[2606:4700::1111]suffix/relay", false));
    try expect(!safe("https://8.8.8.8:4_43/relay", false));
}

test "notify resolver streams empty, mixed and long address lists" {
    try std.testing.expectError(error.InvalidEndpoint, selectPublicAddress(null, 443, .registration));

    var sockets: [18]c.sockaddr.in = undefined;
    var addresses: [18]c.addrinfo = undefined;
    for (&sockets, &addresses, 0..) |*sock, *address, index| {
        sock.* = .{ .port = 443, .addr = @bitCast([4]u8{ 93, 184, 216, 34 }) };
        address.* = .{
            .flags = .{},
            .family = c.AF.INET,
            .socktype = c.SOCK.STREAM,
            .protocol = 0,
            .addrlen = @sizeOf(c.sockaddr.in),
            .canonname = null,
            .addr = @ptrCast(sock),
            .next = if (index + 1 < addresses.len) &addresses[index + 1] else null,
        };
    }
    const selected = try selectPublicAddress(&addresses[0], 8443, .registration);
    try std.testing.expectEqual(net.Ip4Address{ .bytes = .{ 93, 184, 216, 34 }, .port = 8443 }, selected.ip4);
    sockets[9].addr = @bitCast([4]u8{ 10, 0, 0, 1 });
    try std.testing.expectError(error.InvalidEndpoint, selectPublicAddress(&addresses[0], 443, .delivery));
    sockets[9].addr = sockets[0].addr;
    addresses[12].addr = null;
    try std.testing.expectError(error.InvalidEndpoint, selectPublicAddress(&addresses[0], 443, .registration));
}

test "notify delivery endpoint pins a vetted address and formats the origin and request target offline" {
    const Fixture = struct {
        fn lookup(host: [:0]const u8, port: u16, use: AddressUse) LookupError!net.IpAddress {
            std.debug.assert(std.mem.eql(u8, host, "push.example") and port == 8443 and use == .delivery);
            return net.IpAddress.parseIp4("8.8.8.8", port) catch unreachable;
        }

        fn unavailable(_: [:0]const u8, _: u16, _: AddressUse) LookupError!net.IpAddress {
            return error.DnsLookupFailed;
        }
    };
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const raw = " HTTPS://Push.Example:08443/send%2Fnext/café?token=a%2Bb c#unused ";
    const endpoint = try resolveDeliveryWith(arena, raw, false, Fixture.lookup);
    try std.testing.expect(endpoint.secure);
    try std.testing.expectEqual(net.Ip4Address{ .bytes = .{ 8, 8, 8, 8 }, .port = 8443 }, endpoint.address.ip4);
    try std.testing.expectEqualStrings("push.example", endpoint.tls_host);
    try std.testing.expectEqualStrings("https://push.example:8443", endpoint.origin);
    try std.testing.expectEqualStrings(endpoint.origin, try deliveryOrigin(arena, raw, false));
    try std.testing.expectEqualStrings("/send%2Fnext/caf%C3%A9?token=a%2Bb%20c", endpoint.target);
    try std.testing.expectError(error.DnsLookupFailed, resolveDeliveryWith(arena, raw, false, Fixture.unavailable));

    const literal = try resolveDelivery(arena, "https://[2606:4700:0:0:0:0:0:1111]:443?x=1#unused", false);
    try std.testing.expectEqual(@as(u16, 443), literal.address.ip6.port);
    try std.testing.expectEqualStrings("2606:4700::1111", literal.tls_host);
    try std.testing.expectEqualStrings("https://[2606:4700::1111]", literal.origin);
    try std.testing.expectEqualStrings("/?x=1", literal.target);

    const local = try resolveDelivery(arena, "http://localhost:9000/push", true);
    try std.testing.expect(!local.secure);
    try std.testing.expectEqual(net.Ip4Address.loopback(9000), local.address.ip4);
    try std.testing.expectError(error.InvalidEndpoint, resolveDelivery(arena, "http://localhost:9000/push", false));
}
