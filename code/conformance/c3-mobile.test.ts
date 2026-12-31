import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { api, openWs, until } from "./kit/client";
import { createDevice, type Device } from "./kit/device";
import { type SeededSession, seedSession } from "./kit/seed";
import { type Booted, lazyBoot } from "./kit/server";

interface Enrolled {
  token: string;
  deviceId: string;
  userId: string;
  orgId: string;
}

const lazy = lazyBoot({});
afterAll(() => lazy.stop());

const enrollPayload = (origin: string, challengeId: string, nonce: string): string =>
  `harness-mobile-enroll-v1|${origin}|${challengeId}|${nonce}`;

const stepUpPayload = (origin: string, sessId: string, chalId: string, nonce: string): string =>
  `harness-mobile-stepup-v1|${origin}|${sessId}|${chalId}|${nonce}`;

async function firstRunCode(server: Booted): Promise<string> {
  await until(() => /first-run enrollment: .*\n/.test(server.stdout()), "the first-run line");
  return /#\/enroll\/([a-z2-7-]+)$/m.exec(server.stdout())?.[1] ?? "";
}

async function performEnroll(server: Booted, device: Device): Promise<Enrolled> {
  const code = await firstRunCode(server);
  const optRes = await api(server).call("POST", `/api/auth/mobile/enroll/${code}/options`, {
    headers: { "x-harness-mobile": "1" },
    body: { deviceName: "iPhone 16", platform: "ios", email: "alice@example.com", name: "Alice" },
  });
  expect(optRes.status).toBe(200);
  const opt = (await optRes.json()) as { challengeId: string; nonce: string; userId: string };
  const sig = await device.sign(enrollPayload(server.origin, opt.challengeId, opt.nonce));

  const verRes = await api(server).call("POST", `/api/auth/mobile/enroll/${code}/verify`, {
    headers: { "x-harness-mobile": "1" },
    body: {
      challengeId: opt.challengeId,
      userId: opt.userId,
      deviceName: "iPhone 16",
      platform: "ios",
      publicKeySpki: device.publicKeySpki,
      signature: sig,
    },
  });
  expect(verRes.status).toBe(200);
  const ver = (await verRes.json()) as { token: string; deviceId: string; recoveryCodes: string[] };
  expect(ver.token).toStartWith("hmob_");
  expect(ver.recoveryCodes).toHaveLength(10);

  const me = await api(server).json<{ orgs: { id: string }[] }>("GET", "/api/auth/me", {
    headers: { authorization: `Bearer ${ver.token}` },
  });
  return {
    token: ver.token,
    deviceId: ver.deviceId,
    userId: opt.userId,
    orgId: me.orgs[0]?.id ?? "",
  };
}

function injectCookieSession(server: Booted, userId: string): string {
  const token = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
  const tokenHash = new Bun.CryptoHasher("sha256").update(token).digest("hex");
  const now = Date.now();
  const db = new Database(join(server.home, "harness.db"));
  db.run(
    `INSERT INTO sessions (id, user_id, token_hash, method, user_agent, created_at, last_seen_at, expires_at, step_up_at)
     VALUES (?, ?, ?, 'passkey', 'test', ?, ?, ?, ?)`,
    [Bun.randomUUIDv7(), userId, tokenHash, now, now, now + 86400000, now],
  );
  db.close();
  return `harness_session=${token}`;
}

let device: Device;
let enrolled: Enrolled;

test("C3-mobile: enrollment with WebCrypto P-256 SPKI/P1363 signature [slice:mobile] [focus:enroll]", async () => {
  const server = await lazy.get();
  device = await createDevice();
  enrolled = await performEnroll(server, device);
  expect(enrolled.token).toStartWith("hmob_");
  expect(enrolled.orgId).toBeTruthy();
});

test("C3-mobile: authenticated GET /api/auth/me and /ws without cookies [slice:mobile] [focus:auth]", async () => {
  const server = await lazy.get();
  const meRes = await api(server).call("GET", "/api/auth/me", {
    headers: { authorization: `Bearer ${enrolled.token}` },
  });
  expect(meRes.status).toBe(200);
  const me = (await meRes.json()) as { session: { method: string }; orgs: { id: string }[] };
  expect(me.session.method).toBe("mobile");
  expect(me.orgs.some((o) => o.id === enrolled.orgId)).toBe(true);

  const ws = await openWs(server, `org:${enrolled.orgId}`, undefined as never, {
    authorization: `Bearer ${enrolled.token}`,
  });
  expect(ws).toBeDefined();
  ws.close();
});

test("C3-mobile: CSRF origin isolation between cookie and bearer token [slice:mobile] [focus:csrf]", async () => {
  const server = await lazy.get();
  const cookie = injectCookieSession(server, enrolled.userId);

  const noOrigin = await api(server, { cookie }).call("POST", "/api/orgs", {
    headers: { origin: null },
    body: { name: "No Origin Org", slug: "no-origin-org" },
  });
  expect(noOrigin.status).toBe(403);

  const badBearer = await api(server, { cookie }).call("POST", "/api/orgs", {
    headers: { authorization: "Bearer hmob_invalid" },
    body: { name: "Bad Bearer Org", slug: "bad-bearer-org" },
  });
  expect(badBearer.status).toBe(401);

  const goodBearer = await api(server).call("POST", "/api/orgs", {
    headers: { origin: null, authorization: `Bearer ${enrolled.token}` },
    body: { name: "Mobile Org", slug: "mobile-org" },
  });
  expect(goodBearer.status).toBe(201);
});

test("C3-mobile: step-up round-trip, signature verification and replay rejection [slice:mobile] [focus:stepup]", async () => {
  const server = await lazy.get();
  const db = new Database(join(server.home, "harness.db"));
  db.run("UPDATE sessions SET step_up_at = ? WHERE method = 'mobile'", [
    Date.now() - 10 * 60 * 1000,
  ]);
  db.close();

  const haltStale = await api(server).call("POST", "/api/halt", {
    headers: { authorization: `Bearer ${enrolled.token}` },
    body: { halted: true },
  });
  expect(haltStale.status).toBe(403);
  expect((await haltStale.json()) as { error: string }).toEqual({ error: "step_up_required" });

  const optRes = await api(server).call("POST", "/api/auth/mobile/step-up/options", {
    headers: { authorization: `Bearer ${enrolled.token}` },
    body: {},
  });
  expect(optRes.status).toBe(200);
  const { challengeId, nonce } = (await optRes.json()) as { challengeId: string; nonce: string };

  const me = await api(server).json<{ session: { id: string } }>("GET", "/api/auth/me", {
    headers: { authorization: `Bearer ${enrolled.token}` },
  });
  const sig = await device.sign(stepUpPayload(server.origin, me.session.id, challengeId, nonce));

  const verRes = await api(server).call("POST", "/api/auth/mobile/step-up/verify", {
    headers: { authorization: `Bearer ${enrolled.token}` },
    body: { challengeId, signature: sig },
  });
  expect(verRes.status).toBe(200);
  expect(((await verRes.json()) as { ok: boolean }).ok).toBe(true);

  const replay = await api(server).call("POST", "/api/auth/mobile/step-up/verify", {
    headers: { authorization: `Bearer ${enrolled.token}` },
    body: { challengeId, signature: sig },
  });
  expect(replay.status).toBe(400);

  const haltDone = await api(server).call("POST", "/api/halt", {
    headers: { authorization: `Bearer ${enrolled.token}` },
    body: { halted: false },
  });
  expect(haltDone.status).toBe(200);
});

test("C3-mobile: mobile push target registration and listing [slice:mobile] [focus:notify]", async () => {
  const server = await lazy.get();
  const regRes = await api(server).call("POST", "/api/notify/push/mobile", {
    headers: { authorization: `Bearer ${enrolled.token}` },
    body: {
      relayUrl: `http://127.0.0.1:${server.port}/relay`,
      platform: "ios",
      appId: "com.example.harness",
      pushToken: "0123456789abcdef0123456789abcdef",
      relaySecret: "0123456789abcdef0123456789abcdef",
    },
  });
  expect(regRes.status).toBe(201);
  const { id } = (await regRes.json()) as { id: string };

  const listRes = await api(server).call("GET", "/api/notify/targets", {
    headers: { authorization: `Bearer ${enrolled.token}` },
  });
  expect(listRes.status).toBe(200);
  const targets = (await listRes.json()) as { id: string; channel: string }[];
  expect(targets.some((t) => t.id === id && t.channel === "push")).toBe(true);
});

test("C3-mobile: device revocation closes open /ws with 4401 and invalidates token [slice:mobile] [focus:revoke]", async () => {
  const server = await lazy.get();
  const ws = await openWs(server, `org:${enrolled.orgId}`, undefined as never, {
    authorization: `Bearer ${enrolled.token}`,
  });

  const delRes = await api(server).call("DELETE", `/api/auth/mobile/devices/${enrolled.deviceId}`, {
    headers: { authorization: `Bearer ${enrolled.token}` },
  });
  expect(delRes.status).toBe(200);

  const code = await ws.closed;
  expect(code).toBe(4401);

  const meRevoked = await api(server).call("GET", "/api/auth/me", {
    headers: { authorization: `Bearer ${enrolled.token}` },
  });
  expect(meRevoked.status).toBe(401);
});

const pairStartPath = "/api/auth/mobile/pair/start";
const pairOptionsPath = "/api/auth/mobile/pair/options";
const pairVerifyPath = "/api/auth/mobile/pair/verify";
const nativeHeaders = { origin: null, "x-harness-mobile": "1" };
const pairMetadata = { deviceName: "  Pixel Test  ", platform: "android" };

interface PairStart {
  code: string;
  uri: string;
  expiresAt: number;
}

interface PairOptions {
  challengeId: string;
  nonce: string;
  rpOrigin: string;
}

interface Paired {
  token: string;
  deviceId: string;
  user: { id: string };
}

async function startPairing(server: Booted, owner: SeededSession, stale: SeededSession) {
  const denied = await api(server, stale).call("POST", pairStartPath, { body: {} });
  expect(denied.status).toBe(403);
  expect(await denied.json()).toEqual({ error: "step_up_required" });
  expect((await api(server).call("POST", pairStartPath, { body: {} })).status).toBe(401);

  const started = Date.now();
  const response = await api(server, owner).call("POST", pairStartPath, { body: {} });
  expect(response.status).toBe(201);
  const { code, uri, expiresAt } = (await response.json()) as PairStart;
  expect(code).toMatch(/^[a-zA-Z0-9_-]{43}$/);
  expect(uri).toBe(`harness://pair?origin=${encodeURIComponent(server.origin)}&code=${code}`);
  expect(expiresAt).toBeGreaterThanOrEqual(started + 300_000);
  expect(expiresAt).toBeLessThanOrEqual(Date.now() + 300_000);

  const noOriginCookie = await api(server, owner).call("POST", pairOptionsPath, {
    headers: nativeHeaders,
    body: { ...pairMetadata, code },
  });
  expect(noOriginCookie.status).toBe(403);
  return code;
}

function requestPairOptions(server: Booted, code: string): Promise<PairOptions> {
  return api(server).json<PairOptions>("POST", pairOptionsPath, {
    headers: nativeHeaders,
    body: { ...pairMetadata, code },
  });
}

async function pairingProof(device: Device, options: PairOptions, code: string) {
  return {
    ...pairMetadata,
    code,
    challengeId: options.challengeId,
    publicKeySpki: device.publicKeySpki,
    signature: await device.sign(
      `harness-mobile-pair-v1|${options.rpOrigin}|${options.challengeId}|${options.nonce}`,
    ),
  };
}

function confirmPairing(server: Booted, body: Awaited<ReturnType<typeof pairingProof>>) {
  return api(server).call("POST", pairVerifyPath, { headers: nativeHeaders, body });
}

async function rejectFailedDeviceInsert(
  server: Booted,
  proof: Awaited<ReturnType<typeof pairingProof>>,
) {
  const db = new Database(join(server.home, "harness.db"));
  try {
    db.run(`CREATE TRIGGER reject_test_mobile_device BEFORE INSERT ON mobile_devices
            BEGIN SELECT RAISE(ABORT, 'fixture failure'); END`);
    const rejected = await confirmPairing(server, proof);
    expect(rejected.status).toBe(400);
    expect(await rejected.json()).toEqual({ error: "invalid_code" });
    const hasUsedCode = db.query("SELECT 1 FROM mobile_pair_codes WHERE used_at IS NOT NULL").get();
    const hasUsedChallenge = db
      .query("SELECT 1 FROM mobile_challenges WHERE purpose = 'pair' AND used_at IS NOT NULL")
      .get();
    expect(hasUsedCode).toBeNull();
    expect(hasUsedChallenge).toBeNull();
    expect(db.query("SELECT 1 FROM sessions WHERE method = 'mobile'").get()).toBeNull();
  } finally {
    db.run("DROP TRIGGER IF EXISTS reject_test_mobile_device");
    db.close();
  }
}

async function verifyPairedSession(server: Booted, paired: Paired, owner: SeededSession) {
  expect(Object.keys(paired).sort()).toEqual(["deviceId", "token", "user"]);
  expect(paired.user.id).toBe(owner.userId);
  expect(paired.token).toMatch(/^hmob_[a-zA-Z0-9_-]{43}$/);
  const headers = { authorization: `Bearer ${paired.token}` };
  const client = api(server);
  const me = await client.json<{ session: { method: string } }>("GET", "/api/auth/me", { headers });
  expect(me.session.method).toBe("mobile");
  const devices = await client.json<unknown[]>("GET", "/api/auth/mobile/devices", { headers });
  expect(devices).toEqual([
    expect.objectContaining({
      id: paired.deviceId,
      name: "Pixel Test",
      platform: "android",
      current: true,
    }),
  ]);
}

async function verifyPairExpiry(server: Booted, device: Device, code: string) {
  const started = Date.now();
  const options = await requestPairOptions(server, code);
  const db = new Database(join(server.home, "harness.db"));
  try {
    const row = db
      .query<{ expires_at: number }, [string]>(
        "SELECT expires_at FROM mobile_challenges WHERE id = ?",
      )
      .get(options.challengeId);
    expect(row?.expires_at).toBeGreaterThanOrEqual(started + 300_000);
    expect(row?.expires_at).toBeLessThanOrEqual(Date.now() + 300_000);
    db.run("UPDATE mobile_challenges SET expires_at = 0 WHERE id = ?", [options.challengeId]);
    const expiredChallenge = await confirmPairing(
      server,
      await pairingProof(device, options, code),
    );
    expect(expiredChallenge.status).toBe(400);
    expect(await expiredChallenge.json()).toEqual({ error: "invalid_challenge" });

    db.run("UPDATE mobile_pair_codes SET expires_at = 0 WHERE used_at IS NULL");
    const expiredCode = await api(server).call("POST", pairOptionsPath, {
      headers: nativeHeaders,
      body: { ...pairMetadata, code },
    });
    expect(expiredCode.status).toBe(400);
    expect(await expiredCode.json()).toEqual({ error: "invalid_code" });
  } finally {
    db.close();
  }
}

test("C3-mobile: pairing requires step-up and consumes its proof once [slice:mobile] [focus:pair]", async () => {
  let owner!: SeededSession;
  let stale!: SeededSession;
  const fixture = lazyBoot({
    seed(db) {
      owner = seedSession(db, { stepUp: true });
      stale = seedSession(db);
    },
  });
  try {
    const server = await fixture.get();
    const code = await startPairing(server, owner, stale);
    const options = await requestPairOptions(server, `  ${code}  `);
    expect(options.rpOrigin).toBe(server.origin);
    const device = await createDevice();
    const proof = await pairingProof(device, options, code);

    const spare = await api(server, owner).json<PairStart>("POST", pairStartPath, { body: {} });
    const crossed = await confirmPairing(server, { ...proof, code: spare.code });
    expect(crossed.status).toBe(400);
    expect(await crossed.json()).toEqual({ error: "invalid_challenge" });

    const badSignature = await confirmPairing(server, {
      ...proof,
      signature: await device.sign("wrong payload"),
    });
    expect(badSignature.status).toBe(400);
    expect(await badSignature.json()).toEqual({ error: "invalid_signature" });
    await rejectFailedDeviceInsert(server, proof);

    const responses = await Promise.all([
      confirmPairing(server, proof),
      confirmPairing(server, proof),
    ]);
    expect(responses.map((response) => response.status).sort()).toEqual([200, 400]);
    const success = responses.find((response) => response.ok);
    const failure = responses.find((response) => !response.ok);
    expect(await failure?.json()).toEqual({ error: "invalid_code" });
    await verifyPairedSession(server, (await success?.json()) as Paired, owner);
    await verifyPairExpiry(server, device, spare.code);
  } finally {
    await fixture.stop();
  }
});

test("C3-mobile: public pairing endpoints share the auth attempt limit [slice:mobile] [focus:pair]", async () => {
  const fixture = lazyBoot({});
  try {
    const client = api(await fixture.get());
    const body = { code: "unused-test-code", deviceName: "Pixel Test", platform: "android" };
    for (let attempt = 0; attempt < 10; attempt += 1) {
      const response = await client.call("POST", pairOptionsPath, { body });
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ error: "invalid_code" });
    }
    const limited = await client.call("POST", pairVerifyPath, {
      body: { ...body, challengeId: "test", publicKeySpki: "test", signature: "test" },
    });
    expect(limited.status).toBe(429);
    expect(limited.headers.get("retry-after")).toMatch(/^[1-9]\d*$/);
    expect(await limited.json()).toEqual({ error: "too many attempts" });
  } finally {
    await fixture.stop();
  }
});
