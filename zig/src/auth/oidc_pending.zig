const std = @import("std");

const Allocator = std.mem.Allocator;
pub const Token = [std.base64.url_safe_no_pad.Encoder.calcSize(32)]u8;
const ttl_ms = 10 * 60 * 1000;
const max_pending = 1000;

pub const Entry = struct {
    provider_id: []const u8,
    origin: []const u8,
    nonce: Token,
    verifier: Token,
    desktop_request: ?Token,
    expires_at: i64,

    fn copy(entry: Entry, alloc: Allocator) Allocator.Error!Entry {
        const provider_id = try alloc.dupe(u8, entry.provider_id);
        errdefer alloc.free(provider_id);
        const origin = try alloc.dupe(u8, entry.origin);
        return .{
            .provider_id = provider_id,
            .origin = origin,
            .nonce = entry.nonce,
            .verifier = entry.verifier,
            .desktop_request = entry.desktop_request,
            .expires_at = entry.expires_at,
        };
    }

    pub fn deinit(entry: Entry, alloc: Allocator) void {
        alloc.free(entry.provider_id);
        alloc.free(entry.origin);
    }
};

pub const Store = struct {
    entries: std.AutoHashMapUnmanaged(Token, Entry) = .empty,

    pub fn deinit(self: *Store, alloc: Allocator) void {
        var iter = self.entries.valueIterator();
        while (iter.next()) |entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
    }

    pub fn put(self: *Store, alloc: Allocator, key: Token, entry: Entry, now: i64) !bool {
        var expired: [max_pending]Token = undefined;
        var count: usize = 0;
        var iter = self.entries.iterator();
        while (iter.next()) |pair| {
            if (pair.value_ptr.expires_at > now) continue;
            expired[count] = pair.key_ptr.*;
            count += 1;
        }
        for (expired[0..count]) |old| self.entries.fetchRemove(old).?.value.deinit(alloc);
        if (self.entries.count() >= max_pending or self.entries.contains(key)) return false;
        var owned = try entry.copy(alloc);
        errdefer owned.deinit(alloc);
        owned.expires_at = now +| ttl_ms;
        try self.entries.put(alloc, key, owned);
        return true;
    }

    pub fn take(self: *Store, alloc: Allocator, key: Token, origin: []const u8, now: i64) ?Entry {
        const entry = self.entries.get(key) orelse return null;
        if (!std.mem.eql(u8, entry.origin, origin)) return null;
        _ = self.entries.remove(key);
        if (entry.expires_at > now) return entry;
        entry.deinit(alloc);
        return null;
    }
};

test "oidc pending state is origin-bound, expires and is spent once" {
    const alloc = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(alloc);
    const key: Token = @splat('a');
    const entry: Entry = .{
        .provider_id = "fixture",
        .origin = "http://localhost:9000",
        .nonce = @splat('n'),
        .verifier = @splat('v'),
        .desktop_request = null,
        .expires_at = 0,
    };
    try std.testing.expect(try store.put(alloc, key, entry, 0));
    try std.testing.expect(store.take(alloc, key, "http://localhost:9001", 1) == null);
    const accepted = store.take(alloc, key, entry.origin, 2).?;
    defer accepted.deinit(alloc);
    try std.testing.expectEqual(entry.verifier, accepted.verifier);
    try std.testing.expect(store.take(alloc, key, entry.origin, 2) == null);
    try std.testing.expect(try store.put(alloc, key, entry, 0));
    try std.testing.expect(store.take(alloc, key, entry.origin, ttl_ms) == null);
}
