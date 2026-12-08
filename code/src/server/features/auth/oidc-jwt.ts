import { z } from "zod";
import { safeEqual } from "./admin";
import { jwtTimeWindowHolds, verifySignedJwtPayload } from "./jwt-verify";

export interface IdTokenExpectation {
  issuer: string;
  audience: string;
  nonce: string;
  now: number;
}

export interface Identity {
  email: string;
  sub: string;
}

// email_verified must be the boolean true: a provider that sends the string "true" or leaves it
// out cannot vouch for the address, and the address is the only thing that links a login to a user.
const claims = z.object({
  iss: z.string(),
  aud: z.union([z.string(), z.array(z.string())]),
  azp: z.string().optional(),
  exp: z.number(),
  nbf: z.number().optional(),
  nonce: z.string(),
  sub: z.string().min(1),
  email: z.string().min(3),
  email_verified: z.literal(true),
});

function claimsHold(c: z.infer<typeof claims>, want: IdTokenExpectation): boolean {
  const audiences = typeof c.aud === "string" ? [c.aud] : c.aud;
  return (
    c.iss === want.issuer &&
    audiences.includes(want.audience) &&
    (audiences.length === 1 || c.azp === want.audience) &&
    jwtTimeWindowHolds(c.exp, c.nbf, want.now) &&
    safeEqual(c.nonce, want.nonce)
  );
}

// Returns the verified identity or null; the reason is never reported, so a caller cannot leak
// which check failed.
export function verifyIdToken(
  token: string,
  keys: unknown[],
  want: IdTokenExpectation,
): Identity | null {
  const verified = verifySignedJwtPayload(token, keys);
  if (!verified) return null;
  const body = claims.safeParse(verified.payload);
  if (!body.success || !claimsHold(body.data, want)) return null;
  return { email: body.data.email, sub: body.data.sub };
}
