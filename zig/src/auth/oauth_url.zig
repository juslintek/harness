const std = @import("std");
const ada = @import("ada");
const Field = @import("oidc_transport.zig").Field;

fn bytes(value: ada.ada_string) []const u8 {
    return if (value.length == 0) "" else value.data[0..value.length];
}

pub fn validRedirect(raw: []const u8) bool {
    const url = ada.ada_parse(raw.ptr, raw.len) orelse return false;
    defer ada.ada_free(url);
    if (!ada.ada_is_valid(url) or ada.ada_get_hash(url).length != 0 or
        ada.ada_get_username(url).length != 0 or ada.ada_get_password(url).length != 0) return false;
    const protocol = bytes(ada.ada_get_protocol(url));
    const host = bytes(ada.ada_get_hostname(url));
    if (std.mem.eql(u8, protocol, "https:")) return host.len != 0;
    return std.mem.eql(u8, protocol, "http:") and
        (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "[::1]"));
}

fn set(query: ada.ada_url_search_params, key: []const u8, value: []const u8) void {
    ada.ada_search_params_set(query, key.ptr, key.len, value.ptr, value.len);
}

pub fn redirectWith(arena: std.mem.Allocator, redirect_uri: []const u8, origin: []const u8, state: ?[]const u8, params: []const Field) ![]const u8 {
    const url = ada.ada_parse(redirect_uri.ptr, redirect_uri.len) orelse return error.OutOfMemory;
    defer ada.ada_free(url);
    if (!ada.ada_is_valid(url)) return error.InvalidUrl;
    const original = bytes(ada.ada_get_search(url));
    const query = ada.ada_parse_search_params(original.ptr, original.len) orelse return error.OutOfMemory;
    defer ada.ada_free_search_params(query);
    for (params) |param| set(query, param[0], param[1]);
    if (state) |value| set(query, "state", value);
    set(query, "iss", origin);
    const search = ada.ada_search_params_to_string(query);
    defer ada.ada_free_owned_string(search);
    if (search.length == 0) return error.InvalidUrl;
    ada.ada_set_search(url, search.data, search.length);
    return arena.dupe(u8, bytes(ada.ada_get_href(url)));
}

test "oauth URL: special URL authority and loopback parsing" {
    const good = [_][]const u8{ "https://example.com/cb", "https:example.com", "https:\\example.com\\cb", "http://127.1/cb", "http://2130706433/cb", "http://0x7f000001/cb", "http://0177.0.0.1/cb", "http://[0:0:0:0:0:0:0:1]/cb", "http://127.0.0.1:/cb", "https://@example.com/#", "https://:@example.com", "https://%65xample.com", " \nHTTPS://example.com\t/x\r " };
    for (good) |uri| try std.testing.expect(validRedirect(uri));
    const bad = [_][]const u8{ "http://localhost/cb", "http://127.0.0.2/cb", "https://example.com/#fragment", "https://user@example.com", "https://:password@example.com", "https://@@example.com", "https://", "https://example.com:65536", "https://example.com:+1", "https://example.com:1x", "https://exa mple.com", "https://%zz.com", "https://256.1.1.1", "https://example.123", "https://[::1%25lo0]", "javascript:alert(1)" };
    for (bad) |uri| try std.testing.expect(!validRedirect(uri));
}

test "oauth URL: redirect sets the first matching query field in place and serializes names and values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const redirect = try redirectWith(arena.allocator(), "https://client.test/cb?st%61te=old&x%26y=a%20b&state=duplicate&x%26y=~&iss=old&flag#anchor", "https://server.test", "+", &.{.{ "code", "a=b" }});
    try std.testing.expectEqualStrings("https://client.test/cb?state=%2B&x%26y=a+b&x%26y=%7E&iss=https%3A%2F%2Fserver.test&flag=&code=a%3Db#anchor", redirect);
}

test "oauth URL: IDNA mapping and bidirectional labels" {
    try std.testing.expect(validRedirect("http://１２７.０.０.１/cb"));
    try std.testing.expect(validRedirect("https://例え.テスト/callback"));
    for ([_][]const u8{ "xn--", "ＸＮ--", "\u{200d}.example", "\u{80}.example", "a\u{5d0}", "1\u{627}", "\u{661}\u{627}" }) |host| {
        var buf: [128]u8 = undefined;
        try std.testing.expect(!validRedirect(try std.fmt.bufPrint(&buf, "https://{s}/cb", .{host})));
    }
}

test "oauth URL: redirects canonicalize hosts, paths and ports without rewriting an absent state" {
    const redirect = try redirectWith(std.testing.allocator, "HTTPS://例え.テスト:443/a/../cb?state=kept", "https://server.test", null, &.{.{ "error", "access_denied" }});
    defer std.testing.allocator.free(redirect);
    try std.testing.expectEqualStrings("https://xn--r8jz45g.xn--zckzah/cb?state=kept&error=access_denied&iss=https%3A%2F%2Fserver.test", redirect);
}
