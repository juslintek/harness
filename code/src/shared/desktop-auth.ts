import { z } from "zod";

const randomValue = z.string().regex(/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/);
const challenge = z.string().regex(/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/);
export const desktopRequestId: z.ZodString = randomValue;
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
export type DesktopStepUpBody = { challengeId: string; response: unknown };
export type DesktopAuthorizationDescription = { purpose: DesktopPurpose; expiresAt: number };
export type DesktopAuthorizationCreated = {
  requestId: string;
  authorizationUrl: string;
  expiresAt: number;
};
export type DesktopDecisionResponse = { redirect: string };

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

export const desktopEmptyBody: z.ZodType<Record<string, never>> = z.object({}).strict();

export const desktopStepUpBody: z.ZodType<DesktopStepUpBody> = z
  .object({
    challengeId: z
      .string()
      .regex(/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/),
    response: z.unknown(),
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

export const desktopDecisionResponse: z.ZodType<DesktopDecisionResponse> = z
  .object({ redirect: z.string().url() })
  .strict();
