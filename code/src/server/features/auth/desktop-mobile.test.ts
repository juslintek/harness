import { expect, test } from "bun:test";
import { redeemDesktopAuthorization } from "./desktop-redeem-repo";
import {
  approveDesktopAuthorization,
  bindDesktopChallenge,
  createDesktopAuthorization,
} from "./desktop-repo";
import { CALLBACK, createInput, ORIGIN, setup, stateValue, VERIFIER } from "./desktop-test-kit";
import { createSession } from "./sessions";

function pendingStepUp() {
  const { db, userId, browser } = setup();
  const target = createSession(db, userId, "passkey", "Native", { now: 10_000 });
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
  if (!created.ok) throw new Error("request was not created");
  db.query(
    "INSERT INTO challenges (id, challenge, purpose, user_id, expires_at) VALUES (?, ?, 'step_up', ?, ?)",
  ).run("challenge-mobile", "webauthn", userId, 50_000);
  expect(
    bindDesktopChallenge(
      db,
      ORIGIN,
      created.value.requestId,
      browser.id,
      "challenge-mobile",
      31_000,
    ).ok,
  ).toBe(true);
  db.query("DELETE FROM challenges WHERE id = ?").run("challenge-mobile");
  return { db, browser, target, requestId: created.value.requestId };
}

test("mobile browser and target sessions cannot approve step-up", () => {
  for (const role of ["browser", "target"] as const) {
    const fixture = pendingStepUp();
    const sessionId = role === "browser" ? fixture.browser.id : fixture.target.id;
    fixture.db.query("UPDATE sessions SET method = 'mobile' WHERE id = ?").run(sessionId);
    expect(
      approveDesktopAuthorization(
        fixture.db,
        ORIGIN,
        fixture.requestId,
        fixture.browser.id,
        {
          requestId: fixture.requestId,
          origin: ORIGIN,
          browserSessionId: fixture.browser.id,
          targetSessionId: fixture.target.id,
          challengeId: "challenge-mobile",
          verifiedAt: 32_000,
        },
        33_000,
      ).ok,
    ).toBe(false);
  }
});

test("mobile browser and target sessions cannot redeem step-up", () => {
  for (const role of ["browser", "target"] as const) {
    const fixture = pendingStepUp();
    const approved = approveDesktopAuthorization(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      fixture.browser.id,
      {
        requestId: fixture.requestId,
        origin: ORIGIN,
        browserSessionId: fixture.browser.id,
        targetSessionId: fixture.target.id,
        challengeId: "challenge-mobile",
        verifiedAt: 32_000,
      },
      33_000,
    );
    if (!approved.ok) throw new Error("request was not approved");
    const sessionId = role === "browser" ? fixture.browser.id : fixture.target.id;
    fixture.db.query("UPDATE sessions SET method = 'mobile' WHERE id = ?").run(sessionId);
    expect(
      redeemDesktopAuthorization(
        fixture.db,
        ORIGIN,
        {
          code: approved.value.code,
          codeVerifier: VERIFIER,
          state: approved.value.state,
          callbackUri: CALLBACK,
        },
        fixture.target.token,
        "Native",
        34_000,
      ).ok,
    ).toBe(false);
  }
});

test("mobile target is rejected when step-up is created", () => {
  const { db, userId } = setup();
  const target = createSession(db, userId, "mobile", "Native", { now: 10_000 });
  expect(
    createDesktopAuthorization(
      db,
      ORIGIN,
      createInput({ purpose: "step_up", state: stateValue("m") }),
      {
        targetSessionId: target.id,
        nativeCookie: target.token,
      },
      30_000,
    ).ok,
  ).toBe(false);
});
