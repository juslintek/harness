const std = @import("std");
const keys = @import("../agents/keys.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const peer_auth = @import("peer_auth.zig");

const Allocator = std.mem.Allocator;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const base64 = std.base64.standard;
const secret_name = "federation.key";
const pkcs8_prefix = "\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20";
const PrivateDer = [pkcs8_prefix.len + Ed25519.KeyPair.seed_length]u8;

pub const Identity = struct {
    instance_id: []const u8,
    name: []const u8,
    public_key: []const u8,
    fingerprint: [16]u8,
    key_pair: Ed25519.KeyPair,
};

fn generateStored(arena: Allocator, io: std.Io) ![]const u8 {
    var der: PrivateDer = undefined;
    der[0..pkcs8_prefix.len].* = pkcs8_prefix.*;
    try io.randomSecure(der[pkcs8_prefix.len..]);
    const encoded = try arena.alloc(u8, base64.Encoder.calcSize(der.len));
    return base64.Encoder.encode(encoded, &der);
}

pub fn loadFromStore(store: *keys.Store, arena: Allocator, instance_id: *const [ids.uuid_len]u8) !Identity {
    var diag: keys.Diag = .{};
    const stored = try store.readOrCreateNamed(arena, &diag, secret_name, generateStored);
    var der: PrivateDer = undefined;
    if ((base64.Decoder.calcSizeForSlice(stored) catch return error.InvalidFederationKey) != der.len) {
        return error.InvalidFederationKey;
    }
    base64.Decoder.decode(&der, stored) catch return error.InvalidFederationKey;
    if (!std.mem.startsWith(u8, &der, pkcs8_prefix)) return error.InvalidFederationKey;
    const key_pair = Ed25519.KeyPair.generateDeterministic(der[pkcs8_prefix.len..].*) catch return error.InvalidFederationKey;
    const spki = peer_auth.spki_prefix.* ++ key_pair.public_key.toBytes();
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&spki, &digest, .{});
    const public_key = try arena.alloc(u8, base64.Encoder.calcSize(spki.len));
    return .{
        .instance_id = instance_id,
        .name = try std.fmt.allocPrint(arena, "harness-{s}", .{instance_id[0..8]}),
        .public_key = base64.Encoder.encode(public_key, &spki),
        .fingerprint = std.fmt.bytesToHex(digest[0..8].*, .lower),
        .key_pair = key_pair,
    };
}

pub fn load(call: *Call) !Identity {
    const agents = call.services.agents orelse return error.MissingAgentsContext;
    return loadFromStore(&agents.keys, call.res.arena, &call.services.health.instance_id);
}

pub fn get(call: *Call) !void {
    const identity = try load(call);
    try headers.sendJson(call.res, .{
        .instanceId = identity.instance_id,
        .name = identity.name,
        .publicKey = identity.public_key,
        .fingerprint = identity.fingerprint,
    });
}

test "federation: load the Bun PKCS8 identity from the named secret" {
    const testing = std.testing;
    const AgentsCtx = @import("../agents/routes.zig").Ctx;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buf[0..try tmp.dir.realPath(testing.io, &home_buf)];
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const agents = try AgentsCtx.create(testing.allocator, testing.io, home, &env);
    defer agents.destroy();
    const id = "01234567-89ab-cdef-0123-456789abcdef";
    const pkcs8 = "MC4CAQAwBQYDK2VwBCIEIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f";
    const spki = "MCowBQYDK2VwAyEAA6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg=";
    const contents = "{\"openai\":\"synthetic\",\"federation.key\":\"" ++ pkcs8 ++ "\"}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secrets.json", .data = contents });
    const identity = try loadFromStore(&agents.keys, alloc, id);
    try testing.expectEqualStrings(id, identity.instance_id);
    try testing.expectEqualStrings("harness-01234567", identity.name);
    try testing.expectEqualStrings(spki, identity.public_key);
    try testing.expectEqualStrings("a050837d85070582", &identity.fingerprint);

    const message = "Harness interoperability fixture";
    const signature = (try identity.key_pair.sign(message, null)).toBytes();
    var encoded: [base64.Encoder.calcSize(signature.len)]u8 = undefined;
    const zig_signature = base64.Encoder.encode(&encoded, &signature);
    const bun_signature = "1jvjczzPGuR2Jl9q09UUUq+ZXaEO4ISFyQjXChrmFLUL66pbm4VnNqvgg6Iu+YSD80bVUy2suIlueWW3wrBmCA==";
    try testing.expectEqualStrings(bun_signature, zig_signature);
    try testing.expect(peer_auth.validSignature(spki, message, bun_signature));
    try testing.expectEqualStrings(contents, try tmp.dir.readFileAlloc(testing.io, "secrets.json", alloc, .limited(1024)));

    for ([_][]const u8{ "", "not a key", "A" ++ pkcs8[1..] }) |invalid| {
        const malformed = try std.fmt.allocPrint(alloc, "{{\"federation.key\":\"{s}\"}}", .{invalid});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "secrets.json", .data = malformed });
        try testing.expectError(error.InvalidFederationKey, loadFromStore(&agents.keys, alloc, id));
        try testing.expectEqualStrings(malformed, try tmp.dir.readFileAlloc(testing.io, "secrets.json", alloc, .limited(1024)));
    }
}
