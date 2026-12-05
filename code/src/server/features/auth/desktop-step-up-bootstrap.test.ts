import { expect, test } from "bun:test";
import { denyDesktopAuthorization } from "./desktop-redeem-repo";
import { bindDesktopChallenge, createDesktopAuthorization } from "./desktop-repo";
import { createInput, ORIGIN, setup } from "./desktop-test-kit";
import { createSession } from "./sessions";
import { createUser } from "./users";

function pendingStepUp() {
  const { db, userId, browser } = setup();
  const target = createSession(db, userId, "passkey", "Native", { now: 10_000 });
  const created = createDesktopAuthorization(
    db,
    ORIGIN,
    createInput({ purpose: "step_up" }),
    { targetSessionId: target.id, nativeCookie: target.token },
    30_000,
  );
  if (!created.ok) throw new Error("request was not created");
  return { db, userId, browser, target, requestId: created.value.requestId };
}

function challenge(fixture: ReturnType<typeof pendingStepUp>, id: string, userId = fixture.userId) {
  fixture.db
    .query(
      "INSERT INTO challenges (id, challenge, purpose, user_id, expires_at) VALUES (?, ?, 'step_up', ?, ?)",
    )
    .run(id, "webauthn", userId, 50_000);
}

test("step-up starts with only its exact live target cookie", () => {
  const fixture = pendingStepUp();
  expect(
    fixture.db
      .query("SELECT browser_session_id FROM desktop_authorizations WHERE id = ?")
      .get(fixture.requestId),
  ).toEqual({ browser_session_id: null });
  expect(
    createDesktopAuthorization(
      fixture.db,
      ORIGIN,
      createInput({ purpose: "step_up" }),
      { targetSessionId: fixture.target.id, nativeCookie: "wrong-cookie" },
      30_000,
    ).ok,
  ).toBe(false);
});

test("first binding rejects cross-account, same-session, and mobile browsers", () => {
  const fixture = pendingStepUp();
  const otherUserId = createUser(fixture.db, {
    email: "b@example.com",
    name: "Bo",
    instanceAdmin: false,
  });
  const otherBrowser = createSession(fixture.db, otherUserId, "passkey", "Other", { now: 10_000 });
  challenge(fixture, "challenge-cross-account", otherUserId);
  expect(
    bindDesktopChallenge(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      otherBrowser.id,
      "challenge-cross-account",
      31_000,
    ),
  ).toMatchObject({ ok: false, error: "forbidden" });
  expect(
    bindDesktopChallenge(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      fixture.target.id,
      "challenge-cross-account",
      31_000,
    ),
  ).toMatchObject({ ok: false, error: "forbidden" });

  challenge(fixture, "challenge-mobile");
  fixture.db.query("UPDATE sessions SET method = 'mobile' WHERE id = ?").run(fixture.browser.id);
  expect(
    bindDesktopChallenge(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      fixture.browser.id,
      "challenge-mobile",
      31_000,
    ),
  ).toMatchObject({ ok: false, error: "forbidden" });
});

test("the first authenticated browser binding is immutable", () => {
  const fixture = pendingStepUp();
  challenge(fixture, "challenge-first-bind");
  expect(
    bindDesktopChallenge(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      fixture.browser.id,
      "challenge-first-bind",
      31_000,
    ).ok,
  ).toBe(true);
  const secondBrowser = createSession(fixture.db, fixture.userId, "recovery", "Other", {
    now: 10_000,
  });
  challenge(fixture, "challenge-replacement");
  expect(
    bindDesktopChallenge(
      fixture.db,
      ORIGIN,
      fixture.requestId,
      secondBrowser.id,
      "challenge-replacement",
      31_000,
    ),
  ).toMatchObject({ ok: false, error: "forbidden" });
});

test("a same-account live browser can deny only before or after its exact binding", () => {
  const unbound = pendingStepUp();
  expect(
    denyDesktopAuthorization(unbound.db, ORIGIN, unbound.requestId, unbound.browser.id, 31_000).ok,
  ).toBe(true);

  const bound = pendingStepUp();
  challenge(bound, "challenge-deny-bound");
  expect(
    bindDesktopChallenge(
      bound.db,
      ORIGIN,
      bound.requestId,
      bound.browser.id,
      "challenge-deny-bound",
      31_000,
    ).ok,
  ).toBe(true);
  const secondBrowser = createSession(bound.db, bound.userId, "recovery", "Other", {
    now: 10_000,
  });
  expect(
    denyDesktopAuthorization(bound.db, ORIGIN, bound.requestId, secondBrowser.id, 31_000),
  ).toMatchObject({ ok: false, error: "forbidden" });
  expect(
    denyDesktopAuthorization(bound.db, ORIGIN, bound.requestId, bound.browser.id, 31_000).ok,
  ).toBe(true);
});
