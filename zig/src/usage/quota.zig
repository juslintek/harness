//! Quota snapshots, port of code/src/server/features/usage/quota.ts. Every function takes the
//! database handle and so runs inside `App.withLock`; none of them touches the lock itself.
const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");

pub const QuotaInput = struct {
    provider: []const u8,
    account_id: ?[]const u8 = null,
    window: []const u8,
    used_percent: ?f64,
    resets_at: ?i64,
    source: []const u8,
    /// Observation time; the log line's own timestamp when ingesting history.
    ts: ?i64 = null,
};

pub const QuotaView = struct {
    provider: []const u8,
    account_id: []const u8,
    window: []const u8,
    used_percent: ?f64,
    resets_at: ?i64,
    source: []const u8,
    ts: i64,
};

pub const default_account_prefix = "default:";
pub const providers = [_][]const u8{ "claude", "codex", "agy" };

fn bindOptReal(stmt: sqlite.Stmt, index: c_int, value: ?f64) !void {
    if (value) |v| try stmt.bindReal(index, v) else try stmt.bindNull(index);
}

fn bindOptInt(stmt: sqlite.Stmt, index: c_int, value: ?i64) !void {
    if (value) |v| try stmt.bindInt(index, v) else try stmt.bindNull(index);
}

pub fn insertSnapshot(db: sqlite.Db, io: std.Io, s: QuotaInput, now_ms: i64) !void {
    const stmt = try db.prepare(
        "INSERT INTO quota_snapshots (id, provider, account_id, window, used_percent, resets_at, source, ts) " ++
            "VALUES (?1, ?2, COALESCE(?3, '" ++ default_account_prefix ++ "' || ?2), ?4, ?5, ?6, ?7, ?8)",
    );
    defer stmt.finalize();
    const id = ids.uuidV7(io);
    try stmt.bindText(1, &id);
    try stmt.bindText(2, s.provider);
    if (s.account_id) |id_| try stmt.bindText(3, id_) else try stmt.bindNull(3);
    try stmt.bindText(4, s.window);
    try bindOptReal(stmt, 5, s.used_percent);
    try bindOptInt(stmt, 6, s.resets_at);
    try stmt.bindText(7, s.source);
    try stmt.bindInt(8, s.ts orelse now_ms);
    _ = try stmt.step();
}

const Snapshot = struct {
    row_id: i64,
    used_percent: ?f64,
    resets_at: ?i64,
    ts: i64,
};

fn latestMatching(db: sqlite.Db, s: QuotaInput) !?Snapshot {
    const stmt = try db.prepare(
        \\SELECT rowid, used_percent, resets_at, ts FROM quota_snapshots
        \\WHERE window = ?1 AND (account_id = COALESCE(?2, 'default:' || ?3)
        \\  OR (account_id IS NULL AND provider = ?4))
        \\ORDER BY ts DESC, rowid DESC LIMIT 1
    );
    defer stmt.finalize();
    const legacy_provider = if (s.account_id) |id|
        if (std.mem.startsWith(u8, id, default_account_prefix)) id[default_account_prefix.len..] else null
    else
        s.provider;
    try stmt.bindText(1, s.window);
    if (s.account_id) |id| try stmt.bindText(2, id) else try stmt.bindNull(2);
    try stmt.bindText(3, s.provider);
    if (legacy_provider) |provider| try stmt.bindText(4, provider) else try stmt.bindNull(4);
    if (!try stmt.step()) return null;
    return .{
        .row_id = stmt.int(0),
        .used_percent = if (stmt.isNull(1)) null else stmt.real(1),
        .resets_at = if (stmt.isNull(2)) null else stmt.int(2),
        .ts = stmt.int(3),
    };
}

pub fn insertSnapshotIfChanged(db: sqlite.Db, io: std.Io, s: QuotaInput, now_ms: i64) !void {
    if (try latestMatching(db, s)) |last| {
        if (last.used_percent == s.used_percent and last.resets_at == s.resets_at) {
            const observed_at = s.ts orelse now_ms;
            if (observed_at > last.ts) {
                const update = try db.prepare("UPDATE quota_snapshots SET ts = ? WHERE rowid = ?");
                defer update.finalize();
                try update.bindInt(1, observed_at);
                try update.bindInt(2, last.row_id);
                _ = try update.step();
            }
            return;
        }
    }
    try insertSnapshot(db, io, s, now_ms);
}

pub fn currentPercent(used: ?f64, resets_at: ?i64, provider: []const u8, ts: i64, now: i64) ?f64 {
    if (resets_at) |reset| {
        if (reset <= now) return null;
        if ((used orelse 0) >= 100) return used;
    }
    const ttl_ms: i64 = if (std.mem.eql(u8, provider, "codex")) 10 * 60_000 else 60 * 60_000;
    return if (now -| ts > ttl_ms) null else used;
}

/// The newest snapshot per provider, account and window. Legacy rows belong to the default account.
pub fn latestQuota(arena: std.mem.Allocator, db: sqlite.Db, now_ms: i64) ![]QuotaView {
    const stmt = try db.prepare(
        \\SELECT provider, account_id, window, used_percent, resets_at, source, ts FROM (
        \\  SELECT provider, COALESCE(account_id, 'default:' || provider) AS account_id, window,
        \\         used_percent, resets_at, source, ts, row_number() OVER (
        \\           PARTITION BY provider, COALESCE(account_id, 'default:' || provider), window
        \\           ORDER BY ts DESC, rowid DESC
        \\         ) AS rn
        \\  FROM quota_snapshots
        \\) WHERE rn = 1 ORDER BY provider, account_id, window
    );
    defer stmt.finalize();
    var views: std.ArrayList(QuotaView) = .empty;
    while (try stmt.step()) {
        const provider = (try stmt.textAlloc(arena, 0)).?;
        const resets_at: ?i64 = if (stmt.isNull(4)) null else stmt.int(4);
        const used: ?f64 = if (stmt.isNull(3)) null else stmt.real(3);
        const ts = stmt.int(6);
        try views.append(arena, .{
            .provider = provider,
            .account_id = (try stmt.textAlloc(arena, 1)).?,
            .window = (try stmt.textAlloc(arena, 2)).?,
            .used_percent = currentPercent(used, resets_at, provider, ts, now_ms),
            .resets_at = resets_at,
            .source = (try stmt.textAlloc(arena, 5)).?,
            .ts = ts,
        });
    }
    for (providers) |provider| {
        const seen = for (views.items) |v| {
            if (std.mem.eql(u8, v.provider, provider)) break true;
        } else false;
        if (seen) continue;
        try views.append(arena, .{
            .provider = provider,
            .account_id = try std.fmt.allocPrint(arena, default_account_prefix ++ "{s}", .{provider}),
            .window = "unknown",
            .used_percent = null,
            .resets_at = null,
            .source = "unknown",
            .ts = now_ms,
        });
    }
    return views.items;
}

// ---- tests (ports of quota.test.ts) ----

const Fixture = @import("../auth/fixture.zig").Fixture;
const testing = std.testing;

fn find(views: []const QuotaView, provider: []const u8, window: []const u8) ?QuotaView {
    for (views) |v| {
        if (std.mem.eql(u8, v.provider, provider) and std.mem.eql(u8, v.window, window)) return v;
    }
    return null;
}

test "usage: no snapshots, every provider is unknown" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const views = try latestQuota(arena.allocator(), fx.db, 1000);
    try testing.expectEqual(providers.len, views.len);
    for (views) |v| {
        try testing.expect(v.used_percent == null);
        try testing.expectEqualStrings("unknown", v.source);
    }
}

test "usage: latest snapshot per window wins" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    try fx.run("INSERT INTO quota_snapshots (id, provider, window, used_percent, resets_at, source, ts) VALUES ('a', 'codex', 'primary', 10, NULL, 'tail', 1000), ('b', 'codex', 'primary', 30, NULL, 'tail', 2000)");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const views = try latestQuota(arena.allocator(), fx.db, 5000);
    var codex: usize = 0;
    for (views) |v| {
        if (std.mem.eql(u8, v.provider, "codex")) codex += 1;
    }
    try testing.expectEqual(@as(usize, 1), codex);
    try testing.expectEqual(@as(f64, 30), find(views, "codex", "primary").?.used_percent.?);
}

test "usage: a recorded snapshot is visible, and one that already reset reads as unknown" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    try insertSnapshot(fx.db, testing.io, .{ .provider = "claude", .window = "five_hour", .used_percent = 37.5, .resets_at = 4102444800000, .source = "acp" }, 1000);
    try insertSnapshot(fx.db, testing.io, .{ .provider = "codex", .window = "primary", .used_percent = 90, .resets_at = 500, .source = "tail" }, 1000);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const views = try latestQuota(arena.allocator(), fx.db, 1000);
    const claude = find(views, "claude", "five_hour").?;
    try testing.expectEqual(@as(f64, 37.5), claude.used_percent.?);
    try testing.expectEqual(@as(i64, 4102444800000), claude.resets_at.?);
    try testing.expectEqualStrings("acp", claude.source);
    try testing.expect(find(views, "codex", "primary").?.used_percent == null);
}

test "usage: an unchanged snapshot is not stored twice" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    const s: QuotaInput = .{ .provider = "codex", .window = "primary", .used_percent = 42, .resets_at = 4102444800000, .source = "tail" };
    try insertSnapshotIfChanged(fx.db, testing.io, s, 1);
    try insertSnapshotIfChanged(fx.db, testing.io, s, 2);
    var other = s;
    other.used_percent = 43;
    try insertSnapshotIfChanged(fx.db, testing.io, other, 3);
    const stmt = try fx.db.prepare("SELECT count(*) FROM quota_snapshots");
    defer stmt.finalize();
    _ = try stmt.step();
    try testing.expectEqual(@as(i64, 2), stmt.int(0));
}

test "usage: a named quota reading cannot suppress the default tail observation" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    const default: QuotaInput = .{ .provider = "codex", .window = "primary", .used_percent = 42, .resets_at = null, .source = "tail" };
    var named = default;
    named.account_id = "named";
    try insertSnapshot(fx.db, testing.io, named, 10);
    try insertSnapshotIfChanged(fx.db, testing.io, default, 11);
    try insertSnapshotIfChanged(fx.db, testing.io, default, 12);
    try insertSnapshotIfChanged(fx.db, testing.io, default, 9);
    const rows = try fx.db.prepare("SELECT account_id, ts FROM quota_snapshots ORDER BY rowid");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("named", (try rows.text(0)).?);
    try testing.expectEqual(@as(i64, 10), rows.int(1));
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("default:codex", (try rows.text(0)).?);
    try testing.expectEqual(@as(i64, 12), rows.int(1));
    try testing.expect(!try rows.step());
}

test "usage: an explicit default quota refreshes the matching legacy reading" {
    const fx = try Fixture.create(testing.allocator, testing.io);
    defer fx.destroy();
    try fx.run("INSERT INTO quota_snapshots (id, provider, window, used_percent, source, ts) VALUES ('old', 'codex', 'day', 42, 'tail', 1)");
    const observation: QuotaInput = .{
        .provider = "codex",
        .account_id = "default:codex",
        .window = "day",
        .used_percent = 42,
        .resets_at = null,
        .source = "tail",
        .ts = 5,
    };
    try insertSnapshotIfChanged(fx.db, testing.io, observation, 1000);
    const rows = try fx.db.prepare("SELECT account_id, ts FROM quota_snapshots");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expect(rows.isNull(0));
    try testing.expectEqual(@as(i64, 5), rows.int(1));
    try testing.expect(!try rows.step());
}
