import { afterEach, expect, setSystemTime, test } from "bun:test";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { createApp } from "../../http";
import { createSoftAuthenticator } from "../../test-support/soft-authenticator";
import { createSession, finishRegistration, registrationOptions } from "./api";
import { createInput, ORIGIN, VERIFIER } from "./desktop-test-kit";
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

async function register(
  db: ReturnType<typeof openDb>,
  device: ReturnType<typeof createSoftAuthenticator>,
  userId: string,
  origin: string,
) {
  const options = await registrationOptions(db, { ...rp, origin }, userId);
  const response = await device.create(options);
  const registered = await finishRegistration(
    db,
    { ...rp, origin },
    userId,
    options.challengeId,
    response,
    "desktop test key",
  );
  expect(registered.ok).toBe(true);
}

async function stepUpProof(x: ReturnType<typeof fixture>, userVerified = true) {
  await register(x.db, x.device, x.userId, x.origin);
  const created = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(x.target.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(createInput({ purpose: "step_up" })),
  });
  const request = (await created.json()) as { requestId: string };
  const optionsResponse = await x.app.request(
    `${desktopPath}/requests/${request.requestId}/passkey-options`,
    {
      method: "POST",
      headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
      body: "{}",
    },
  );
  const options = (await optionsResponse.json()) as Parameters<typeof x.device.get>[0] & {
    challengeId: string;
  };
  return { assertion: await x.device.get(options, { userVerified }), options, request };
}

async function createStepUpRequest(x: ReturnType<typeof fixture>, token: string) {
  const response = await x.app.request(`${desktopPath}/requests`, {
    method: "POST",
    headers: x.headers(token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(createInput({ purpose: "step_up" })),
  });
  return (await response.json()) as { requestId: string };
}

async function decision(
  x: ReturnType<typeof fixture>,
  requestId: string,
  action: "passkey-options" | "deny",
  token: string,
) {
  return x.app.request(`${desktopPath}/requests/${requestId}/${action}`, {
    method: "POST",
    headers: x.headers(token, { origin: x.origin, "content-type": "application/json" }),
    body: "{}",
  });
}

function lastPasskeyUse(x: ReturnType<typeof fixture>): number | null | undefined {
  return x.db
    .query<{ last_used_at: number | null }, [string]>(
      "SELECT last_used_at FROM passkeys WHERE user_id = ?",
    )
    .get(x.userId)?.last_used_at;
}

function sessionRevoked(
  x: ReturnType<typeof fixture>,
  sessionId: string,
): number | null | undefined {
  return x.db
    .query<{ revoked_at: number | null }, [string]>("SELECT revoked_at FROM sessions WHERE id = ?")
    .get(sessionId)?.revoked_at;
}

function sessionFreshness(
  x: ReturnType<typeof fixture>,
  sessionId: string,
): number | null | undefined {
  return x.db
    .query<{ step_up_at: number | null }, [string]>("SELECT step_up_at FROM sessions WHERE id = ?")
    .get(sessionId)?.step_up_at;
}

afterEach(() => setSystemTime());

test("desktop step-up requires user verification", async () => {
  const x = fixture();
  const { assertion, options, request } = await stepUpProof(x, false);
  const weak = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify({ challengeId: options.challengeId, response: assertion }),
  });
  expect(weak.status).toBe(401);
  expect(await weak.json()).toEqual({ error: "step_up_failed" });
  expect(weak.headers.get("cache-control")).toBe("no-store");
});

test("desktop step-up upgrades only its native session on redeem", async () => {
  const x = fixture();
  const { assertion, options, request } = await stepUpProof(x);
  const approved = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify({ challengeId: options.challengeId, response: assertion }),
  });
  expect(approved.status).toBe(302);
  const returnUrl = new URL(approved.headers.get("location") ?? "");
  const code = returnUrl.searchParams.get("code");
  expect(returnUrl.origin).toBe("http://127.0.0.1:49152");
  expect(code).toBeTruthy();

  const body = {
    code,
    codeVerifier: VERIFIER,
    state: returnUrl.searchParams.get("state"),
    callbackUri: "http://127.0.0.1:49152/desktop/callback",
  };
  const otherNative = createSession(x.db, x.userId, "passkey", "Other native");
  const wrongCookie = await x.app.request(`${desktopPath}/redeem`, {
    method: "POST",
    headers: x.headers(otherNative.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(body),
  });
  expect(wrongCookie.status).toBe(400);
  expect(await wrongCookie.json()).toEqual({ error: "invalid_grant" });
  expect(wrongCookie.headers.get("set-cookie")).toBeNull();

  const redeem = await x.app.request(`${desktopPath}/redeem`, {
    method: "POST",
    headers: x.headers(x.target.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify(body),
  });
  expect(redeem.status).toBe(200);
  expect(redeem.headers.get("set-cookie")).toBeNull();
  const sessions = x.db
    .query<{ id: string; step_up_at: number | null }, [string, string]>(
      "SELECT id, step_up_at FROM sessions WHERE id IN (?, ?)",
    )
    .all(x.target.id, x.browser.id);
  expect(sessions.find((session) => session.id === x.target.id)?.step_up_at).not.toBeNull();
  expect(sessions.find((session) => session.id === x.browser.id)?.step_up_at).toBeNull();
});

test("step-up binding and denial follow same-account live browser sessions", async () => {
  const x = fixture();
  const otherBrowser = createSession(x.db, x.userId, "passkey", "Other browser");
  const unbound = await createStepUpRequest(x, x.target.token);
  const earlyDeny = await decision(x, unbound.requestId, "deny", otherBrowser.token);
  expect(earlyDeny.status).toBe(302);
  expect(new URL(earlyDeny.headers.get("location") ?? "").searchParams.get("error")).toBe(
    "access_denied",
  );

  const request = await createStepUpRequest(x, x.target.token);
  const otherUser = createUser(x.db, {
    email: "other@example.test",
    name: "Other",
    instanceAdmin: false,
  });
  const otherAccount = createSession(x.db, otherUser, "passkey", "Other account");
  const mobile = createSession(x.db, x.userId, "mobile", "Mobile");
  const revoked = createSession(x.db, x.userId, "passkey", "Revoked");
  x.db.query("UPDATE sessions SET revoked_at = ? WHERE id = ?").run(Date.now(), revoked.id);
  const expired = createSession(x.db, x.userId, "passkey", "Expired");
  x.db.query("UPDATE sessions SET expires_at = ? WHERE id = ?").run(Date.now() - 1, expired.id);

  for (const token of [x.target.token, otherAccount.token]) {
    const denied = await decision(x, request.requestId, "passkey-options", token);
    expect(denied.status).toBe(403);
    expect(await denied.json()).toEqual({ error: "forbidden" });
  }
  for (const token of [mobile.token, revoked.token, expired.token]) {
    const denied = await decision(x, request.requestId, "passkey-options", token);
    expect(denied.status).toBe(401);
  }

  const bound = await decision(x, request.requestId, "passkey-options", x.browser.token);
  expect(bound.status).toBe(200);
  const rebound = await decision(x, request.requestId, "passkey-options", otherBrowser.token);
  expect(rebound.status).toBe(403);
  expect(await rebound.json()).toEqual({ error: "forbidden" });
  const lateDeny = await decision(x, request.requestId, "deny", otherBrowser.token);
  expect(lateDeny.status).toBe(403);
  expect(await lateDeny.json()).toEqual({ error: "forbidden" });
  const boundDeny = await decision(x, request.requestId, "deny", x.browser.token);
  expect(boundDeny.status).toBe(302);
});

test("step-up approval rechecks revocation and challenge replacement after the real assertion", async () => {
  const x = fixture();
  const { assertion, options, request } = await stepUpProof(x);
  const replacementId = crypto.randomUUID();
  x.db
    .query(
      `CREATE TRIGGER replace_desktop_challenge AFTER DELETE ON challenges
     WHEN OLD.id = '${options.challengeId}' BEGIN
       INSERT INTO challenges (id, challenge, purpose, user_id, expires_at)
       VALUES ('${replacementId}', 'replacement', 'step_up', '${x.userId}', ${Date.now() + 60_000});
       UPDATE desktop_authorizations SET challenge_id = '${replacementId}' WHERE id = '${request.requestId}';
     END`,
    )
    .run();
  const approved = await x.app.request(`${desktopPath}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
    body: JSON.stringify({ challengeId: options.challengeId, response: assertion }),
  });
  expect(approved.status).toBe(409);
  expect(await approved.json()).toEqual({ error: "conflict" });
  expect(lastPasskeyUse(x)).not.toBeNull();
  expect(
    x.db
      .query<{ status: string }, [string]>("SELECT status FROM desktop_authorizations WHERE id = ?")
      .get(request.requestId)?.status,
  ).toBe("pending");

  const optionsAgain = await x.app.request(
    `${desktopPath}/requests/${request.requestId}/passkey-options`,
    {
      method: "POST",
      headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
      body: "{}",
    },
  );
  expect(optionsAgain.status).toBe(200);
  const next = (await optionsAgain.json()) as typeof options;
  const nextAssertion = await x.device.get(next);
  x.db.query("UPDATE passkeys SET last_used_at = NULL WHERE user_id = ?").run(x.userId);
  expect(lastPasskeyUse(x)).toBeNull();
  x.db
    .query(
      `CREATE TRIGGER revoke_desktop_browser AFTER DELETE ON challenges
       WHEN OLD.id = '${next.challengeId}' BEGIN
         UPDATE sessions SET revoked_at = ${Date.now()} WHERE id = '${x.browser.id}';
       END`,
    )
    .run();
  const afterRevocation = await x.app.request(
    `${desktopPath}/requests/${request.requestId}/approve`,
    {
      method: "POST",
      headers: x.headers(x.browser.token, { origin: x.origin, "content-type": "application/json" }),
      body: JSON.stringify({ challengeId: next.challengeId, response: nextAssertion }),
    },
  );
  expect(afterRevocation.status).toBe(403);
  expect(sessionFreshness(x, x.target.id)).toBeNull();
  expect(lastPasskeyUse(x)).not.toBeNull();
  expect(sessionRevoked(x, x.browser.id)).not.toBeNull();
});
