const std = @import("std");
const keys = @import("../agents/keys.zig");

const Allocator = std.mem.Allocator;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const base64 = std.base64.url_safe_no_pad;
const aliases = [2][]const u8{ "vapid.private", "vapid.public" };
const jwt_prefix = "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiJ9";
const lifetime_s: i64 = 12 * 60 * 60 - 60;

fn generate(arena: Allocator, io: std.Io) ![2][]const u8 {
    var seed: [Ecdsa.KeyPair.seed_length]u8 = undefined;
    while (true) {
        try io.randomSecure(&seed);
        const pair = Ecdsa.KeyPair.generateDeterministic(seed) catch continue;
        const scalar = pair.secret_key.toBytes();
        const point = pair.public_key.toUncompressedSec1();
        const encoded_scalar = try arena.alloc(u8, base64.Encoder.calcSize(scalar.len));
        const encoded_point = try arena.alloc(u8, base64.Encoder.calcSize(point.len));
        return .{ base64.Encoder.encode(encoded_scalar, &scalar), base64.Encoder.encode(encoded_point, &point) };
    }
}

pub fn publicKey(arena: Allocator, store: *keys.Store) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(store.gpa);
    defer scratch.deinit();
    var diag: keys.Diag = .{};
    const pair = try store.readOrCreateNamedPair(scratch.allocator(), &diag, aliases, generate);
    return arena.dupe(u8, pair[1]);
}

pub fn authorization(arena: Allocator, store: *keys.Store, audience: []const u8, subject: []const u8, now: i64) ![]const u8 {
    var scratch: std.heap.ArenaAllocator = .init(store.gpa);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    var diag: keys.Diag = .{};
    const stored = try store.readOrCreateNamedPair(temporary, &diag, aliases, generate);

    var scalar: [Ecdsa.SecretKey.encoded_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &scalar);
    if (try base64.Decoder.calcSizeForSlice(stored[0]) != scalar.len) return error.InvalidVapidKey;
    try base64.Decoder.decode(&scalar, stored[0]);
    var pair = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(scalar));
    defer std.crypto.secureZero(u8, &pair.secret_key.bytes);
    const raw_public = pair.public_key.toUncompressedSec1();
    var public: [base64.Encoder.calcSize(raw_public.len)]u8 = undefined;
    const encoded_public = base64.Encoder.encode(&public, &raw_public);
    if (!std.mem.eql(u8, encoded_public, stored[1])) return error.InvalidVapidKey;

    const raw_claims = try std.json.Stringify.valueAlloc(temporary, .{
        .aud = audience,
        .exp = @divFloor(now, 1000) + lifetime_s,
        .sub = subject,
    }, .{});
    const claims = base64.Encoder.encode(try temporary.alloc(u8, base64.Encoder.calcSize(raw_claims.len)), raw_claims);
    const unsigned = try std.fmt.allocPrint(temporary, "{s}.{s}", .{ jwt_prefix, claims });
    const raw_signature = (try pair.sign(unsigned, null)).toBytes();
    var signature: [base64.Encoder.calcSize(raw_signature.len)]u8 = undefined;
    return std.fmt.allocPrint(arena, "vapid t={s}.{s}, k={s}", .{
        unsigned,
        base64.Encoder.encode(&signature, &raw_signature),
        encoded_public,
    });
}

const testing = std.testing;
const fixture_scalar = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE";
const fixture_point = "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU";

const TestWrites = struct {
    const runner = @import("../agents/runner.zig");
    const EnvPair = @import("../agents/specs.zig").EnvPair;

    count: usize = 0,

    fn run(ctx: *anyopaque, _: Allocator, _: []const []const u8, _: i64, _: []const EnvPair) runner.Error!runner.Out {
        const writes: *TestWrites = @ptrCast(@alignCast(ctx));
        writes.count += 1;
        return .{ .code = 0, .stdout = "", .stderr = "" };
    }

    fn store(writes: *TestWrites, dir: std.Io.Dir, home_buf: []u8, env: *const std.process.Environ.Map) !keys.Store {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .home = home_buf[0..try dir.realPath(testing.io, home_buf)],
            .env = env,
            .runner = .{ .ctx = writes, .run_fn = run },
        };
    }
};

test "vapid: signs ES256 JWT for the audience with the stored synthetic key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var writes: TestWrites = .{};
    var store = try writes.store(tmp.dir, &home_buf, &env);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "secrets.json",
        .data = "{\"vapid.private\":\"" ++ fixture_scalar ++ "\",\"vapid.public\":\"" ++ fixture_point ++ "\"}",
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = 1_800_000_000_987;
    const header = try authorization(a, &store, "https://push.example.test", "mailto:push@example.test", now);
    const params = std.mem.cut(u8, std.mem.cutPrefix(u8, header, "vapid t=") orelse return error.InvalidHeader, ", k=") orelse return error.InvalidHeader;
    try testing.expectEqualStrings(fixture_point, params[1]);
    const sig_start = std.mem.lastIndexOfScalar(u8, params[0], '.') orelse return error.InvalidHeader;
    const unsigned = params[0][0..sig_start];
    const claims_part = std.mem.cut(u8, unsigned, ".") orelse return error.InvalidHeader;
    try testing.expectEqualStrings(jwt_prefix, claims_part[0]);
    const claims = try a.alloc(u8, try base64.Decoder.calcSizeForSlice(claims_part[1]));
    try base64.Decoder.decode(claims, claims_part[1]);
    try testing.expectEqualStrings("{\"aud\":\"https://push.example.test\",\"exp\":1800043140,\"sub\":\"mailto:push@example.test\"}", claims);
    var point: [Ecdsa.PublicKey.uncompressed_sec1_encoded_length]u8 = undefined;
    try base64.Decoder.decode(&point, fixture_point);
    var signature: [Ecdsa.Signature.encoded_length]u8 = undefined;
    try base64.Decoder.decode(&signature, params[0][sig_start + 1 ..]);
    try Ecdsa.Signature.fromBytes(signature).verify(unsigned, try Ecdsa.PublicKey.fromSec1(&point));
    try testing.expectEqual(@as(usize, 0), writes.count);
}

test "vapid: preserve a Bun key pair and unrelated secrets byte for byte" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var writes: TestWrites = .{};
    var store = try writes.store(tmp.dir, &home_buf, &env);
    const initial = "{\"openai\":\"synthetic\",\"vapid.private\":\"" ++ fixture_scalar ++ "\",\"vapid.public\":\"" ++ fixture_point ++ "\"}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secrets.json", .data = initial });

    const actual = try publicKey(testing.allocator, &store);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(fixture_point, actual);
    const contents = try tmp.dir.readFileAlloc(testing.io, "secrets.json", testing.allocator, .limited(1024));
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings(initial, contents);
    try testing.expectEqual(@as(usize, 0), writes.count);
}

test "vapid: concurrent callers replace an incomplete pair once and persist matching SEC1 and scalar" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var writes: TestWrites = .{};
    var store = try writes.store(tmp.dir, &home_buf, &env);
    const initial = "{\"openai\":\"synthetic\",\"vapid.private\":\"" ++ fixture_scalar ++ "\"}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secrets.json", .data = initial });

    const Worker = struct {
        fn run(key_store: *keys.Store, result: *anyerror![]const u8) void {
            result.* = publicKey(testing.allocator, key_store);
        }
    };
    var results: [4]anyerror![]const u8 = undefined;
    var threads: [results.len]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (results[0..spawned]) |result| {
        if (result) |value| testing.allocator.free(value) else |_| {}
    };
    {
        defer for (threads[0..spawned]) |thread| thread.join();
        for (&threads, &results) |*thread, *result| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &store, result });
            spawned += 1;
        }
    }

    var home_after_restart: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var reopened = try writes.store(tmp.dir, &home_after_restart, &env);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const persisted = try publicKey(alloc, &reopened);
    for (results) |result| try testing.expectEqualStrings(persisted, try result);
    try testing.expectEqual(@as(usize, 1), writes.count);
    try testing.expectEqualStrings("synthetic", (try reopened.getNamed(alloc, "openai")).?);

    const encoded_scalar = (try reopened.getNamed(alloc, aliases[0])).?;
    var scalar: [Ecdsa.SecretKey.encoded_length]u8 = undefined;
    try base64.Decoder.decode(&scalar, encoded_scalar);
    const pair = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(scalar));
    const point = pair.public_key.toUncompressedSec1();
    var encoded: [base64.Encoder.calcSize(point.len)]u8 = undefined;
    try testing.expectEqualStrings(base64.Encoder.encode(&encoded, &point), persisted);
}

test "vapid: retry after a post-rename sync failure reuses the visible pair" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var writes: TestWrites = .{};
    var store = try writes.store(tmp.dir, &home_buf, &env);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    store.test_fail_after_rename = true;
    try testing.expectError(error.PostRenameSyncFailure, publicKey(alloc, &store));
    const persisted = (try store.getNamed(alloc, aliases[1])).?;
    try testing.expect((try store.getNamed(alloc, aliases[0])) != null);
    store.test_fail_after_rename = true;
    try testing.expectError(error.PostRenameSyncFailure, publicKey(alloc, &store));
    try testing.expectEqualStrings(persisted, try publicKey(alloc, &store));
    try testing.expectEqual(@as(usize, 1), writes.count);
}
