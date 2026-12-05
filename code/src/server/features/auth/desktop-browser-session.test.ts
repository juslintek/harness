import { expect, test } from "bun:test";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { createApp } from "../../http";
import { createSoftAuthenticator } from "../../test-support/soft-authenticator";
import { finishRegistration, registrationOptions } from "./api";
import { createInput, ORIGIN, VERIFIER } from "./desktop-test-kit";
import { createSession, sessionFromToken } from "./sessions";
import { createUser } from "./users";

const desktopPath = "/api/auth/desktop";

function fixture() {
  const db = openDb(":memory:");
  migrate(db, migrations);
  const app = createApp({
    db,
    home: "/unused",
    port: 4173,
    rp: { id: "localhost", name: "Harness", origin: ORIGIN },
    instanceId: "desktop-browser-session-test",
    version: "test",
    runDeps: { home: "/unused", port: 4173, resolveSpec: () => null },
  });
  const alice = createUser(db, {
    email: "alice@example.test",
    name: "Alice",
    instanceAdmin: false,
  });
  const bob = createUser(db, {
    email: "bob@example.test",
    name: "Bob",
    instanceAdmin: false,
  });
  const aliceSession = createSession(db, alice, "email", "Alice browser");
  const bobSession = createSession(db, bob, "email", "Bob browser");
  const headers = (session?: typeof aliceSession, extra: Record<string, string> = {}) => ({
    host: new URL(ORIGIN).host,
    ...(session ? { cookie: `harness_session=${session.token}` } : {}),
    ...extra,
  });
  return { app, db, aliceSession, bobSession, headers, alice, bob };
}

async function createLoginRequest(x: ReturnType<typeof fixture>) {
  const response = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(undefined, { origin: ORIGIN, "content-type": "application/json" }),
    body: JSON.stringify(createInput()),
  });
  expect(response.status).toBe(201);
  return (await response.json()) as { requestId: string };
}

async function createBobStepUpRequest(x: ReturnType<typeof fixture>) {
  const native = createSession(x.db, x.bob, "passkey", "Bob native");
  const response = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(native, { origin: ORIGIN, "content-type": "application/json" }),
    body: JSON.stringify(createInput({ purpose: "step_up" })),
  });
  expect(response.status).toBe(201);
  return (await response.json()) as { requestId: string };
}

async function registerBobPasskey(x: ReturnType<typeof fixture>) {
  const rp = { id: "localhost", name: "Harness", origin: ORIGIN };
  const device = createSoftAuthenticator(rp);
  const options = await registrationOptions(x.db, rp, x.bob);
  const response = await device.create(options);
  const registered = await finishRegistration(
    x.db,
    rp,
    x.bob,
    options.challengeId,
    response,
    "desktop test key",
  );
  expect(registered.ok).toBe(true);
}

async function redeemBobConsent(x: ReturnType<typeof fixture>, redirect: URL) {
  const redeemed = await x.app.request(`${desktopPath}/redeem`, {
    method: "POST",
    headers: x.headers(undefined, { origin: ORIGIN, "content-type": "application/json" }),
    body: JSON.stringify({
      code: redirect.searchParams.get("code"),
      codeVerifier: VERIFIER,
      state: redirect.searchParams.get("state"),
      callbackUri: "http://127.0.0.1:49152/desktop/callback",
    }),
  });
  expect(redeemed.status).toBe(200);
  const token = /harness_session=([^;]+)/.exec(redeemed.headers.get("set-cookie") ?? "")?.[1];
  expect(token).toBeTruthy();
  expect(token ? sessionFromToken(x.db, token)?.userId : null).toBe(x.bob);
}

async function assertMismatchedOptionsDoesNotBind(
  x: ReturnType<typeof fixture>,
  headers: Record<string, string>,
) {
  await registerBobPasskey(x);
  const request = await createBobStepUpRequest(x);
  const options = await x.app.request(
    `${desktopPath}/requests/${request.requestId}/passkey-options`,
    {
      method: "POST",
      headers,
      body: "{}",
    },
  );
  expect(options.status).toBe(403);
  expect(
    x.db
      .query<{ status: string; browser_session_id: string | null }, [string]>(
        "SELECT status, browser_session_id FROM desktop_authorizations WHERE id = ?",
      )
      .get(request.requestId),
  ).toEqual({ status: "pending", browser_session_id: null });
  expect(
    x.db.query<{ count: number }, []>("SELECT count(*) AS count FROM challenges").get()?.count,
  ).toBe(0);
  return request;
}

async function assertMatchingOptionsBind(x: ReturnType<typeof fixture>, requestId: string) {
  const response = await x.app.request(`${desktopPath}/requests/${requestId}/passkey-options`, {
    method: "POST",
    headers: {
      ...x.headers(x.bobSession, {
        origin: ORIGIN,
        "content-type": "application/json",
        accept: "application/json",
      }),
      "x-harness-browser-session": x.bobSession.id,
    },
    body: "{}",
  });
  expect(response.status).toBe(200);
  const options = (await response.json()) as { challengeId: string };
  expect(
    x.db
      .query<
        { status: string; browser_session_id: string | null; challenge_id: string | null },
        [string]
      >("SELECT status, browser_session_id, challenge_id FROM desktop_authorizations WHERE id = ?")
      .get(requestId),
  ).toEqual({
    status: "pending",
    browser_session_id: x.bobSession.id,
    challenge_id: options.challengeId,
  });
  expect(
    x.db.query<{ count: number }, []>("SELECT count(*) AS count FROM challenges").get()?.count,
  ).toBe(1);
}

test("JSON consent requires the browser session that was displayed", async () => {
  const x = fixture();
  const request = await createLoginRequest(x);
  const sessionCount = x.db
    .query<{ count: number }, []>("SELECT count(*) AS count FROM sessions")
    .get();
  const consentHeaders = x.headers(x.bobSession, {
    origin: ORIGIN,
    "content-type": "application/json",
    accept: "application/json",
  });

  const missing = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: consentHeaders,
    body: "{}",
  });
  expect(missing.status).toBe(403);
  expect(await missing.json()).toEqual({ error: "forbidden" });

  const switched = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: { ...consentHeaders, "x-harness-browser-session": x.aliceSession.id },
    body: "{}",
  });
  expect(switched.status).toBe(403);
  expect(await switched.json()).toEqual({ error: "forbidden" });
  expect(switched.headers.get("cache-control")).toBe("no-store");
  expect(switched.headers.get("referrer-policy")).toBe("no-referrer");
  expect(
    x.db
      .query<{ status: string; code_hash: string | null }, [string]>(
        "SELECT status, code_hash FROM desktop_authorizations WHERE id = ?",
      )
      .get(request.requestId),
  ).toEqual({ status: "pending", code_hash: null });
  expect(x.db.query<{ count: number }, []>("SELECT count(*) AS count FROM sessions").get()).toEqual(
    sessionCount,
  );

  const approved = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: { ...consentHeaders, "x-harness-browser-session": x.bobSession.id },
    body: "{}",
  });
  expect(approved.status).toBe(200);
  const redirect = new URL(((await approved.json()) as { redirect: string }).redirect);
  await redeemBobConsent(x, redirect);
});

test("a mismatched browser session cannot deny, request options, or act with another Accept", async () => {
  const x = fixture();
  const deniedRequest = await createLoginRequest(x);
  const actionHeaders = x.headers(x.bobSession, {
    origin: ORIGIN,
    "content-type": "application/json",
    accept: "application/json",
    "x-harness-browser-session": x.aliceSession.id,
  });

  const denied = await x.app.request(`${desktopPath}/requests/${deniedRequest.requestId}/deny`, {
    method: "POST",
    headers: actionHeaders,
    body: "{}",
  });
  expect(denied.status).toBe(403);
  expect(
    x.db
      .query<{ status: string }, [string]>("SELECT status FROM desktop_authorizations WHERE id = ?")
      .get(deniedRequest.requestId)?.status,
  ).toBe("pending");

  const stepUpRequest = await assertMismatchedOptionsDoesNotBind(x, actionHeaders);
  await assertMatchingOptionsBind(x, stepUpRequest.requestId);

  const otherAccept = await x.app.request(
    `${desktopPath}/requests/${deniedRequest.requestId}/approve`,
    {
      method: "POST",
      headers: { ...actionHeaders, accept: "text/html" },
      body: "{}",
    },
  );
  expect(otherAccept.status).toBe(403);
  expect(
    x.db
      .query<{ status: string }, [string]>("SELECT status FROM desktop_authorizations WHERE id = ?")
      .get(deniedRequest.requestId)?.status,
  ).toBe("pending");

  const legacyRequest = await createLoginRequest(x);
  const legacy = await x.app.request(`${desktopPath}/requests/${legacyRequest.requestId}/approve`, {
    method: "POST",
    headers: x.headers(x.bobSession, { origin: ORIGIN, "content-type": "application/json" }),
    body: "{}",
  });
  expect(legacy.status).toBe(302);
});
