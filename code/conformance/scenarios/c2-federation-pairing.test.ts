import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import {
  createHash,
  createPublicKey,
  generateKeyPairSync,
  type KeyObject,
  randomBytes,
  sign,
  verify,
} from "node:crypto";
import { existsSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot, type Target } from "../kit/server";

const identityPath = "/api/federation/identity";
const invitePath = "/api/federation/invites";
const dialPath = "/api/federation/peers/pair";
const peersPath = "/api/federation/peers";
const pingPath = "/federation/ping";

const hash = (value: string | Buffer) => createHash("sha256").update(value).digest("hex");

function seed(db: Database, privateKey: KeyObject, deployToken?: string) {
  const home = dirname(db.filename);
  writeFileSync(
    join(home, "secrets.json"),
    JSON.stringify({
      "federation.key": privateKey.export({ format: "der", type: "pkcs8" }).toString("base64"),
      "fixture.setting": "keep",
    }),
    { mode: 0o600 },
  );
  if (deployToken) writeFileSync(join(home, "pair-invite"), `${deployToken}\n`, { mode: 0o600 });
  return {
    admin: seedSession(db, { admin: true, stepUp: true }),
    adminWithoutStepUp: seedSession(db, { admin: true }),
    member: seedSession(db, { stepUp: true }),
  };
}

async function instance(target?: Target, deployToken?: string, configuredOrigin?: string) {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  let sessions!: ReturnType<typeof seed>;
  const server = await boot({
    ...(target === undefined ? {} : { target }),
    ...(configuredOrigin === undefined ? {} : { env: { HARNESS_ORIGIN: configuredOrigin } }),
    seed: (db) => (sessions = seed(db, privateKey, deployToken)),
  });
  return {
    server,
    privateKey,
    key: publicKey.export({ format: "der", type: "spki" }).toString("base64"),
    admin: api(server, sessions.admin),
    member: api(server, sessions.member),
    withoutStepUp: api(server, sessions.adminWithoutStepUp),
  };
}

type Instance = Awaited<ReturnType<typeof instance>>;

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

async function identity(peer: Instance) {
  const found = await peer.admin.json<{
    instanceId: string;
    name: string;
    publicKey: string;
    fingerprint: string;
  }>("GET", identityPath);
  expect(found).toEqual({
    instanceId: expect.any(String),
    name: `harness-${found.instanceId.slice(0, 8)}`,
    publicKey: peer.key,
    fingerprint: hash(Buffer.from(peer.key, "base64")).slice(0, 16),
  });
  return found;
}

async function invite(peer: Instance): Promise<string> {
  const response = await peer.admin.call("POST", invitePath);
  expect(response.status).toBe(201);
  const { token, expiresAt } = (await response.json()) as { token: string; expiresAt: number };
  expect(token.length).toBe(43);
  expect(expiresAt).toBeGreaterThan(Date.now());
  return token;
}

function spend(peer: Instance, token: string) {
  using db = new Database(join(peer.server.home, "harness.db"), { readonly: true });
  return db
    .query<{ used_at: number | null }, [string]>("SELECT used_at FROM fed_invites WHERE hash = ?")
    .get(hash(token))?.used_at;
}

function dial(from: Instance, to: Instance, token: string) {
  return from.admin.call("POST", dialPath, {
    body: { url: `${to.server.origin}/ui?old=1`, token },
  });
}

async function ping(from: Instance, to: Instance, signer: string, audience: string) {
  const timestamp = String(Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const message = ["GET", pingPath, timestamp, nonce, hash(""), signer, audience].join("\n");
  expect(
    await api(to.server).json("GET", pingPath, {
      headers: {
        origin: null,
        "x-harness-instance": signer,
        "x-harness-timestamp": timestamp,
        "x-harness-nonce": nonce,
        "x-harness-signature": sign(null, Buffer.from(message), from.privateKey).toString(
          "base64url",
        ),
      },
    }),
  ).toEqual({ ok: true, instanceId: audience });
}

const otherTarget = process.env.HARNESS_PAIR_RECEIVER;
const receiver: Target | undefined =
  otherTarget === "ts" || otherTarget === "zig" ? otherTarget : undefined;

async function checkPairingAccess(left: Instance, right: Instance) {
  await expectError(await api(right.server).call("GET", identityPath), 401, "unauthorized");
  await expectError(await right.member.call("POST", invitePath), 403, "forbidden");
  await expectError(await right.withoutStepUp.call("POST", invitePath), 403, "step_up_required");
  await expectError(await left.withoutStepUp.call("POST", dialPath), 403, "step_up_required");
  await expectError(
    await right.admin.call("POST", invitePath, { headers: { origin: "https://elsewhere.test" } }),
    403,
    "forbidden origin",
  );
}

async function checkPairingRollback(left: Instance, right: Instance, token: string) {
  using db = new Database(join(right.server.home, "harness.db"));
  db.run(`CREATE TRIGGER reject_fixture_peer BEFORE INSERT ON peers
    BEGIN SELECT RAISE(ABORT, 'fixture pair write failed'); END`);
  try {
    await expectError(await dial(left, right, token), 400, "peer refused pairing (500)");
    expect(spend(right, token)).toBeNull();
  } finally {
    db.run("DROP TRIGGER reject_fixture_peer");
  }
}

async function checkStoredKey(left: Instance, right: Instance, id: string) {
  using db = new Database(join(right.server.home, "harness.db"));
  const legacy = Buffer.from(left.key, "base64").toString("base64url");
  db.run("UPDATE peers SET public_key = ? WHERE id = ?", [legacy, id]);
  const token = await invite(right);
  expect((await dial(left, right, token)).status).toBe(200);
  const lookup = db.query<{ public_key: string }, [string]>(
    "SELECT public_key FROM peers WHERE id = ?",
  );
  expect(lookup.get(id)?.public_key).toBe(legacy);
  const duplicate = "pair-fixture-duplicate";
  const fresh = await invite(right);
  const url = left.server.origin;
  const message = JSON.stringify(["harness-pair/v2", "request", fresh, duplicate, "", url]);
  await expectError(
    await api(right.server).call("POST", "/federation/pair", {
      body: {
        instanceId: duplicate,
        name: "Fixture duplicate",
        url,
        publicKey: left.key,
        proof: sign(null, Buffer.from(message), left.privateKey).toString("base64url"),
        token: fresh,
      },
      headers: { origin: null },
    }),
    403,
    "invite refused",
  );
  expect(lookup.get(duplicate)).toBeNull();
  expect(spend(right, fresh)).toEqual(expect.any(Number));
}

test("C2-federation-pair [phase:2] [slice:federation] signs the canonical configured origin", async () => {
  const token = randomBytes(32).toString("base64url");
  const origin = "https://127.0.0.1";
  const target = receiver ?? (process.env.HARNESS_TARGET === "zig" ? "zig" : "ts");
  const right = await instance(target, token, `${origin}.`);
  try {
    const signer = generateKeyPairSync("ed25519");
    const id = "pair-fixture-sender";
    const url = "https://sender.example.test";
    const request = JSON.stringify(["harness-pair/v2", "request", token, id, "", url]);
    const peer = api(right.server);
    const answer = await peer.json<{ instanceId: string; url: string; proof: string }>(
      "POST",
      "/federation/pair",
      {
        headers: { origin: null, host: target === "zig" ? "127.0.0.1." : "127.0.0.1" },
        body: {
          instanceId: id,
          name: "Fixture sender",
          url,
          publicKey: signer.publicKey.export({ format: "der", type: "spki" }).toString("base64"),
          proof: sign(null, Buffer.from(request), signer.privateKey).toString("base64url"),
          token,
        },
      },
    );
    expect(answer.url).toBe(origin);
    const response = JSON.stringify([
      "harness-pair/v2",
      "answer",
      token,
      answer.instanceId,
      id,
      origin,
    ]);
    expect(
      verify(
        null,
        Buffer.from(response),
        createPublicKey(right.privateKey),
        Buffer.from(answer.proof, "base64url"),
      ),
    ).toBe(true);
    expect(spend(right, token)).toEqual(expect.any(Number));
  } finally {
    await right.server.stop();
  }
});

test("C2-federation-pair [phase:2] [slice:federation] dials a second server, spends one invite, and exchanges signed pings", async () => {
  const left = await instance();
  try {
    const right = await instance(receiver);
    try {
      const a = await identity(left);
      const b = await identity(right);
      expect(a.instanceId).not.toBe(b.instanceId);
      await checkPairingAccess(left, right);
      const token = await invite(right);
      expect(spend(right, token)).toBeNull();
      await expectError(
        await api(right.server).call("POST", "/federation/pair", {
          body: { token },
          headers: { origin: null },
        }),
        400,
        "invalid body",
      );
      expect(spend(right, token)).toBeNull();
      await checkPairingRollback(left, right, token);
      const replies = await Promise.all([dial(left, right, token), dial(left, right, token)]);
      const accepted = replies.find((response) => response.ok);
      const refused = replies.find((response) => !response.ok);
      expect(accepted?.status).toBe(200);
      expect(await accepted?.json()).toEqual({ id: b.instanceId, name: b.name });
      if (!refused) throw new Error("both requests spent the invite");
      await expectError(refused, 400, "peer refused pairing (403)");
      expect(spend(right, token)).toEqual(expect.any(Number));
      await ping(left, right, a.instanceId, b.instanceId);
      await ping(right, left, b.instanceId, a.instanceId);
      expect(await left.admin.json("GET", peersPath)).toMatchObject([
        { id: b.instanceId, url: right.server.origin },
      ]);
      expect(await right.admin.json("GET", peersPath)).toMatchObject([
        { id: a.instanceId, url: left.server.origin },
      ]);
      await checkStoredKey(left, right, a.instanceId);
      await right.admin.json("DELETE", `${peersPath}/${a.instanceId}`);
      const next = await invite(right);
      await expectError(await dial(left, right, next), 400, "peer refused pairing (403)");
      expect(spend(right, next)).toBeNull();
    } finally {
      await right.server.stop();
    }
  } finally {
    await left.server.stop();
  }
});

test("C2-federation-pair [phase:2] [slice:federation] imports a deploy invite before listening", async () => {
  const token = randomBytes(32).toString("base64url");
  const left = await instance();
  try {
    const right = await instance(receiver, token);
    try {
      expect(existsSync(join(right.server.home, "pair-invite"))).toBe(false);
      expect(spend(right, token)).toBeNull();
      expect((await dial(left, right, token)).status).toBe(200);
      expect(spend(right, token)).toEqual(expect.any(Number));
    } finally {
      await right.server.stop();
    }
  } finally {
    await left.server.stop();
  }
});

test("C2-federation-pair [phase:2] [slice:federation] starts after discarding a malformed deploy invite", async () => {
  const right = await instance(receiver, "invalid fixture token");
  try {
    expect(existsSync(join(right.server.home, "pair-invite"))).toBe(false);
    expect(await invite(right)).toHaveLength(43);
  } finally {
    await right.server.stop();
  }
});
