import { expect, test } from "bun:test";
import { denyDesktopAuthorization, redeemDesktopAuthorization } from "./desktop-redeem-repo";
import {
  approveDesktopAuthorization,
  createDesktopAuthorization,
  pendingDesktopDescription,
} from "./desktop-repo";
import { CALLBACK, createInput, ORIGIN, setup, stateValue, VERIFIER } from "./desktop-test-kit";
import { createSession } from "./sessions";

test("create is origin bound and public description contains no protocol secrets", () => {
  const { db } = setup();
  expect(
    createDesktopAuthorization(db, ORIGIN, createInput({ state: `${"a".repeat(42)}B` }), {}, 1000),
  ).toMatchObject({ ok: false, error: "invalid_input" });
  expect(
    createDesktopAuthorization(
      db,
      ORIGIN,
      createInput({ codeChallenge: `${"a".repeat(42)}B` }),
      {},
      1000,
    ),
  ).toMatchObject({ ok: false, error: "invalid_input" });
  const created = createDesktopAuthorization(db, ORIGIN, createInput(), {}, 1000);
  expect(created.ok).toBe(true);
  if (!created.ok) return;
  expect(created.value).toMatchObject({
    authorizationUrl: `${ORIGIN}/#/desktop/authorize/${created.value.requestId}`,
    expiresAt: 301000,
  });
  expect(
    pendingDesktopDescription(db, "http://localhost:4174", created.value.requestId, 1000),
  ).toBeNull();
  expect(pendingDesktopDescription(db, ORIGIN, created.value.requestId, 1000)).toEqual({
    purpose: "login",
    expiresAt: 301000,
  });
  const stored = db
    .query<Record<string, unknown>, [string]>("SELECT * FROM desktop_authorizations WHERE id = ?")
    .get(created.value.requestId);
  expect(stored).not.toHaveProperty("code");
  expect(stored).not.toHaveProperty("code_verifier");
  expect(stored?.state).toBe(stateValue());
});

test("callback validation rejects raw URI aliases and issuer host despite port difference", () => {
  const { db } = setup();
  for (const callbackUri of [
    "http://localhost:49152/desktop/callback",
    "http://127.0.0.1:049152/desktop/callback",
    "http://127.1:49152/desktop/callback",
    "http://127.0.0.1:49152/desktop/callback/",
    "http://127.0.0.1:49152/%64esktop/callback",
    "http://127.0.0.1:49152/desktop/callback?x=1",
  ]) {
    expect(
      createDesktopAuthorization(db, ORIGIN, createInput({ callbackUri }), {}, 1000),
    ).toMatchObject({
      ok: false,
      error: "invalid_input",
    });
  }
  expect(
    createDesktopAuthorization(db, "http://127.0.0.1:4173", createInput(), {}, 1000),
  ).toMatchObject({
    ok: false,
    error: "invalid_input",
  });
  expect(
    createDesktopAuthorization(db, "https://127.0.0.1:4173", createInput(), {}, 1000),
  ).toMatchObject({
    ok: false,
    error: "invalid_input",
  });
  expect(
    createDesktopAuthorization(
      db,
      "https://[::1]:4173",
      createInput({ callbackUri: "http://[::1]:49152/desktop/callback" }),
      {},
      1000,
    ),
  ).toMatchObject({
    ok: false,
    error: "invalid_input",
  });
});

function approvedLogin() {
  const { db, browser, userId } = setup();
  const created = createDesktopAuthorization(db, ORIGIN, createInput(), {}, 10_000);
  if (!created.ok) throw new Error("request was not created");
  const approved = approveDesktopAuthorization(
    db,
    ORIGIN,
    created.value.requestId,
    browser.id,
    null,
    11_000,
  );
  if (!approved.ok) throw new Error("request was not approved");
  expect(approved.value.expiresAt).toBe(71_000);
  return {
    db,
    browser,
    userId,
    requestId: created.value.requestId,
    grant: {
      code: approved.value.code,
      codeVerifier: VERIFIER,
      state: approved.value.state,
      callbackUri: CALLBACK,
    },
  };
}

test("invalid login grants and present cookies do not consume the authorization", () => {
  const { db, browser, requestId, grant } = approvedLogin();
  expect(
    redeemDesktopAuthorization(
      db,
      ORIGIN,
      { ...grant, code: `${"a".repeat(42)}B` },
      null,
      "Native",
      12_000,
    ).ok,
  ).toBe(false);
  expect(
    redeemDesktopAuthorization(
      db,
      ORIGIN,
      { ...grant, codeVerifier: `${VERIFIER.slice(0, -1)}x` },
      null,
      "Native",
      12_000,
    ).ok,
  ).toBe(false);
  expect(
    redeemDesktopAuthorization(
      db,
      ORIGIN,
      { ...grant, state: stateValue("b") },
      null,
      "Native",
      12_000,
    ).ok,
  ).toBe(false);
  expect(
    redeemDesktopAuthorization(
      db,
      ORIGIN,
      { ...grant, callbackUri: "http://[::1]:49152/desktop/callback" },
      null,
      "Native",
      12_000,
    ).ok,
  ).toBe(false);
  expect(
    redeemDesktopAuthorization(db, ORIGIN, grant, "already-signed-in", "Native", 12_000),
  ).toMatchObject({
    ok: false,
    error: "existing_session",
  });
  expect(redeemDesktopAuthorization(db, ORIGIN, grant, "", "Native", 12_000)).toMatchObject({
    ok: false,
    error: "existing_session",
  });
  expect(
    approveDesktopAuthorization(db, ORIGIN, requestId, browser.id, null, 11_000),
  ).toMatchObject({ ok: false, error: "conflict" });
});

test("a competing final approval returns conflict for the same live browser", () => {
  const { db, browser, requestId } = approvedLogin();
  expect(approveDesktopAuthorization(db, ORIGIN, requestId, browser.id, null, 12_000)).toEqual({
    ok: false,
    error: "conflict",
  });
});

test("deny distinguishes a live approved decision from unavailable grants", () => {
  const owned = approvedLogin();
  expect(
    denyDesktopAuthorization(owned.db, ORIGIN, owned.requestId, owned.browser.id, 12_000),
  ).toEqual({ ok: false, error: "conflict" });
  expect(redeemDesktopAuthorization(owned.db, ORIGIN, owned.grant, null, "Native", 12_000).ok).toBe(
    true,
  );

  const wrongBrowser = approvedLogin();
  const otherBrowser = createSession(wrongBrowser.db, wrongBrowser.userId, "recovery", "Browser");
  expect(
    denyDesktopAuthorization(
      wrongBrowser.db,
      ORIGIN,
      wrongBrowser.requestId,
      otherBrowser.id,
      12_000,
    ),
  ).toEqual({ ok: false, error: "unavailable" });

  const consumed = approvedLogin();
  expect(
    redeemDesktopAuthorization(consumed.db, ORIGIN, consumed.grant, null, "Native", 12_000).ok,
  ).toBe(true);
  expect(
    denyDesktopAuthorization(consumed.db, ORIGIN, consumed.requestId, consumed.browser.id, 12_001),
  ).toEqual({ ok: false, error: "unavailable" });

  const expired = approvedLogin();
  expect(
    denyDesktopAuthorization(expired.db, ORIGIN, expired.requestId, expired.browser.id, 71_000),
  ).toEqual({ ok: false, error: "unavailable" });
});

test("login exchange creates a fresh session and consumes the grant", () => {
  const { db, requestId, grant } = approvedLogin();
  const redeemed = redeemDesktopAuthorization(db, ORIGIN, grant, null, "Native", 12_000);
  const nativeId = redeemed.ok ? redeemed.value.sessionId : null;
  expect(redeemed).toMatchObject({ ok: true, value: { sessionId: expect.any(String) } });
  if (!redeemed.ok) return;
  expect(redeemed.value.cookie).toBeTruthy();
  expect(typeof nativeId).toBe("string");
  if (!nativeId) throw new Error("login did not create a native session");
  const native = db
    .query<{ method: string; step_up_at: number | null; token_hash: string }, [string]>(
      "SELECT method, step_up_at, token_hash FROM sessions WHERE id = ?",
    )
    .get(nativeId);
  expect(native).toMatchObject({ method: "recovery", step_up_at: null });
  expect(native?.token_hash).not.toBe(redeemed.value.cookie);
  expect(db.query("SELECT 1 FROM desktop_authorizations WHERE id = ?").get(requestId)).toBeNull();
  expect(redeemDesktopAuthorization(db, ORIGIN, grant, null, "Native", 12_001).ok).toBe(false);
});

test("deny removes only a pending request and expiry is unavailable", () => {
  const { db, browser } = setup();
  const denied = createDesktopAuthorization(db, ORIGIN, createInput(), {}, 1000);
  if (!denied.ok) throw new Error("request was not created");
  expect(
    denyDesktopAuthorization(db, ORIGIN, denied.value.requestId, browser.id, 1000),
  ).toMatchObject({
    ok: true,
    value: { state: stateValue(), callbackUri: CALLBACK },
  });
  expect(
    denyDesktopAuthorization(db, ORIGIN, denied.value.requestId, browser.id, 1000),
  ).toMatchObject({
    ok: false,
    error: "unavailable",
  });
  const expired = createDesktopAuthorization(
    db,
    ORIGIN,
    createInput({ state: stateValue("c") }),
    {},
    1000,
  );
  if (!expired.ok) throw new Error("request was not created");
  expect(pendingDesktopDescription(db, ORIGIN, expired.value.requestId, 301000)).toBeNull();
});
