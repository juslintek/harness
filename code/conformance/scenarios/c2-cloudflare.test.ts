import { afterAll, beforeAll, expect, test } from "bun:test";
import { generateKeyPairSync, sign } from "node:crypto";
import { type Api, api } from "../kit/client";
import { createDevice } from "../kit/device";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

let admin: SeededSession;
let stale: SeededSession;
let member: SeededSession;
const lazy = lazyBoot({
  seed(db) {
    admin = seedSession(db, { admin: true, stepUp: true });
    stale = seedSession(db, { admin: true });
    member = seedSession(db, { stepUp: true });
  },
});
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
      email: `${member.userId}@example.test`,
      ...overrides,
    }),
  ).toString("base64url");
  const sig = sign("sha256", Buffer.from(`${head}.${body}`), privateKey).toString("base64url");
  return `${head}.${body}.${sig}`;
}

beforeAll(() => {
  jwksServer = Bun.serve({
    hostname: "127.0.0.1",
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

afterAll(async () => {
  jwksServer.stop(true);
  await lazy.stop();
});

test("C2-cloudflare [phase:2] [slice:auth] admin config, signed identity and device binding", async () => {
  const server = await lazy.get();
  const client = api(server);
  const owner = api(server, admin);
  const config = "/api/auth/cloudflare/config";
  const status = "/api/auth/cloudflare/status";
  const login = "/api/auth/cloudflare/login";
  expect(await client.json("GET", status)).toEqual({
    enabled: false,
    name: "Cloudflare Access",
    teamDomain: null,
  });
  for (const actor of [member, stale]) {
    expect((await api(server, actor).call("GET", config)).status).toBe(403);
  }
  expect(
    (await owner.call("PUT", config, { body: { teamDomain: "untrusted.test", aud: AUD } })).status,
  ).toBe(400);
  const teamDomain = `http://${cfDomain}`;
  expect((await owner.call("PUT", config, { body: { teamDomain, aud: AUD } })).status).toBe(200);
  expect(await client.json("GET", status)).toEqual({
    enabled: true,
    name: "Cloudflare Access",
    teamDomain,
  });
  const assertion = signCfJwt();
  const headers = { "cf-access-jwt-assertion": assertion };
  const session = await client.call("POST", login, { headers });
  expect(session.status).toBe(200);
  expect(session.headers.get("set-cookie")).toBeTruthy();
  const redirect = await client.call("GET", "/api/auth/cloudflare/start", {
    headers: { cookie: `CF_Authorization=${assertion}` },
  });
  expect(redirect.status).toBe(302);
  expect(redirect.headers.get("location")).toBe("/");
  for (const claims of [{ sub: "changed" }, { aud: "wrong" }, { exp: 1 }]) {
    expect(
      (
        await client.call("POST", login, {
          headers: { "cf-access-jwt-assertion": signCfJwt(claims) },
        })
      ).status,
    ).toBe(401);
  }
  await pairDevice(client, assertion, server.origin);
  expect(await owner.json("DELETE", config)).toEqual({ ok: true });
  expect((await client.call("POST", login, { headers })).status).toBe(401);
});

async function pairDevice(client: Api, assertion: string, origin: string) {
  const mobile = { origin: null, "x-harness-mobile": "1" };
  const opts = await client.call("POST", "/api/auth/mobile/cloudflare/options", {
    headers: mobile,
    body: { assertion },
  });
  expect(opts.status).toBe(200);
  const { challengeId, nonce, rpOrigin } = (await opts.json()) as {
    challengeId: string;
    nonce: string;
    rpOrigin: string;
  };
  expect(rpOrigin).toBe(origin);
  const device = await createDevice();
  const body = {
    challengeId,
    deviceName: "Phone",
    platform: "ios",
    publicKeySpki: device.publicKeySpki,
    signature: await device.sign(`harness-mobile-pair-v1|${rpOrigin}|${challengeId}|${nonce}`),
  };
  const verify = () =>
    client.call("POST", "/api/auth/mobile/cloudflare/verify", { headers: mobile, body });
  const paired = await verify();
  expect(paired.status).toBe(200);
  expect((await paired.json()).user.id).toBe(member.userId);
  expect((await verify()).status).toBe(400);
}
