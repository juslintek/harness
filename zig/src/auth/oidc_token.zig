const std = @import("std");

const b64 = std.base64.url_safe_no_pad;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const min_rsa_bits = 2048;
const max_rsa_bits = 16384;
const max_rsa_bytes = max_rsa_bits / 8;
const leeway_seconds = 60;
const Alg = enum { RS256, ES256 };

pub const Expectation = struct {
    issuer: []const u8,
    audience: []const u8,
    nonce: []const u8,
    now: i64,
};

pub const Identity = struct {
    email: []const u8,
    sub: []const u8,
};

pub fn verify(arena: std.mem.Allocator, token: []const u8, jwks: []const std.json.Value, expected: Expectation) error{OutOfMemory}!?Identity {
    const claims = (try signedClaims(arena, token, jwks)) orelse return null;
    const azp = optionalText(claims, "azp") catch return null;
    const aud = claims.get("aud") orelse return null;
    if (aud == .array and aud.array.items.len != 1 and !matches(azp, expected.audience)) return null;
    if (!nonceMatches(text(claims, "nonce") orelse return null, expected.nonce)) return null;
    const verified = claims.get("email_verified") orelse return null;
    if (verified != .bool or !verified.bool) return null;
    return verifyClaims(claims, expected.issuer, expected.audience, expected.now);
}

pub fn verifyCloudflare(arena: std.mem.Allocator, assertion: []const u8, jwks: []const std.json.Value, issuer: []const u8, audience: []const u8, now: i64) error{OutOfMemory}!?Identity {
    const claims = (try signedClaims(arena, assertion, jwks)) orelse return null;
    return verifyClaims(claims, issuer, audience, now);
}

fn signedClaims(arena: std.mem.Allocator, token: []const u8, jwks: []const std.json.Value) error{OutOfMemory}!?std.json.ObjectMap {
    const first = std.mem.findScalar(u8, token, '.') orelse return null;
    const second = first + 1 + (std.mem.findScalar(u8, token[first + 1 ..], '.') orelse return null);
    const header = (try decodeObject(arena, token[0..first])) orelse return null;
    const alg_name = (optionalText(header, "alg") catch return null) orelse return null;
    const alg = std.meta.stringToEnum(Alg, alg_name) orelse return null;
    const kid = optionalText(header, "kid") catch return null;
    var signature_buf: [max_rsa_bytes]u8 = undefined;
    const signature = decode(&signature_buf, token[second + 1 ..]) orelse return null;
    if (signature.len == 0) return null;

    for (jwks) |jwk| {
        if (jwk != .object or !usable(jwk.object, alg, kid)) continue;
        const valid = switch (alg) {
            .ES256 => verifyEc(jwk.object, token[0..second], signature),
            .RS256 => verifyRsa(jwk.object, token[0..second], signature),
        };
        if (valid) return decodeObject(arena, token[first + 1 .. second]);
    }
    return null;
}

fn decodeObject(arena: std.mem.Allocator, encoded: []const u8) error{OutOfMemory}!?std.json.ObjectMap {
    const len = b64.Decoder.calcSizeForSlice(encoded) catch return null;
    const raw = try arena.alloc(u8, len);
    b64.Decoder.decode(raw, encoded) catch return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (value == .object) value.object else null;
}

fn decode(buf: []u8, encoded: []const u8) ?[]const u8 {
    const len = b64.Decoder.calcSizeForSlice(encoded) catch return null;
    if (len > buf.len) return null;
    b64.Decoder.decode(buf[0..len], encoded) catch return null;
    return buf[0..len];
}

fn optionalText(object: std.json.ObjectMap, name: []const u8) error{InvalidField}!?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return error.InvalidField;
    return value.string;
}

fn text(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return optionalText(object, name) catch null;
}

fn matches(actual: ?[]const u8, expected: []const u8) bool {
    return std.mem.eql(u8, actual orelse return false, expected);
}

fn usable(key: std.json.ObjectMap, alg: Alg, kid: ?[]const u8) bool {
    if (!matches(text(key, "kty"), if (alg == .ES256) "EC" else "RSA")) return false;
    for ([_][]const u8{ "crv", "x", "y", "n", "e" }) |field| _ = optionalText(key, field) catch return false;
    if (optionalText(key, "use") catch return false) |usage| {
        if (!matches(usage, "sig")) return false;
    }
    if (optionalText(key, "alg") catch return false) |key_alg| {
        if (!matches(key_alg, @tagName(alg))) return false;
    }
    const key_id = optionalText(key, "kid") catch return false;
    if (kid) |expected| {
        if (!matches(key_id, expected)) return false;
    }
    return alg == .RS256 or matches(text(key, "crv"), "P-256");
}

fn verifyEc(key: std.json.ObjectMap, signing_input: []const u8, sig: []const u8) bool {
    if (sig.len != Ecdsa.Signature.encoded_length) return false;
    var sec1: [65]u8 = undefined;
    sec1[0] = 4;
    const x = decode(sec1[1..33], text(key, "x") orelse return false) orelse return false;
    const y = decode(sec1[33..], text(key, "y") orelse return false) orelse return false;
    if (x.len != 32 or y.len != 32) return false;
    const public_key = Ecdsa.PublicKey.fromSec1(&sec1) catch return false;
    const signature = Ecdsa.Signature.fromBytes(sig[0..Ecdsa.Signature.encoded_length].*);
    signature.verify(signing_input, public_key) catch return false;
    return true;
}

fn verifyRsa(key: std.json.ObjectMap, signing_input: []const u8, sig: []const u8) bool {
    const Modulus = std.crypto.ff.Modulus(max_rsa_bits);
    var modulus_buf: [max_rsa_bytes]u8 = undefined;
    var exponent_buf: [8]u8 = undefined;
    const n = decode(&modulus_buf, text(key, "n") orelse return false) orelse return false;
    const e = decode(&exponent_buf, text(key, "e") orelse return false) orelse return false;
    if (n.len < min_rsa_bits / 8 or n.len != sig.len or n[0] == 0 or e.len == 0) return false;

    const modulus = Modulus.fromBytes(n, .big) catch return false;
    if (modulus.bits() < min_rsa_bits) return false;
    const exponent = Modulus.Fe.fromBytes(modulus, e, .big) catch return false;
    if (!exponent.isOdd() or (exponent.toPrimitive(u64) catch return false) < 3) return false;
    const signed = Modulus.Fe.fromBytes(modulus, sig, .big) catch return false;
    const decoded = modulus.powPublic(signed, exponent) catch return false;

    var block_buf: [max_rsa_bytes]u8 = undefined;
    const block = block_buf[0..n.len];
    decoded.toBytes(block, .big) catch return false;
    const sha256_digest_info = "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";
    const digest_offset = block.len - Sha256.digest_length;
    const info_offset = digest_offset - sha256_digest_info.len;
    if (block[0] != 0 or block[1] != 1 or block[info_offset - 1] != 0) return false;
    if (!std.mem.allEqual(u8, block[2 .. info_offset - 1], 0xff)) return false;
    if (!std.mem.eql(u8, block[info_offset..digest_offset], sha256_digest_info)) return false;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(signing_input, &digest, .{});
    return std.mem.eql(u8, block[digest_offset..], &digest);
}

fn numeric(value: std.json.Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |n| std.fmt.parseFloat(f64, n) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

fn audienceMatches(aud: std.json.Value, audience: []const u8) bool {
    switch (aud) {
        .string => |value| return matches(value, audience),
        .array => |value| {
            var found = false;
            for (value.items) |item| {
                if (item != .string) return false;
                found = found or matches(item.string, audience);
            }
            return found;
        },
        else => return false,
    }
}

fn nonceMatches(nonce: []const u8, expected: []const u8) bool {
    var actual_digest: [Sha256.digest_length]u8 = undefined;
    var expected_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(nonce, &actual_digest, .{});
    Sha256.hash(expected, &expected_digest, .{});
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, actual_digest, expected_digest);
}

fn verifyClaims(claims: std.json.ObjectMap, issuer: []const u8, audience: []const u8, now: i64) ?Identity {
    if (!matches(text(claims, "iss"), issuer)) return null;
    if (!audienceMatches(claims.get("aud") orelse return null, audience)) return null;
    const now_seconds = @as(f64, @floatFromInt(now)) / 1000;
    const expiry = numeric(claims.get("exp") orelse return null) orelse return null;
    if (expiry + leeway_seconds <= now_seconds) return null;
    if (claims.get("nbf")) |value| {
        const not_before = numeric(value) orelse return null;
        if (not_before - leeway_seconds > now_seconds) return null;
    }
    const email = text(claims, "email") orelse return null;
    if ((std.unicode.calcUtf16LeLen(email) catch return null) < 3) return null;
    const sub = text(claims, "sub") orelse return null;
    if (sub.len == 0) return null;
    return .{ .email = email, .sub = sub };
}

const test_expected: Expectation = .{
    .issuer = "https://issuer.example",
    .audience = "client",
    .nonce = "nonce",
    .now = 1_000_000,
};
const test_claims =
    \\{"iss":"https://issuer.example","aud":"client","exp":1000,"nonce":"nonce","email":"test@example.com","sub":"test-sub","email_verified":true}
;

fn encodeTest(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const encoded = try arena.alloc(u8, b64.Encoder.calcSize(bytes.len));
    return b64.Encoder.encode(encoded, bytes);
}

fn ecKeyTest(arena: std.mem.Allocator, key: Ecdsa.PublicKey) !std.json.Value {
    const sec1 = key.toUncompressedSec1();
    const jwk = try std.json.Stringify.valueAlloc(arena, .{
        .kty = "EC",
        .crv = "P-256",
        .kid = "local-ec",
        .use = "sig",
        .alg = "ES256",
        .x = try encodeTest(arena, sec1[1..33]),
        .y = try encodeTest(arena, sec1[33..]),
    }, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, arena, jwk, .{});
}

fn ecTokenTest(arena: std.mem.Allocator, key_pair: Ecdsa.KeyPair, header: []const u8, claims: []const u8) ![]const u8 {
    const data = try std.fmt.allocPrint(arena, "{s}.{s}", .{
        try encodeTest(arena, header),
        try encodeTest(arena, claims),
    });
    const signature = (try key_pair.sign(data, null)).toBytes();
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ data, try encodeTest(arena, &signature) });
}

const test_ec_header = "{\"alg\":\"ES256\",\"kid\":\"local-ec\"}";

test "oidc token accepts ES256 and requires a matching signature and JWK" {
    var scope = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scope.deinit();
    const arena = scope.allocator();
    const key_pair = try Ecdsa.KeyPair.generateDeterministic(@splat(1));
    const token = try ecTokenTest(arena, key_pair, test_ec_header, test_claims);
    const valid_key = try ecKeyTest(arena, key_pair.public_key);
    const other_key = try ecKeyTest(arena, (try Ecdsa.KeyPair.generateDeterministic(@splat(2))).public_key);
    const identity = (try verify(arena, token, &.{ other_key, valid_key }, test_expected)).?;
    try std.testing.expectEqualStrings("test@example.com", identity.email);
    try std.testing.expectEqualStrings("test-sub", identity.sub);
    try std.testing.expectEqual(null, try verify(arena, token, &.{other_key}, test_expected));
    try std.testing.expectEqual(null, try verify(arena, try std.fmt.allocPrint(arena, "{s}.", .{token}), &.{valid_key}, test_expected));

    const key_constraints = [_]struct { field: []const u8, bad: std.json.Value }{
        .{ .field = "kid", .bad = .{ .string = "other" } },
        .{ .field = "use", .bad = .{ .string = "enc" } },
        .{ .field = "alg", .bad = .{ .string = "RS256" } },
        .{ .field = "crv", .bad = .{ .string = "P-384" } },
        .{ .field = "kty", .bad = .{ .string = "RSA" } },
        .{ .field = "kid", .bad = .null },
    };
    for (key_constraints) |constraint| {
        var key = try ecKeyTest(arena, key_pair.public_key);
        try key.object.put(arena, constraint.field, constraint.bad);
        try std.testing.expectEqual(null, try verify(arena, token, &.{key}, test_expected));
    }

    for ([_][]const u8{ "none", "HS256", "PS256", "es256" }) |alg| {
        const header = try std.json.Stringify.valueAlloc(arena, .{ .alg = alg }, .{});
        const unlisted = try ecTokenTest(arena, key_pair, header, test_claims);
        try std.testing.expectEqual(null, try verify(arena, unlisted, &.{valid_key}, test_expected));
    }
}

test "oidc token checks signed issuer, audience, authorization party, nonce, dates, and identity" {
    var scope = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scope.deinit();
    const arena = scope.allocator();
    const key_pair = try Ecdsa.KeyPair.generateDeterministic(@splat(3));
    const key = try ecKeyTest(arena, key_pair.public_key);
    const cases = [_]struct { field: []const u8, replacement: ?[]const u8, accepted: bool = false }{
        .{ .field = "iss", .replacement = "\"https://other.example\"" },
        .{ .field = "aud", .replacement = "\"other\"" },
        .{ .field = "aud", .replacement = "[\"client\",\"other\"]" },
        .{ .field = "aud", .replacement = "[\"client\"]", .accepted = true },
        .{ .field = "aud", .replacement = "[\"client\",4]" },
        .{ .field = "azp", .replacement = "null" },
        .{ .field = "nonce", .replacement = "\"novce\"" },
        .{ .field = "nonce", .replacement = "\"non\"" },
        .{ .field = "nonce", .replacement = null },
        .{ .field = "exp", .replacement = "940" },
        .{ .field = "exp", .replacement = "940.001", .accepted = true },
        .{ .field = "exp", .replacement = "\"1000\"" },
        .{ .field = "nbf", .replacement = "1060", .accepted = true },
        .{ .field = "nbf", .replacement = "1060.001" },
        .{ .field = "email_verified", .replacement = "false" },
        .{ .field = "email_verified", .replacement = "\"true\"" },
        .{ .field = "email_verified", .replacement = null },
        .{ .field = "email", .replacement = null },
        .{ .field = "email", .replacement = "\"éé\"" },
        .{ .field = "sub", .replacement = "\"\"" },
    };
    for (cases) |case| {
        var claims = try std.json.parseFromSliceLeaky(std.json.Value, arena, test_claims, .{});
        if (case.replacement) |replacement| {
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, replacement, .{});
            try claims.object.put(arena, case.field, value);
        } else {
            _ = claims.object.orderedRemove(case.field);
        }
        const token = try ecTokenTest(arena, key_pair, test_ec_header, try std.json.Stringify.valueAlloc(arena, claims, .{}));
        errdefer std.debug.print("claim {s} replacement {s}\n", .{ case.field, case.replacement orelse "<absent>" });
        try std.testing.expectEqual(case.accepted, (try verify(arena, token, &.{key}, test_expected)) != null);
    }

    var claims = try std.json.parseFromSliceLeaky(std.json.Value, arena, test_claims, .{});
    try claims.object.put(arena, "aud", try std.json.parseFromSliceLeaky(std.json.Value, arena, "[\"client\",\"other\"]", .{}));
    try claims.object.put(arena, "azp", .{ .string = "other" });
    const incorrect_azp = try ecTokenTest(arena, key_pair, test_ec_header, try std.json.Stringify.valueAlloc(arena, claims, .{}));
    try std.testing.expectEqual(null, try verify(arena, incorrect_azp, &.{key}, test_expected));
    try claims.object.put(arena, "azp", .{ .string = "client" });
    const correct_azp = try ecTokenTest(arena, key_pair, test_ec_header, try std.json.Stringify.valueAlloc(arena, claims, .{}));
    try std.testing.expect((try verify(arena, correct_azp, &.{key}, test_expected)) != null);
}

test "oidc token accepts RS256 and rejects a signed token below the RSA minimum" {
    var scope = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scope.deinit();
    const arena = scope.allocator();
    const header = try encodeTest(arena, "{\"alg\":\"RS256\",\"kid\":\"local-rsa\"}");
    const payload = try encodeTest(arena, test_claims);
    const fixtures = [_]struct { modulus: []const u8, signature: []const u8, accepted: bool }{
        .{
            .modulus = "rT2hI0zT-BYps6_FwavEgaNfFixtxLOgdouPQe63_xrRW_05c_PzRcxvXclBd-1pALWyp75EF79naTOqjuZ_WE2ELNCLnG6NEOiXMqiiH6pYEMmXKQ9ZG_5H2ITpXCidOnMdUpMgAKzdBLEYK6_aIdNefdum3-BTG9NGzXsLHa_bu8Yqw938Q9eaZu_p2cpuVt1P0FLmVdISlDITxvpuQHewDyGsz04JUPQz2bP5BCZu6h-n6c4qkA2uIxCm5lHVTri8EZAnHngdi0nif1ZZF9sIgUnZoSiFIxtcTPicQlBeuHQoh8KUQs9n9Xy4VpJur3dxG8WaAw_zCSYt7ce43Q",
            .signature = "SgMiwlFMMkvZ-txObiZ948vdNLQAtc6c-P-JIHPJa6GELdaLq5fZrX2wdC6paFkUxNl6fim54CkHli2Apo7Dzl9qj12uZ6smu5DGryY6EkNbJiGmad-kIE1RB3hrRmEA-57a0W7my27pqIFBI6EctdL-lfrFdLWpd4qYaw_-aM2dzqvGxrai8f4pku_IX7LJS4pAkeBQTx4gy3gn62BTWCDeq4EekIch10rUc5qmLX6ouJ9YO047Q6A7AW5KOqhecK14yv1VspPNZ4E_Gl1-IfdV6g8ng5FeJhkU-BYA5riIB2RkqP44XjVQaZKJdDhVgDgPzAkltXjBNQRAbo-gqA",
            .accepted = true,
        },
        .{
            .modulus = "r9vkZF4tQOZoRrG3lEaf2F2awXEAATJRJ-S3tKg4X00AJ4ygRMAwcosQEUMHllQ8fLU13Abx-0Xhksw1AWjAn4bycrBYVjs1gPD3Yq2uFerXM5hy3xHDte16D2Ihuev536z8Pu3nGB5PeIg0F0DdvKVsq8FME0vkMWIeg-iGqGU",
            .signature = "kgsd-xiv0n-SCy3pxk6fC2i_wzD7KOT6vLKApbItG1k4j74Xk5tScjRlDJa3Hg8Wpmj8jEPl_KUOjHWu0943tHWFQfI6Bwwbwwh1EsnIfDHwRZYtCYrHwHvGZdjS6Q7IzeH_Y4BDO9ngXpRvBD53AnkZqtGxiQ7OyUSIr_Z19OU",
            .accepted = false,
        },
    };
    for (fixtures) |fixture| {
        const jwk_text = try std.json.Stringify.valueAlloc(arena, .{ .kty = "RSA", .kid = "local-rsa", .n = fixture.modulus, .e = "AQAB" }, .{});
        const jwk = try std.json.parseFromSliceLeaky(std.json.Value, arena, jwk_text, .{});
        const token = try std.fmt.allocPrint(arena, "{s}.{s}.{s}", .{ header, payload, fixture.signature });
        try std.testing.expectEqual(fixture.accepted, (try verify(arena, token, &.{jwk}, test_expected)) != null);
        var claims = try std.json.parseFromSliceLeaky(std.json.Value, arena, test_claims, .{});
        try claims.object.put(arena, "sub", .{ .string = "different-sub" });
        const different = try encodeTest(arena, try std.json.Stringify.valueAlloc(arena, claims, .{}));
        const changed = try std.fmt.allocPrint(arena, "{s}.{s}.{s}", .{ header, different, fixture.signature });
        try std.testing.expectEqual(null, try verify(arena, changed, &.{jwk}, test_expected));
    }
}

test "Cloudflare Access accepts a signed application audience without weakening OIDC proof" {
    var scope = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scope.deinit();
    const arena = scope.allocator();
    const pair = try Ecdsa.KeyPair.generateDeterministic(@splat(4));
    const key = try ecKeyTest(arena, pair.public_key);
    const assertion = try ecTokenTest(arena, pair, test_ec_header,
        \\{"iss":"https://team.cloudflareaccess.com","aud":["other","application"],"exp":1000,"nbf":1000,"sub":"alice","email":"alice@example.com"}
    );
    const issuer = "https://team.cloudflareaccess.com";
    const identity = (try verifyCloudflare(arena, assertion, &.{key}, issuer, "application", 1_000_000)).?;
    try std.testing.expectEqualStrings("alice", identity.sub);
    try std.testing.expectEqualStrings("alice@example.com", identity.email);
    try std.testing.expectEqual(null, try verify(arena, assertion, &.{key}, .{ .issuer = issuer, .audience = "application", .nonce = "", .now = 1_000_000 }));
    try std.testing.expectEqual(null, try verifyCloudflare(arena, assertion, &.{key}, "https://other.cloudflareaccess.com", "application", 1_000_000));
    try std.testing.expectEqual(null, try verifyCloudflare(arena, assertion, &.{key}, issuer, "unknown", 1_000_000));
    try std.testing.expectEqual(null, try verifyCloudflare(arena, assertion, &.{key}, issuer, "application", 1_060_000));
    try std.testing.expectEqual(null, try verifyCloudflare(arena, assertion, &.{key}, issuer, "application", 939_999));
    try std.testing.expectEqual(null, try verifyCloudflare(arena, assertion, &.{}, issuer, "application", 1_000_000));
}
