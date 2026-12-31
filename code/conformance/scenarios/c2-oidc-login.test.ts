import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { generateKeyPairSync, type KeyObject, randomUUID, sign } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import type { DesktopAuthorizationCreated, DesktopCreateBody } from "../../src/shared/desktop-auth";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const providerId = "conformance-oidc";
const clientId = "conformance-client";
const clientSecret = "synthetic-conformance-secret";
const email = "oidc-user@example.test";
const subject = "conformance-subject";
const oidcPath = "/api/auth/oidc";
const s256 = (value: string): string =>
  new Bun.CryptoHasher("sha256").update(value).digest("base64url");
const b64Json = (value: object): string => Buffer.from(JSON.stringify(value)).toString("base64url");

type Issued = { challenge: string; nonce: string; redirectUri: string };
type Issuer = { issuer: string; alg: "ES256" | "RS256"; claims: Record<string, unknown> };

function authorize(request: Request, issued: Map<string, Issued>) {
  const query = new URL(request.url).searchParams;
  const challenge = query.get("code_challenge");
  const nonce = query.get("nonce");
  const redirectUri = query.get("redirect_uri");
  const state = query.get("state");
  if (!challenge || !nonce || !redirectUri || !state) return new Response(null, { status: 400 });
  const code = randomUUID();
  issued.set(code, { challenge, nonce, redirectUri });
  const callback = new URL(redirectUri);
  callback.searchParams.set("state", state);
  callback.searchParams.set("code", code);
  return Response.redirect(callback, 302);
}

async function tokenGrant(
  request: Request,
  issued: Map<string, Issued>,
  requests: URLSearchParams[],
) {
  const form = new URLSearchParams(await request.text());
  requests.push(form);
  const code = form.get("code") ?? "";
  const grant = issued.get(code);
  issued.delete(code);
  if (
    !grant ||
    form.get("grant_type") !== "authorization_code" ||
    form.get("redirect_uri") !== grant.redirectUri ||
    form.get("client_id") !== clientId ||
    form.get("client_secret") !== clientSecret ||
    s256(form.get("code_verifier") ?? "") !== grant.challenge
  )
    return null;
  return grant;
}

function idToken(fixture: Issuer, nonce: string, es: KeyObject, rs: KeyObject) {
  const alg = fixture.alg;
  const header = b64Json({ alg, kid: alg === "ES256" ? "ec" : "rsa" });
  const body = b64Json({
    iss: fixture.issuer,
    aud: clientId,
    exp: Math.floor(Date.now() / 1000) + 60,
    nonce,
    sub: subject,
    email,
    email_verified: true,
    ...fixture.claims,
  });
  const input = `${header}.${body}`;
  const key = alg === "ES256" ? { key: es, dsaEncoding: "ieee-p1363" as const } : rs;
  const signature = sign("sha256", Buffer.from(input), key).toString("base64url");
  return `${input}.${signature}`;
}

function loopbackProvider() {
  const es = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const rs = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const jwks = {
    keys: [
      { ...es.publicKey.export({ format: "jwk" }), kid: "ec", alg: "ES256", use: "sig" },
      { ...rs.publicKey.export({ format: "jwk" }), kid: "rsa", alg: "RS256", use: "sig" },
    ],
  };
  const issued = new Map<string, Issued>();
  const requests: URLSearchParams[] = [];
  const fixture: Issuer & { discoveryDelay: number; discoveries: number } = {
    issuer: "",
    alg: "ES256",
    claims: {},
    discoveryDelay: 0,
    discoveries: 0,
  };
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    routes: {
      "/.well-known/openid-configuration": async () => {
        fixture.discoveries += 1;
        if (fixture.discoveryDelay > 0) await Bun.sleep(fixture.discoveryDelay);
        return Response.json({
          issuer: fixture.issuer,
          authorization_endpoint: `${fixture.issuer}/authorize`,
          token_endpoint: `${fixture.issuer}/token`,
          jwks_uri: `${fixture.issuer}/jwks`,
        });
      },
      "/jwks": () => Response.json(jwks),
      "/authorize": (request) => authorize(request, issued),
      "/token": {
        POST: async (request) => {
          const grant = await tokenGrant(request, issued, requests);
          if (!grant) return Response.json({ error: "invalid_grant" }, { status: 400 });
          return Response.json({
            id_token: idToken(fixture, grant.nonce, es.privateKey, rs.privateKey),
            token_type: "Bearer",
          });
        },
      },
    },
  });
  fixture.issuer = `http://127.0.0.1:${server.port}`;
  return Object.assign(fixture, { requests, stop: () => server.stop(true) });
}

function seedProvider(db: Database, issuer: string) {
  db.run(
    "INSERT INTO oidc_providers (id, name, issuer, client_id, enabled, created_at) VALUES (?, 'Loopback', ?, ?, 1, ?)",
    [providerId, issuer, clientId, Date.now()],
  );
}

async function checkLimit(server: Booted, fixture: ReturnType<typeof loopbackProvider>) {
  const discoveries = fixture.discoveries;
  const refused = await api(server).call("GET", `${oidcPath}/${providerId}/start`);
  expect(refused.status).toBe(429);
  expect(Number(refused.headers.get("retry-after"))).toBeGreaterThan(0);
  expect(fixture.discoveries).toBe(discoveries);
}

function cookieOf(res: Response, name: string) {
  return res.headers.getSetCookie().find((cookie) => cookie.startsWith(`${name}=`));
}

async function begin(server: Booted, issuer: string, desktopRequestId?: string) {
  const anon = api(server);
  const suffix = desktopRequestId ? `?desktopRequestId=${desktopRequestId}` : "";
  const start = await anon.call("GET", `${oidcPath}/${providerId}/start${suffix}`, {
    headers: { origin: null },
  });
  expect(start.status).toBe(302);
  expect(start.headers.get("cache-control")).toBe("no-store");
  const stateCookie = cookieOf(start, "harness_oidc");
  expect(stateCookie).toContain("HttpOnly");
  expect(stateCookie).toContain("SameSite=Lax");
  expect(stateCookie).toContain(`Path=${oidcPath}`);
  const cookie = stateCookie?.split(";")[0] ?? "";
  const authorize = new URL(start.headers.get("location") ?? "");
  expect(authorize.origin).toBe(issuer);
  expect(authorize.pathname).toBe("/authorize");
  expect(authorize.searchParams.get("client_id")).toBe(clientId);
  expect(authorize.searchParams.get("response_type")).toBe("code");
  expect(authorize.searchParams.get("scope")).toBe("openid email");
  expect(authorize.searchParams.get("code_challenge_method")).toBe("S256");
  expect(authorize.searchParams.get("code_challenge")).toMatch(/^[\w-]{43}$/);
  expect(authorize.searchParams.get("nonce")).toMatch(/^[\w-]{43}$/);
  expect(authorize.searchParams.get("redirect_uri")).toBe(`${server.origin}${oidcPath}/callback`);
  expect(cookie).toBe(`harness_oidc=${authorize.searchParams.get("state")}`);
  const authorized = await fetch(authorize, { redirect: "manual" });
  expect(authorized.status).toBe(302);
  const callback = new URL(authorized.headers.get("location") ?? "");
  expect(callback.origin).toBe(server.origin);
  expect(callback.pathname).toBe(`${oidcPath}/callback`);
  return {
    callback: `${callback.pathname}${callback.search}`,
    cookie,
    challenge: authorize.searchParams.get("code_challenge") ?? "",
  };
}

async function expectRefused(response: Response) {
  expect(response.status).toBe(401);
  expect(await response.json()).toEqual({ error: "unauthorized" });
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(cookieOf(response, "harness_session")).toBeUndefined();
}

async function expectSession(server: Booted, response: Response, userId: string, location: string) {
  expect(response.status).toBe(302);
  expect(response.headers.get("location")).toBe(location);
  expect(cookieOf(response, "harness_oidc")).toContain("Max-Age=0");
  const cookie = cookieOf(response, "harness_session")?.split(";")[0] ?? "";
  expect(cookie).toMatch(/^harness_session=.+$/);
  expect(await api(server, { cookie }).json("GET", "/api/auth/me")).toMatchObject({
    user: { id: userId, email },
    session: { method: "email", stepUpFresh: false },
  });
}

async function createDesktopRequest(server: Booted) {
  const body: DesktopCreateBody = {
    purpose: "login",
    codeChallengeMethod: "S256",
    codeChallenge: s256("v".repeat(43)),
    state: `${"s".repeat(42)}A`,
    callbackUri: "http://127.0.0.1:49152/desktop/callback",
  };
  const { requestId } = await api(server).json<DesktopAuthorizationCreated>(
    "POST",
    "/api/auth/desktop/requests",
    { body },
  );
  return requestId;
}

test("C2-oidc-login: verified browser and desktop sessions, one-use state, and identity pins [phase:2] [slice:auth]", async () => {
  const fixture = loopbackProvider();
  let server: Booted | undefined;
  let admin!: SeededSession;
  const userId = Bun.randomUUIDv7();
  try {
    server = await boot({
      seed(db) {
        admin = seedSession(db, { admin: true, stepUp: true });
        db.run("INSERT INTO users (id, email, name, created_at) VALUES (?, ?, 'OIDC User', ?)", [
          userId,
          email,
          Date.now(),
        ]);
        seedProvider(db, fixture.issuer);
      },
    });
    writeFileSync(
      join(server.home, "secrets.json"),
      JSON.stringify({ [`oidc.${providerId}`]: clientSecret }),
      { mode: 0o600 },
    );
    const anon = api(server);
    const finish = (attempt: Awaited<ReturnType<typeof begin>>) =>
      anon.call("GET", attempt.callback, { headers: { cookie: attempt.cookie, origin: null } });
    const browser = await begin(server, fixture.issuer);
    await expectRefused(await anon.call("GET", browser.callback, { headers: { origin: null } }));
    expect(fixture.requests).toHaveLength(0);
    await expectSession(server, await finish(browser), userId, "/");
    expect(fixture.requests).toHaveLength(1);
    expect(s256(fixture.requests[0]?.get("code_verifier") ?? "")).toBe(browser.challenge);
    await expectRefused(await finish(browser));
    expect(fixture.requests).toHaveLength(1);

    const requestId = await createDesktopRequest(server);
    fixture.alg = "RS256";
    const desktop = await begin(server, fixture.issuer, requestId);
    await expectSession(server, await finish(desktop), userId, `/#/desktop/authorize/${requestId}`);
    expect(fixture.requests).toHaveLength(2);

    fixture.claims = { nonce: "incorrect-nonce" };
    await expectRefused(await finish(await begin(server, fixture.issuer)));
    fixture.claims = { sub: "another-subject" };
    await expectRefused(await finish(await begin(server, fixture.issuer)));
    expect(fixture.requests).toHaveLength(4);
    const pins = await api(server, admin).json("GET", `${oidcPath}/users/${userId}/identity`);
    expect(pins).toEqual([
      { userId, issuer: fixture.issuer, sub: subject, createdAt: expect.any(Number) },
    ]);
    await checkLimit(server, fixture);
  } finally {
    fixture.stop();
    await server?.stop();
  }
});

test("C2-oidc-discovery-timeout: a slow issuer returns provider unavailable [phase:2] [slice:auth]", async () => {
  const fixture = loopbackProvider();
  fixture.discoveryDelay = 9000;
  let server: Booted | undefined;
  try {
    server = await boot({ seed: (db) => seedProvider(db, fixture.issuer) });
    const started = performance.now();
    const response = await api(server).call("GET", `${oidcPath}/${providerId}/start`);
    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "provider unavailable" });
    expect(cookieOf(response, "harness_oidc")).toBeUndefined();
    expect(fixture.discoveries).toBe(1);
    expect(performance.now() - started).toBeLessThan(8000);
  } finally {
    fixture.stop();
    await server?.stop();
  }
}, 15_000);
