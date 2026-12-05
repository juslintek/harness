import { expect, test } from "bun:test";
import {
  desktopAuthorizationCreated,
  desktopAuthorizationDescription,
  desktopCreateBody,
  desktopPurpose,
  desktopRedeemBody,
  desktopRedeemed,
} from "./desktop-auth";

const callbackUri = "http://127.0.0.1:49152/desktop/callback";
const randomValue = `${"a".repeat(42)}A`;

test("desktop schemas require canonical random values, verifier bounds, and exact callback syntax", () => {
  expect(desktopPurpose.safeParse("step_up").success).toBe(true);
  const create = {
    purpose: "login",
    codeChallengeMethod: "S256",
    codeChallenge: randomValue,
    state: randomValue,
    callbackUri,
  };
  expect(desktopCreateBody.safeParse(create).success).toBe(true);
  for (const invalid of [
    { ...create, extra: true },
    { ...create, state: "a".repeat(42) },
    { ...create, state: "!".repeat(43) },
    { ...create, state: `${"a".repeat(42)}B` },
    { ...create, codeChallenge: `${"a".repeat(42)}B` },
    { ...create, callbackUri: "http://127.0.0.1:049152/desktop/callback" },
    { ...create, callbackUri: "http://127.0.0.1:49152/desktop/callback/" },
  ])
    expect(desktopCreateBody.safeParse(invalid).success).toBe(false);

  const redeem = {
    code: randomValue,
    codeVerifier: "v".repeat(43),
    state: randomValue,
    callbackUri,
  };
  expect(desktopRedeemBody.safeParse(redeem).success).toBe(true);
  expect(desktopRedeemBody.safeParse({ ...redeem, codeVerifier: "v".repeat(42) }).success).toBe(
    false,
  );
  expect(desktopRedeemBody.safeParse({ ...redeem, code: `${"a".repeat(42)}B` }).success).toBe(
    false,
  );
  expect(desktopRedeemBody.safeParse({ ...redeem, codeVerifier: "v".repeat(129) }).success).toBe(
    false,
  );
  expect(
    desktopRedeemBody.safeParse({ ...redeem, codeVerifier: `${"v".repeat(42)}!` }).success,
  ).toBe(false);
  expect(
    desktopAuthorizationDescription.safeParse({ purpose: "login", expiresAt: 1, code: randomValue })
      .success,
  ).toBe(false);
  expect(
    desktopAuthorizationCreated.safeParse({
      requestId: randomValue,
      authorizationUrl: "https://example.test/",
      expiresAt: 1,
      state: randomValue,
    }).success,
  ).toBe(false);
  expect(desktopRedeemed.safeParse({ ok: true, sessionId: randomValue }).success).toBe(false);
});
