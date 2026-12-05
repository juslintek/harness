import { z } from "zod";

const randomValue = z.string().regex(/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/);
const challenge = z.string().regex(/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/);
const callbackUri = z.string().refine((value) => {
  const match = /^http:\/\/(127\.0\.0\.1|\[::1\]):([0-9]+)\/desktop\/callback$/.exec(value);
  if (!match?.[2]) return false;
  const port = Number(match[2]);
  return String(port) === match[2] && port >= 1024 && port <= 65535;
});

export type DesktopPurpose = "login" | "step_up";
export type DesktopCreateBody = {
  purpose: DesktopPurpose;
  codeChallengeMethod: "S256";
  codeChallenge: string;
  state: string;
  callbackUri: string;
};
export type DesktopRedeemBody = {
  code: string;
  codeVerifier: string;
  state: string;
  callbackUri: string;
};
export type DesktopAuthorizationDescription = { purpose: DesktopPurpose; expiresAt: number };
export type DesktopAuthorizationCreated = {
  requestId: string;
  authorizationUrl: string;
  expiresAt: number;
};

export const desktopPurpose: z.ZodType<DesktopPurpose> = z.enum(["login", "step_up"]);

export const desktopCreateBody: z.ZodType<DesktopCreateBody> = z
  .object({
    purpose: desktopPurpose,
    codeChallengeMethod: z.literal("S256"),
    codeChallenge: challenge,
    state: randomValue,
    callbackUri,
  })
  .strict();

export const desktopRedeemBody: z.ZodType<DesktopRedeemBody> = z
  .object({
    code: randomValue,
    codeVerifier: z.string().regex(/^[A-Za-z0-9._~-]{43,128}$/),
    state: randomValue,
    callbackUri,
  })
  .strict();

export const desktopAuthorizationDescription: z.ZodType<DesktopAuthorizationDescription> = z
  .object({ purpose: desktopPurpose, expiresAt: z.number().int().positive() })
  .strict();

export const desktopAuthorizationCreated: z.ZodType<DesktopAuthorizationCreated> = z
  .object({
    requestId: randomValue,
    authorizationUrl: z.string().url(),
    expiresAt: z.number().int().positive(),
  })
  .strict();

export const desktopRedeemed: z.ZodType<{ ok: true }> = z.object({ ok: z.literal(true) }).strict();
