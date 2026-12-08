import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { generateKeyPairSync, sign } from "node:crypto";
import { bootApi } from "../../test-support/api-kit";
import { createUser } from "./api";
import { clearCloudflareJwksCache } from "./cloudflare-access";

const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwk = { ...publicKey.export({ format: "jwk" }), kid: "cf-test-1", use: "sig", alg: "RS256" };

let jwksServer: ReturnType<typeof Bun.serve>;
let cfDomain = "";
const AUD = "cf-aud-harness-test";

function signCfJwt(overrides: Record<string, unknown> = {}): string {
  const now = Math.floor(Date.now() / 1000);
  const head = Buffer.from(JSON.stringify({ alg: "RS256", kid: "cf-test-1" })).toString(
    "base64url",
  );
  const body = Buffer.from(
    JSON.stringify({
      iss: `http://${cfDomain}`,
      aud: [AUD],
      exp: now + 300,
      nbf: now - 10,
      sub: "cf-sub-1",
      email: "cfuser@example.com",
      ...overrides,
    }),
  ).toString("base64url");
  const sig = sign("sha256", Buffer.from(`${head}.${body}`), privateKey).toString("base64url");
  return `${head}.${body}.${sig}`;
}

beforeAll(() => {
  process.env.HARNESS_TEST = "1";
  jwksServer = Bun.serve({
    port: 0,
    fetch(req) {
      if (new URL(req.url).pathname === "/cdn-cgi/access/certs") {
        return Response.json({ keys: [jwk] });
      }
      return new Response("not found", { status: 404 });
    },
  });
  cfDomain = `127.0.0.1:${jwksServer.port}`;
});

afterAll(() => {
  jwksServer.stop(true);
});

beforeEach(() => {
  clearCloudflareJwksCache();
});

async function setupCfKit() {
  const kit = bootApi();
  const admin = await kit.user({ admin: true, stepUp: true });
  createUser(kit.db, { email: "cfuser@example.com", name: "CF User", instanceAdmin: false });
  const putRes = await kit.call(admin, "PUT", "/api/auth/cloudflare/config", {
    enabled: true,
    name: "Corp CF",
    teamDomain: `http://${cfDomain}`,
    aud: AUD,
  });
  expect(putRes.status).toBe(200);
  return { kit, admin };
}

test("cloudflare config routes require instance admin and step-up", async () => {
  const kit = bootApi();
  const nonAdmin = await kit.user({ admin: false, stepUp: true });
  const adminNoStep = await kit.user({ admin: true, stepUp: false });
  expect((await kit.call(nonAdmin, "GET", "/api/auth/cloudflare/config")).status).toBe(403);
  expect((await kit.call(adminNoStep, "GET", "/api/auth/cloudflare/config")).status).toBe(403);

  const admin = await kit.user({ admin: true, stepUp: true });
  expect(
    (
      await kit.call(admin, "PUT", "/api/auth/cloudflare/config", {
        enabled: true,
        name: "CF",
        teamDomain: "evil.example.com",
        aud: AUD,
      })
    ).status,
  ).toBe(400);

  const statusBefore = (await (
    await kit.app.request("/api/auth/cloudflare/status", { headers: { host: "localhost:4100" } })
  ).json()) as { enabled: boolean; aud?: unknown };
  expect(statusBefore.enabled).toBe(false);
  expect(statusBefore.aud).toBeUndefined();
});

test("cloudflare JWT login opens non-step-up session, pins sub, and refuses invalid assertions", async () => {
  const { kit } = await setupCfKit();
  const validJwt = signCfJwt();

  const okRes = await kit.app.request("/api/auth/cloudflare/login", {
    method: "POST",
    headers: {
      host: "localhost:4100",
      origin: "http://localhost:4100",
      "cf-access-jwt-assertion": validJwt,
    },
  });
  expect(okRes.status).toBe(200);
  const cookie = okRes.headers.get("set-cookie")?.split(";")[0] ?? "";
  expect(cookie).toContain("harness_session=");
  const me = (await (
    await kit.app.request("/api/auth/me", { headers: { host: "localhost:4100", cookie } })
  ).json()) as { user: { email: string }; session: { stepUpFresh: boolean } };
  expect(me.user.email).toBe("cfuser@example.com");
  expect(me.session.stepUpFresh).toBe(false);

  // Pin mismatch refused even with same email
  const swappedSub = await kit.app.request("/api/auth/cloudflare/login", {
    method: "POST",
    headers: {
      host: "localhost:4100",
      origin: "http://localhost:4100",
      "cf-access-jwt-assertion": signCfJwt({ sub: "cf-sub-other" }),
    },
  });
  expect(swappedSub.status).toBe(401);

  // Wrong aud, expired, unknown email refused
  for (const bad of [
    signCfJwt({ aud: ["other-aud"] }),
    signCfJwt({ exp: Math.floor(Date.now() / 1000) - 600 }),
    signCfJwt({ email: "stranger@example.com", sub: "cf-stranger" }),
  ]) {
    const res = await kit.app.request("/api/auth/cloudflare/login", {
      method: "POST",
      headers: {
        host: "localhost:4100",
        origin: "http://localhost:4100",
        "cf-access-jwt-assertion": bad,
      },
    });
    expect(res.status).toBe(401);
  }
});

test("mobile cloudflare exchange issues hmob token bound to hardware P-256 key", async () => {
  const { kit } = await setupCfKit();
  const kp = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, [
    "sign",
    "verify",
  ]);
  const spki = Buffer.from(await crypto.subtle.exportKey("spki", kp.publicKey)).toString(
    "base64url",
  );

  const optRes = await kit.app.request("/api/auth/mobile/cloudflare/options", {
    method: "POST",
    headers: {
      host: "localhost:4100",
      "x-harness-mobile": "1",
      "content-type": "application/json",
      "cf-access-jwt-assertion": signCfJwt(),
    },
    body: JSON.stringify({ deviceName: "Test Phone" }),
  });
  expect(optRes.status).toBe(200);
  const opt = (await optRes.json()) as { challengeId: string; nonce: string; rpOrigin: string };

  const payload = `harness-mobile-pair-v1|${opt.rpOrigin}|${opt.challengeId}|${opt.nonce}`;
  const sig = Buffer.from(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      kp.privateKey,
      new TextEncoder().encode(payload),
    ),
  ).toString("base64url");

  const verRes = await kit.app.request("/api/auth/mobile/cloudflare/verify", {
    method: "POST",
    headers: {
      host: "localhost:4100",
      "x-harness-mobile": "1",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      challengeId: opt.challengeId,
      deviceName: "Test Phone",
      platform: "ios",
      publicKeySpki: spki,
      signature: sig,
    }),
  });
  expect(verRes.status).toBe(200);
  const ver = (await verRes.json()) as { token: string; user: { email: string } };
  expect(ver.token.startsWith("hmob_")).toBe(true);
  expect(ver.user.email).toBe("cfuser@example.com");
});
