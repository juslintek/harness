const std = @import("std");

const Allocator = std.mem.Allocator;
const P256 = std.crypto.ecc.P256;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const AesGcm = std.crypto.aead.aes_gcm.Aes128Gcm;

const record_size = 4096;
const salt_len = 16;
const public_key_len = 65;
const auth_len = 16;
const header_len = salt_len + 4 + 1 + public_key_len;
const final_delimiter = 2;
pub const max_body = record_size;
pub const max_plaintext = record_size - header_len - 1 - AesGcm.tag_length;
pub const key_max_chars = 200;

pub fn decodeKey(out: []u8, encoded: []const u8) bool {
    var code_units: [key_max_chars * 4]u16 = undefined;
    if (encoded.len > code_units.len) return false;
    const len = std.unicode.utf8ToUtf16Le(&code_units, encoded) catch return false;
    var written: usize = 0;
    var bits: u4 = 0;
    var accumulator: u16 = 0;
    for (code_units[0..len]) |unit| {
        const byte: u8 = @truncate(std.mem.littleToNative(u16, unit));
        const digit: u8 = switch (byte) {
            'A'...'Z' => byte - 'A',
            'a'...'z' => byte - 'a' + 26,
            '0'...'9' => byte - '0' + 52,
            '+', '-' => 62,
            '/', '_' => 63,
            '=' => break,
            else => continue,
        };
        accumulator = (accumulator << 6) | digit;
        bits += 6;
        if (bits >= 8) {
            if (written == out.len) return false;
            bits -= 8;
            out[written] = @truncate(accumulator >> bits);
            written += 1;
        }
    }
    return written == out.len;
}

test "web push key decoding accepts the existing padded and unpadded subscription encodings" {
    var decoded: [2]u8 = undefined;
    for ([_][]const u8{ "+/8=", "-_8", " -/8\n" }) |encoded| {
        try std.testing.expect(decodeKey(&decoded, encoded));
        try std.testing.expectEqualSlices(u8, &.{ 0xfb, 0xff }, &decoded);
    }
    try std.testing.expect(!decodeKey(&decoded, "+/=="));
    try std.testing.expect(!decodeKey(&decoded, "+/8L"));
}

const Receiver = struct {
    raw: *const [public_key_len]u8,
    point: P256,
    auth: *const [auth_len]u8,

    fn parse(public_key: []const u8, auth: []const u8) !Receiver {
        if (public_key.len != public_key_len or public_key[0] != 4) return error.InvalidReceiverKey;
        if (auth.len != auth_len) return error.InvalidAuthSecret;
        const point = P256.fromSec1(public_key) catch return error.InvalidReceiverKey;
        point.rejectIdentity() catch return error.InvalidReceiverKey;
        return .{ .raw = public_key[0..public_key_len], .point = point, .auth = auth[0..auth_len] };
    }
};

pub fn encrypt(
    arena: Allocator,
    io: std.Io,
    plaintext: []const u8,
    receiver_public: []const u8,
    auth: []const u8,
) ![]u8 {
    if (plaintext.len > max_plaintext) return error.PayloadTooLarge;
    const receiver = try Receiver.parse(receiver_public, auth);

    var entropy: [salt_len + Ecdsa.KeyPair.seed_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &entropy);
    try io.randomSecure(&entropy);
    const salt = entropy[0..salt_len].*;
    const pair = try Ecdsa.KeyPair.generateDeterministic(entropy[salt_len..].*);
    return seal(arena, plaintext, receiver, salt, pair);
}

fn seal(
    arena: Allocator,
    plaintext: []const u8,
    receiver: Receiver,
    salt: [salt_len]u8,
    pair: Ecdsa.KeyPair,
) ![]u8 {
    const sender_public = pair.public_key.toUncompressedSec1();
    const shared_point = receiver.point.mul(pair.secret_key.toBytes(), .big) catch return error.InvalidReceiverKey;
    var shared_secret = shared_point.affineCoordinates().x.toBytes(.big);
    defer std.crypto.secureZero(u8, &shared_secret);
    const label = "WebPush: info\x00";
    var key_info: [label.len + 2 * public_key_len]u8 = undefined;
    @memcpy(key_info[0..label.len], label);
    @memcpy(key_info[label.len..][0..public_key_len], receiver.raw);
    @memcpy(key_info[label.len + public_key_len ..], &sender_public);

    var ikm: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &ikm);
    Hkdf.expand(&ikm, &key_info, Hkdf.extract(receiver.auth, &shared_secret));
    var prk = Hkdf.extract(&salt, &ikm);
    defer std.crypto.secureZero(u8, &prk);
    var key: [AesGcm.key_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    Hkdf.expand(&key, "Content-Encoding: aes128gcm\x00", prk);
    var nonce: [AesGcm.nonce_length]u8 = undefined;
    Hkdf.expand(&nonce, "Content-Encoding: nonce\x00", prk);

    const data_len = plaintext.len + 1;
    var record_buffer: [max_plaintext + 1]u8 = undefined;
    const record = record_buffer[0..data_len];
    defer std.crypto.secureZero(u8, record);
    @memcpy(record[0..plaintext.len], plaintext);
    record[plaintext.len] = final_delimiter;

    const body = try arena.alloc(u8, header_len + data_len + AesGcm.tag_length);
    @memcpy(body[0..salt_len], &salt);
    std.mem.writeInt(u32, body[salt_len..][0..4], record_size, .big);
    body[salt_len + 4] = public_key_len;
    @memcpy(body[header_len - public_key_len .. header_len], &sender_public);
    const ciphertext = body[header_len..][0..data_len];
    const tag = body[header_len + data_len ..][0..AesGcm.tag_length];
    AesGcm.encrypt(ciphertext, tag, record, "", nonce, key);
    return body;
}

const testing = std.testing;
const ua_public_b64 =
    "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcx" ++
    "aOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4";

fn fixture(comptime len: usize, encoded: []const u8) ![len]u8 {
    var bytes: [len]u8 = undefined;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    try testing.expectEqual(len, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(&bytes, encoded);
    return bytes;
}

test "web push crypto matches RFC 8291 section 5 body" {
    const sender_secret = try fixture(32, "yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw");
    const sender = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(sender_secret));
    const ua_public = try fixture(public_key_len, ua_public_b64);
    const auth = try fixture(auth_len, "BTBZMqHH6r4Tts7J_aSIgg");
    const salt = try fixture(salt_len, "DGv6ra1nlYgDCS1FRnbzlw");
    const expected = try fixture(
        144,
        "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27ml" ++
            "mlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPT" ++
            "pK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN",
    );
    const receiver = try Receiver.parse(&ua_public, &auth);
    const actual = try seal(testing.allocator, "When I grow up, I want to be a watermelon", receiver, salt, sender);
    defer testing.allocator.free(actual);
    try testing.expectEqualSlices(u8, &expected, actual);
}

test "web push crypto bounds the framed body and uses fresh salts and sender points" {
    const ua_public = try fixture(public_key_len, ua_public_b64);
    const auth: [auth_len]u8 = @splat(1);
    const plaintext: [max_plaintext]u8 = @splat('x');
    const one = try encrypt(testing.allocator, testing.io, &plaintext, &ua_public, &auth);
    defer testing.allocator.free(one);
    const two = try encrypt(testing.allocator, testing.io, &plaintext, &ua_public, &auth);
    defer testing.allocator.free(two);

    try testing.expectEqual(@as(usize, 4096), one.len);
    try testing.expectEqual(@as(u32, 4096), std.mem.readInt(u32, one[salt_len..][0..4], .big));
    try testing.expectEqual(@as(u8, public_key_len), one[salt_len + 4]);
    try testing.expect(!std.mem.eql(u8, one[0..salt_len], two[0..salt_len]));
    try testing.expect(!std.mem.eql(u8, one[header_len - public_key_len .. header_len], two[header_len - public_key_len .. header_len]));
    const oversized: [max_plaintext + 1]u8 = @splat('x');
    try testing.expectError(error.PayloadTooLarge, encrypt(testing.allocator, testing.io, &oversized, &ua_public, &auth));
}

test "web push crypto refuses malformed receiver points and auth lengths" {
    const ua_public = try fixture(public_key_len, ua_public_b64);
    const auth: [auth_len]u8 = @splat(1);
    const receiver = try Receiver.parse(&ua_public, &auth);
    const compressed = receiver.point.toCompressedSec1();
    try testing.expectError(error.InvalidReceiverKey, encrypt(testing.allocator, testing.io, "", &compressed, &auth));
    var off_curve: [public_key_len]u8 = @splat(0);
    off_curve[0] = 4;
    try testing.expectError(error.InvalidReceiverKey, encrypt(testing.allocator, testing.io, "", &off_curve, &auth));
    try testing.expectError(error.InvalidAuthSecret, encrypt(testing.allocator, testing.io, "", &ua_public, auth[1..]));
    try testing.expectError(error.InvalidAuthSecret, encrypt(testing.allocator, testing.io, "", &ua_public, &([_]u8{0} ++ auth)));
}
