import { createPublicKey, verify } from "node:crypto";
import { z } from "zod";

const LEEWAY_S = 60;
const MIN_RSA_BYTES = 256;
const FETCH_TIMEOUT_MS = 5000;
const MAX_BODY_BYTES = 1_000_000;
const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "[::1]"]);

const jwk = z.object({
  kty: z.string(),
  kid: z.string().optional(),
  use: z.string().optional(),
  alg: z.string().optional(),
  crv: z.string().optional(),
  x: z.string().optional(),
  y: z.string().optional(),
  n: z.string().optional(),
  e: z.string().optional(),
});
type Jwk = z.infer<typeof jwk>;

const header = z.object({ alg: z.string(), kid: z.string().optional() });

// Only these two are accepted, so "none" and the HMAC family never reach the verifier.
const ALGS = { RS256: "RSA", ES256: "EC" } as const;

export function isAllowedHttpsOrLocalUrl(raw: string): boolean {
  try {
    const url = new URL(raw);
    if (url.username || url.password || url.hash) return false;
    return url.protocol === "https:" || (url.protocol === "http:" && LOCAL_HOSTS.has(url.hostname));
  } catch {
    return false;
  }
}

// Redirects are never followed: a provider that answers with one is treated as unavailable.
export async function fetchJsonNoRedirect(url: string, init: RequestInit = {}): Promise<unknown> {
  if (!isAllowedHttpsOrLocalUrl(url)) return null;
  try {
    const res = await fetch(url, {
      ...init,
      redirect: "manual",
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    });
    if (!res.ok) return null;
    const bytes = await res.arrayBuffer();
    if (bytes.byteLength > MAX_BODY_BYTES) return null;
    return JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return null;
  }
}

function decodePart(part: string | undefined): unknown {
  try {
    return JSON.parse(Buffer.from(part ?? "", "base64url").toString("utf8"));
  } catch {
    return null;
  }
}

function usableKey(key: Jwk, alg: keyof typeof ALGS, kid: string | undefined): boolean {
  if (key.kty !== ALGS[alg]) return false;
  if (key.use !== undefined && key.use !== "sig") return false;
  if (key.alg !== undefined && key.alg !== alg) return false;
  if (kid !== undefined && key.kid !== kid) return false;
  if (alg === "ES256") return key.crv === "P-256";
  return Buffer.from(key.n ?? "", "base64url").length >= MIN_RSA_BYTES;
}

function signatureHolds(key: Jwk, alg: keyof typeof ALGS, data: string, sig: Buffer): boolean {
  try {
    const material: Record<string, string> = Object.fromEntries(
      Object.entries(key).filter((entry): entry is [string, string] => entry[1] !== undefined),
    );
    const publicKey = createPublicKey({ key: material, format: "jwk" });
    const input = Buffer.from(data);
    return alg === "ES256"
      ? verify("sha256", input, { key: publicKey, dsaEncoding: "ieee-p1363" }, sig)
      : verify("sha256", input, publicKey, sig);
  } catch {
    return false;
  }
}

export function verifySignedJwtPayload(
  token: string,
  keys: unknown[],
): { payload: unknown; kid: string | undefined } | null {
  const parts = token.split(".");
  if (parts.length !== 3) return null;
  const head = header.safeParse(decodePart(parts[0]));
  if (!head.success || !(head.data.alg in ALGS)) return null;
  const alg = head.data.alg as keyof typeof ALGS;
  const sig = Buffer.from(parts[2] ?? "", "base64url");
  const signed = keys
    .map((k) => jwk.safeParse(k))
    .flatMap((r) => (r.success && usableKey(r.data, alg, head.data.kid) ? [r.data] : []))
    .some((k) => signatureHolds(k, alg, `${parts[0]}.${parts[1]}`, sig));
  if (!signed) return null;
  return { payload: decodePart(parts[1]), kid: head.data.kid };
}

export function jwtTimeWindowHolds(exp: number, nbf: number | undefined, nowMs: number): boolean {
  const nowS = nowMs / 1000;
  return exp + LEEWAY_S > nowS && (nbf === undefined || nbf - LEEWAY_S <= nowS);
}
