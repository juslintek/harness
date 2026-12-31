import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, type KeyObject, randomBytes, sign } from "node:crypto";
import { join } from "node:path";
import { api } from "../kit/client";
import { boot } from "../kit/server";

const path = "/federation/ping?probe=1";
const audience = "0190a0b0-0000-7000-8000-000000000000";
const registered = "federation-ping-registered";
const other = "federation-ping-other";
const unknown = "federation-ping-unknown";

function signedHeaders(
  instance: string,
  privateKey: KeyObject,
  request: { path?: string; audience?: string; timestamp?: number } = {},
) {
  const timestamp = String(request.timestamp ?? Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const bodyHash = createHash("sha256").update("").digest("hex");
  const canonical = [
    "GET",
    request.path ?? path,
    timestamp,
    nonce,
    bodyHash,
    instance,
    request.audience ?? audience,
  ].join("\n");
  return {
    "x-harness-instance": instance,
    "x-harness-timestamp": timestamp,
    "x-harness-nonce": nonce,
    "x-harness-signature": sign(null, Buffer.from(canonical), privateKey).toString("base64url"),
  };
}

function seedPeers(db: Database, peerKey: KeyObject, otherKey: KeyObject): void {
  db.run("INSERT INTO instance (id, created_at) VALUES (?, 1)", [audience]);
  const peer = db.query(
    "INSERT INTO peers (id, name, url, public_key, paired_at) VALUES (?, ?, ?, ?, 1)",
  );
  for (const [id, publicKey] of [
    [registered, peerKey],
    [other, otherKey],
  ] as const) {
    const encoded = publicKey.export({ format: "der", type: "spki" }).toString("base64");
    peer.run(
      id,
      id,
      `https://${id}.example.test`,
      id === registered ? `${encoded.slice(0, 20)}\r\n${encoded.slice(20)} ` : encoded,
    );
  }
}

async function expectDenied(
  ping: (headers?: Record<string, string>) => Promise<Response>,
  peerKey: KeyObject,
  otherKey: KeyObject,
  unknownKey: KeyObject,
) {
  const denied = [
    ["unsigned", {}],
    ["invalid signature", signedHeaders(registered, otherKey)],
    ["unknown peer", signedHeaders(unknown, unknownKey)],
    ["wrong query", signedHeaders(registered, peerKey, { path: "/federation/ping" })],
    ["wrong audience", signedHeaders(registered, peerKey, { audience: other })],
    ["expired", signedHeaders(registered, peerKey, { timestamp: Date.now() - 360_000 })],
  ] as const;
  for (const [label, headers] of denied) {
    const response = await ping(headers);
    expect(response.status, label).toBe(401);
    expect(await response.json(), label).toEqual({ error: "unauthorized" });
  }
}

test("C2-federation-ping [phase:2] [slice:federation] accepts a signed peer and persists its ping", async () => {
  const peerKey = generateKeyPairSync("ed25519");
  const otherKey = generateKeyPairSync("ed25519");
  const unknownKey = generateKeyPairSync("ed25519");
  const server = await boot({ seed: (db) => seedPeers(db, peerKey.publicKey, otherKey.publicKey) });
  try {
    const client = api(server);
    const ping = (headers: Record<string, string> = {}) =>
      client.call("GET", path, { headers: { origin: null, ...headers } });
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const peers = db.query<{ id: string; last_seen_at: number | null }, []>(
      "SELECT id, last_seen_at FROM peers ORDER BY id",
    );
    const nonces = db.query<{ nonce: string; at: number }, []>(
      "SELECT nonce, at FROM fed_nonces ORDER BY nonce",
    );
    await expectDenied(ping, peerKey.privateKey, otherKey.privateKey, unknownKey.privateKey);
    expect(peers.all()).toEqual([
      { id: other, last_seen_at: null },
      { id: registered, last_seen_at: null },
    ]);
    expect(nonces.all()).toEqual([]);

    const headers = signedHeaders(registered, peerKey.privateKey);
    const accepted = await ping(headers);
    expect(accepted.status).toBe(200);
    expect(await accepted.json()).toEqual({ ok: true, instanceId: audience });
    const observed = nonces.all();
    expect(observed).toEqual([{ nonce: headers["x-harness-nonce"], at: expect.any(Number) }]);
    const at = observed[0]?.at ?? 0;
    expect(at).toBeGreaterThanOrEqual(Number(headers["x-harness-timestamp"]));
    expect(at).toBeLessThanOrEqual(Date.now());
    const seen = [
      { id: other, last_seen_at: null },
      { id: registered, last_seen_at: at },
    ];
    expect(peers.all()).toEqual(seen);

    const duplicate = await ping(headers);
    expect(duplicate.status).toBe(401);
    expect(await duplicate.json()).toEqual({ error: "unauthorized" });
    expect(nonces.all()).toEqual(observed);
    expect(peers.all()).toEqual(seen);

    expect((await ping(signedHeaders(other, otherKey.privateKey))).status).toBe(200);
    const alias = "/federation/ping/?probe=1";
    const signedAlias = signedHeaders(registered, peerKey.privateKey, { path: alias });
    expect((await client.call("GET", alias, { headers: signedAlias })).status).toBe(404);
  } finally {
    await server.stop();
  }
});
