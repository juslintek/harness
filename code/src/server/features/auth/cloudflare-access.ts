import { z } from "zod";
import type { CloudflareAccessConfig } from "./cloudflare-access-repo";
import { fetchJsonNoRedirect, jwtTimeWindowHolds, verifySignedJwtPayload } from "./jwt-verify";

const CF_DOMAIN_RE = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.cloudflareaccess\.com$/;
const LOCAL_URL_RE = /^http:\/\/(?:127\.0\.0\.1|localhost):(\d+)$/;
const JWKS_CACHE_TTL_MS = 5 * 60 * 1000;

export function isAllowedCloudflareTeamDomain(raw: string): boolean {
  const val = raw.trim().toLowerCase();
  if (CF_DOMAIN_RE.test(val)) return true;
  return process.env.HARNESS_TEST === "1" && LOCAL_URL_RE.test(val);
}

function normalizeCloudflareIssuer(teamDomain: string): string {
  const val = teamDomain.trim().toLowerCase().replace(/\/+$/, "");
  return val.startsWith("http://") || val.startsWith("https://") ? val : `https://${val}`;
}

const jwksDoc = z.object({ keys: z.array(z.unknown()) });
const jwksCache = new Map<string, { keys: unknown[]; fetchedAt: number }>();

async function fetchJwksKeys(issuer: string, forceRefresh: boolean): Promise<unknown[] | null> {
  const now = Date.now();
  const cached = jwksCache.get(issuer);
  if (!forceRefresh && cached && now - cached.fetchedAt < JWKS_CACHE_TTL_MS) {
    return cached.keys;
  }
  const doc = jwksDoc.safeParse(await fetchJsonNoRedirect(`${issuer}/cdn-cgi/access/certs`));
  if (!doc.success) return null;
  jwksCache.set(issuer, { keys: doc.data.keys, fetchedAt: now });
  return doc.data.keys;
}

export function clearCloudflareJwksCache(): void {
  jwksCache.clear();
}

const cfClaims = z.object({
  iss: z.string(),
  aud: z.union([z.string(), z.array(z.string())]),
  exp: z.number(),
  nbf: z.number().optional(),
  sub: z.string().min(1),
  email: z.string().min(3),
});

export interface CloudflareIdentity {
  issuer: string;
  sub: string;
  email: string;
}

export async function verifyCloudflareAssertion(
  token: string,
  config: CloudflareAccessConfig,
  nowMs: number = Date.now(),
): Promise<CloudflareIdentity | null> {
  if (!config.enabled || !isAllowedCloudflareTeamDomain(config.teamDomain)) return null;
  const issuer = normalizeCloudflareIssuer(config.teamDomain);
  let keys = await fetchJwksKeys(issuer, false);
  if (!keys) return null;
  let verified = verifySignedJwtPayload(token, keys);
  if (!verified) {
    keys = await fetchJwksKeys(issuer, true);
    if (!keys) return null;
    verified = verifySignedJwtPayload(token, keys);
  }
  if (!verified) return null;
  const parsed = cfClaims.safeParse(verified.payload);
  if (!parsed.success) return null;
  const claims = parsed.data;
  const audiences = typeof claims.aud === "string" ? [claims.aud] : claims.aud;
  if (
    claims.iss !== issuer ||
    !audiences.includes(config.aud) ||
    !jwtTimeWindowHolds(claims.exp, claims.nbf, nowMs)
  ) {
    return null;
  }
  return { issuer, sub: claims.sub, email: claims.email };
}
