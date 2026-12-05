import { afterEach, expect, setSystemTime, test } from "bun:test";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { createApp } from "../../http";
import { createSoftAuthenticator } from "../../test-support/soft-authenticator";
import { createSession, sessionFromToken } from "./api";
import { createInput, ORIGIN, stateValue, VERIFIER } from "./desktop-test-kit";
import { createUser } from "./users";

const rp = { id: "localhost", name: "Harness", origin: ORIGIN };
const desktopPath = "/api/auth/desktop";

function fixture() {
  const db = openDb(":memory:");
  migrate(db, migrations);
  const port = 4173;
  const origin = `http://localhost:${port}`;
  const app = createApp({
    db,
    home: "/unused",
    port,
    rp: { ...rp, origin },
    instanceId: "desktop-auth-test",
    version: "test",
    runDeps: { home: "/unused", port, resolveSpec: () => null },
  });
  const userId = createUser(db, {
    email: "desktop@example.test",
    name: "Desktop",
    instanceAdmin: false,
  });
  const target = createSession(db, userId, "passkey", "Native");
  const browser = createSession(db, userId, "passkey", "Browser");
  const device = createSoftAuthenticator({ id: rp.id, origin });
  const headers = (token?: string, extra: Record<string, string> = {}) => ({
    host: new URL(origin).host,
    ...(token ? { cookie: `harness_session=${token}` } : {}),
    ...extra,
  });
  return { app, db, device, headers, origin, target, browser, userId };
}

async function loginCode(x: ReturnType<typeof fixture>) {
  const browser = createSession(x.db, x.userId, "email", "Browser");
  const created = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(createInput({ state: stateValue("c") })),
  });
  const request = (await created.json()) as { requestId: string };
  const approved = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: x.headers(browser.token, { origin: x.origin, "content-type": "application/json" }),
    body: "{}",
  });
  return { approved, browser, request };
}

afterEach(() => setSystemTime());

test("desktop POSTs require the configured Origin, reject bearer auth, and reject unknown body fields", async () => {
  const x = fixture();
  const body = JSON.stringify(createInput());
  const missingOrigin = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: { ...x.headers(), "content-type": "application/json" },
    body,
  });
  expect(missingOrigin.status).toBe(403);
  expect(missingOrigin.headers.get("referrer-policy")).toBe("no-referrer");

  const bearer = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(undefined, {
      origin: x.origin,
      authorization: `Bearer hmob_${"a".repeat(40)}`,
      "content-type": "application/json",
    }),
    body,
  });
  expect(bearer.status).toBe(403);

  const extra = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify({ ...createInput(), verifiedAt: Date.now() }),
  });
  expect(extra.status).toBe(400);
  expect(await extra.json()).toEqual({ error: "invalid_body" });
});

test("login description stays public while approval needs explicit browser consent", async () => {
  const x = fixture();
  const browser = createSession(x.db, x.userId, "email", "Browser");
  const created = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(createInput({ state: stateValue("d") })),
  });
  expect(created.status).toBe(201);
  const request = (await created.json()) as { requestId: string; authorizationUrl: string };
  expect(request.authorizationUrl).toBe(`${x.origin}/#/desktop/authorize/${request.requestId}`);
  const descriptionResponse = await x.app.request(`${desktopPath}/requests/${request.requestId}`, {
    headers: x.headers(),
  });
  expect(descriptionResponse.status).toBe(200);
  const description = (await descriptionResponse.json()) as Record<string, unknown>;
  expect(Object.keys(description).sort()).toEqual(["expiresAt", "purpose"]);
  expect(description.purpose).toBe("login");

  const cookieCreate = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(x.target.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(createInput({ state: stateValue("e") })),
  });
  expect(cookieCreate.status).toBe(403);
  expect(cookieCreate.headers.get("set-cookie")).toBeNull();

  const approved = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: x.headers(browser.token, { origin: x.origin, "content-type": "application/json" }),
    body: "{}",
  });
  expect(approved.status).toBe(302);
  const returnUrl = new URL(approved.headers.get("location") ?? "");
  expect([...returnUrl.searchParams.keys()].sort()).toEqual(["code", "state"]);
  const decidedDescription = await x.app.request(`${desktopPath}/requests/${request.requestId}`, {
    headers: x.headers(),
  });
  expect(decidedDescription.status).toBe(404);
  expect(await decidedDescription.json()).toEqual({ error: "not_found" });
});

test("login redeem keeps wrong proofs uniform and creates a fresh session once", async () => {
  const x = fixture();
  const { approved } = await loginCode(x);
  const returnUrl = new URL(approved.headers.get("location") ?? "");
  const payload = {
    code: returnUrl.searchParams.get("code"),
    codeVerifier: VERIFIER,
    state: returnUrl.searchParams.get("state"),
    callbackUri: "http://127.0.0.1:49152/desktop/callback",
  };
  for (const wrongProof of [
    { ...payload, code: stateValue("f") },
    { ...payload, state: stateValue("g") },
    { ...payload, codeVerifier: `${VERIFIER}x` },
    { ...payload, callbackUri: "http://127.0.0.1:49153/desktop/callback" },
  ]) {
    const invalid = await x.app.request(`${desktopPath}/redeem`, {
      method: "POST",
      headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
      body: JSON.stringify(wrongProof),
    });
    expect(invalid.status).toBe(400);
    expect(await invalid.json()).toEqual({ error: "invalid_grant" });
    expect(invalid.headers.get("cache-control")).toBe("no-store");
    expect(invalid.headers.get("referrer-policy")).toBe("no-referrer");
  }
  const existingCookie = await x.app.request(`${desktopPath}/redeem`, {
    method: "POST",
    headers: x.headers(x.target.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(payload),
  });
  expect(existingCookie.status).toBe(400);
  expect(await existingCookie.json()).toEqual({ error: "invalid_grant" });
  expect(existingCookie.headers.get("set-cookie")).toBeNull();

  const redeemed = await x.app.request(`${desktopPath}/redeem`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(payload),
  });
  expect(redeemed.status).toBe(200);
  const setCookie = redeemed.headers.get("set-cookie") ?? "";
  const token = /harness_session=([^;]+)/.exec(setCookie)?.[1];
  expect(token).toBeTruthy();
  const session = token ? sessionFromToken(x.db, token) : null;
  expect(session?.method).toBe("email");
  expect(session?.stepUpAt).toBeNull();
  expect(redeemed.headers.get("cache-control")).toBe("no-store");
  expect(redeemed.headers.get("referrer-policy")).toBe("no-referrer");

  const replay = await x.app.request(`${desktopPath}/redeem`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(payload),
  });
  expect(replay.status).toBe(400);
  expect(await replay.json()).toEqual({ error: "invalid_grant" });
});

test("expired login grants have the same invalid grant response", async () => {
  const x = fixture();
  const { approved } = await loginCode(x);
  const returnUrl = new URL(approved.headers.get("location") ?? "");
  setSystemTime(new Date(Date.now() + 61_000));
  const expired = await x.app.request(`${desktopPath}/redeem`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify({
      code: returnUrl.searchParams.get("code"),
      codeVerifier: VERIFIER,
      state: returnUrl.searchParams.get("state"),
      callbackUri: "http://127.0.0.1:49152/desktop/callback",
    }),
  });
  expect(expired.status).toBe(400);
  expect(await expired.json()).toEqual({ error: "invalid_grant" });
  expect(expired.headers.get("cache-control")).toBe("no-store");
});

test("description and callback errors stay private and do not expose approval status", async () => {
  const x = fixture();
  const invalidCallback = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(createInput({ callbackUri: "http://127.0.0.1:49152/desktop/callback/" })),
  });
  expect(invalidCallback.status).toBe(400);
  expect(await invalidCallback.json()).toEqual({ error: "invalid_body" });

  const created = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(undefined, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(createInput()),
  });
  const request = (await created.json()) as { requestId: string };
  const wrongOrigin = await x.app.request(`${desktopPath}/requests/${request.requestId}`, {
    headers: x.headers(undefined, { origin: "http://localhost:4174" }),
  });
  expect(wrongOrigin.status).toBe(404);
  expect(await wrongOrigin.json()).toEqual({ error: "not_found" });
  const malformed = await x.app.request(`${desktopPath}/requests/not-an-id`, {
    headers: x.headers(),
  });
  expect(malformed.status).toBe(404);
  expect(await malformed.json()).toEqual({ error: "not_found" });
});

test("browser decision routes share one rate-limit bucket", async () => {
  const x = fixture();
  const id = `${"a".repeat(42)}A`;
  for (let attempt = 0; attempt < 10; attempt++) {
    const path = attempt % 2 === 0 ? "passkey-options" : "deny";
    const response = await x.app.request(`${desktopPath}/requests/${id}/${path}`, {
      method: "POST",
      headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
      body: "{}",
    });
    expect(response.status).toBe(404);
  }
  const limited = await x.app.request(`${desktopPath}/requests/${id}/approve`, {
    method: "POST",
    headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
    body: "{}",
  });
  expect(limited.status).toBe(429);
  expect(await limited.json()).toEqual({ error: "rate_limited" });
  expect(limited.headers.get("retry-after")).toBeTruthy();
  expect(limited.headers.get("cache-control")).toBe("no-store");
});
