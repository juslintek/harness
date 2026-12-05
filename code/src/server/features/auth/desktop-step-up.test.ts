import { expect, test } from "bun:test";
import { redeemDesktopAuthorization } from "./desktop-redeem-repo";
import {
  approveDesktopAuthorization,
  bindDesktopChallenge,
  createDesktopAuthorization,
} from "./desktop-repo";
import { CALLBACK, createInput, ORIGIN, setup, VERIFIER } from "./desktop-test-kit";
import { createSession, sha256Hex } from "./sessions";

function pendingStepUp() {
  const { db, userId, browser } = setup();
  const target = createSession(db, userId, "passkey", "Native", { now: 10_000 });
  db.query("UPDATE sessions SET step_up_at = ? WHERE id = ?").run(40_000, target.id);
  const created = createDesktopAuthorization(
    db,
    ORIGIN,
    createInput({ purpose: "step_up" }),
    {
      targetSessionId: target.id,
      nativeCookie: target.token,
    },
    30_000,
  );
  if (!created.ok) throw new Error("step-up request was not created");
  return { db, userId, browser, target, requestId: created.value.requestId };
}

function bindChallenge(fixture: ReturnType<typeof pendingStepUp>, challengeId: string): void {
  fixture.db
    .query(
      "INSERT INTO challenges (id, challenge, purpose, user_id, expires_at) VALUES (?, ?, 'step_up', ?, ?)",
    )
    .run(challengeId, "webauthn", fixture.userId, 50_000);
  const bound = bindDesktopChallenge(
    fixture.db,
    ORIGIN,
    fixture.requestId,
    fixture.browser.id,
    challengeId,
    31_000,
  );
  if (!bound.ok) throw new Error("challenge was not bound");
}

function proofFor(
  fixture: ReturnType<typeof pendingStepUp>,
  challengeId: string,
  verifiedAt = 32_000,
) {
  return {
    requestId: fixture.requestId,
    origin: ORIGIN,
    browserSessionId: fixture.browser.id,
    targetSessionId: fixture.target.id,
    challengeId,
    verifiedAt,
  };
}

function approveFixture(fixture: ReturnType<typeof pendingStepUp>, challengeId: string) {
  bindChallenge(fixture, challengeId);
  fixture.db.query("DELETE FROM challenges WHERE id = ?").run(challengeId);
  const approved = approveDesktopAuthorization(
    fixture.db,
    ORIGIN,
    fixture.requestId,
    fixture.browser.id,
    proofFor(fixture, challengeId),
    33_000,
  );
  if (!approved.ok) throw new Error("step-up request was not approved");
  return {
    code: approved.value.code,
    state: approved.value.state,
    callbackUri: CALLBACK,
  };
}

test("approval checks the immutable proof binding and consumed replacement challenge", () => {
  const fixture = pendingStepUp();
  bindChallenge(fixture, "challenge-old");
  bindChallenge(fixture, "challenge-new");
  fixture.db.query("DELETE FROM challenges WHERE id = ?").run("challenge-new");
  const proof = proofFor(fixture, "challenge-new");
  for (const invalidProof of [
    { ...proof, challengeId: "challenge-old" },
    { ...proof, requestId: `${proof.requestId}x` },
    { ...proof, origin: "http://localhost:4174" },
    { ...proof, browserSessionId: fixture.target.id },
    { ...proof, targetSessionId: fixture.browser.id },
    { ...proof, verifiedAt: 29_999 },
    { ...proof, verifiedAt: 33_001 },
  ])
    expect(
      approveDesktopAuthorization(
        fixture.db,
        ORIGIN,
        fixture.requestId,
        fixture.browser.id,
        invalidProof,
        33_000,
      ).ok,
    ).toBe(false);
  expect(
    approveDesktopAuthorization(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      fixture.browser.id,
      proof,
      33_000,
    ).ok,
  ).toBe(true);
  expect(
    approveDesktopAuthorization(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      fixture.browser.id,
      proof,
      33_000,
    ),
  ).toMatchObject({ ok: false, error: "conflict" });
});

test("step-up redemption changes only target freshness and requires the exact cookie", () => {
  const fixture = pendingStepUp();
  const grant = approveFixture(fixture, "challenge-cookie");
  const browserStepUpAt = fixture.db
    .query<{ step_up_at: number | null }, [string]>("SELECT step_up_at FROM sessions WHERE id = ?")
    .get(fixture.browser.id)?.step_up_at;
  const input = { ...grant, codeVerifier: VERIFIER };
  expect(
    redeemDesktopAuthorization(fixture.db, ORIGIN, input, "wrong-cookie", "Native", 34_000).ok,
  ).toBe(false);
  const redeemed = redeemDesktopAuthorization(
    fixture.db,
    ORIGIN,
    input,
    fixture.target.token,
    "Native",
    34_000,
  );
  expect(redeemed).toMatchObject({
    ok: true,
    value: { cookie: null, sessionId: fixture.target.id },
  });
  expect(
    fixture.db
      .query("SELECT id, token_hash, method, step_up_at FROM sessions WHERE id = ?")
      .get(fixture.target.id),
  ).toMatchObject({
    id: fixture.target.id,
    token_hash: sha256Hex(fixture.target.token),
    method: "passkey",
    step_up_at: 40_000,
  });
  expect(
    fixture.db.query("SELECT step_up_at FROM sessions WHERE id = ?").get(fixture.browser.id),
  ).toEqual({ step_up_at: browserStepUpAt });
});

test("revoked browser blocks approval and revoked target blocks redemption", () => {
  const browserFixture = pendingStepUp();
  bindChallenge(browserFixture, "challenge-revoked-browser");
  browserFixture.db.query("DELETE FROM challenges WHERE id = ?").run("challenge-revoked-browser");
  browserFixture.db
    .query("UPDATE sessions SET revoked_at = ? WHERE id = ?")
    .run(32_500, browserFixture.browser.id);
  expect(
    approveDesktopAuthorization(
      browserFixture.db,
      ORIGIN,
      browserFixture.requestId,
      browserFixture.browser.id,
      proofFor(browserFixture, "challenge-revoked-browser"),
      33_000,
    ).ok,
  ).toBe(false);

  const targetFixture = pendingStepUp();
  const grant = approveFixture(targetFixture, "challenge-revoked-target");
  targetFixture.db
    .query("UPDATE sessions SET revoked_at = ? WHERE id = ?")
    .run(33_500, targetFixture.target.id);
  expect(
    redeemDesktopAuthorization(
      targetFixture.db,
      ORIGIN,
      { ...grant, codeVerifier: VERIFIER },
      targetFixture.target.token,
      "Native",
      34_000,
    ).ok,
  ).toBe(false);
});

test("failed step-up session write rolls back grant consumption and retry succeeds", () => {
  const fixture = pendingStepUp();
  const grant = approveFixture(fixture, "challenge-rollback");
  const input = { ...grant, codeVerifier: VERIFIER };
  fixture.db.run(
    "CREATE TRIGGER fail_desktop_step_up BEFORE UPDATE OF step_up_at ON sessions BEGIN SELECT RAISE(ABORT, 'write failed'); END",
  );
  expect(() =>
    redeemDesktopAuthorization(fixture.db, ORIGIN, input, fixture.target.token, "Native", 34_000),
  ).toThrow();
  expect(
    fixture.db.query("SELECT id FROM desktop_authorizations WHERE id = ?").get(fixture.requestId),
  ).toEqual({ id: fixture.requestId });
  fixture.db.run("DROP TRIGGER fail_desktop_step_up");
  expect(
    redeemDesktopAuthorization(fixture.db, ORIGIN, input, fixture.target.token, "Native", 34_000)
      .ok,
  ).toBe(true);
});
