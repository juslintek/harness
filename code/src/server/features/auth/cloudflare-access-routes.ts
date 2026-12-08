import type { Database } from "bun:sqlite";
import type { Context, Hono } from "hono";
import { getCookie } from "hono/cookie";
import { z } from "zod";
import { desktopRequestId } from "../../../shared/desktop-auth";
import { ensurePersonalOrg } from "../orgs/api";
import { isAllowedCloudflareTeamDomain, verifyCloudflareAssertion } from "./cloudflare-access";
import {
  deleteCloudflareConfig,
  getCloudflareConfig,
  upsertCloudflareConfig,
} from "./cloudflare-access-repo";
import { pendingDesktopDescription } from "./desktop-repo";
import { type AuthEnv, requireInstanceAdmin, requireStepUp } from "./middleware";
import {
  createChallengeNonce,
  createMobileBearerToken,
  pairPayload,
  verifyP256Signature,
} from "./mobile-crypto";
import {
  consumeChallenge,
  createMobileSession,
  getLiveChallenge,
  insertMobileChallenge,
  insertMobileDevice,
} from "./mobile-devices";
import { pinIdentity } from "./oidc-repo";
import type { Rp } from "./passkeys";
import { invalidBody, parseBody } from "./routes-common";
import { findUserByEmail, getUser, type User } from "./users";

export interface CloudflarePublicDeps {
  db: Database;
  rp: Rp;
  openEmailSession: (c: Context, userId: string, desktopRequestId?: string) => User | null;
}

const FIVE_MIN_MS = 5 * 60 * 1000;

const configBody = z.object({
  enabled: z.boolean().default(true),
  name: z.string().trim().min(1).max(80).default("Cloudflare Access"),
  teamDomain: z.string().trim().min(1).max(255).refine(isAllowedCloudflareTeamDomain),
  aud: z.string().trim().min(1).max(256),
});

const mobileCfOptionsBody = z.object({
  assertion: z.string().min(1).optional(),
  deviceName: z.string().trim().min(1).max(80).optional(),
});

const mobileCfVerifyBody = z.object({
  challengeId: z.string().min(1),
  deviceName: z.string().trim().min(1).max(80),
  platform: z.enum(["ios", "android"]),
  publicKeySpki: z.string().min(1),
  signature: z.string().min(1),
});

function assertionFrom(c: Context, bodyAssertion?: string): string | null {
  const header = c.req.header("cf-access-jwt-assertion")?.trim();
  if (header) return header;
  const cookie = getCookie(c, "CF_Authorization")?.trim();
  if (cookie) return cookie;
  return bodyAssertion?.trim() || null;
}

async function resolveCloudflareUser(db: Database, token: string | null): Promise<User | null> {
  if (!token) return null;
  const cfg = getCloudflareConfig(db);
  if (!cfg?.enabled) return null;
  const identity = await verifyCloudflareAssertion(token, cfg);
  if (!identity) return null;
  const user =
    findUserByEmail(db, identity.email) ?? findUserByEmail(db, identity.email.toLowerCase());
  if (!user) return null;
  if (!pinIdentity(db, user.id, identity.issuer, identity.sub)) return null;
  return user;
}

function desktopIdFromQuery(c: Context, deps: CloudflarePublicDeps): string | undefined {
  const ids = new URL(c.req.url).searchParams.getAll("desktopRequestId");
  const candidate = ids.length === 1 ? desktopRequestId.safeParse(ids[0]) : null;
  return candidate?.success && pendingDesktopDescription(deps.db, deps.rp.origin, candidate.data)
    ? candidate.data
    : undefined;
}

function handleMobileVerify(deps: CloudflarePublicDeps) {
  return async function mobileVerify(c: Context): Promise<Response> {
    const body = await parseBody(c, mobileCfVerifyBody);
    if (!body) return invalidBody(c);
    const ch = getLiveChallenge(deps.db, body.challengeId, "pair");
    if (!ch?.user_id || ch.code_hash !== null) {
      return c.json({ error: "invalid_challenge" }, 400);
    }
    const payload = pairPayload(deps.rp.origin, body.challengeId, ch.nonce);
    if (!(await verifyP256Signature(body.publicKeySpki, body.signature, payload))) {
      return c.json({ error: "invalid_signature" }, 400);
    }
    const userId = ch.user_id;
    const agent = c.req.header("user-agent")?.slice(0, 200) ?? null;
    const out = deps.db.transaction(() => {
      if (!consumeChallenge(deps.db, ch.id, "pair")) return null;
      const token = createMobileBearerToken();
      const { id: sessionId } = createMobileSession(deps.db, userId, token, agent);
      const deviceId = insertMobileDevice(deps.db, {
        userId,
        sessionId,
        name: body.deviceName,
        platform: body.platform,
        publicKeySpki: body.publicKeySpki,
      });
      const user = getUser(deps.db, userId);
      if (!user) return null;
      ensurePersonalOrg(deps.db, user);
      return { token, deviceId, user };
    })();
    return out ? c.json(out) : c.json({ error: "invalid_challenge" }, 400);
  };
}

export function cloudflarePublicRoutes(app: Hono, deps: CloudflarePublicDeps): void {
  app.get("/cloudflare/status", (c) => {
    const cfg = getCloudflareConfig(deps.db);
    return c.json({
      enabled: cfg?.enabled === true,
      name: cfg?.name ?? "Cloudflare Access",
      teamDomain: cfg?.enabled ? cfg.teamDomain : null,
    });
  });

  app.post("/cloudflare/login", async (c) => {
    const user = await resolveCloudflareUser(deps.db, assertionFrom(c));
    if (!user || !deps.openEmailSession(c, user.id)) {
      return c.json({ error: "unauthorized" }, 401);
    }
    return c.json({ user });
  });

  app.get("/cloudflare/start", async (c) => {
    c.header("Cache-Control", "no-store");
    c.header("Referrer-Policy", "no-referrer");
    const user = await resolveCloudflareUser(deps.db, assertionFrom(c));
    if (!user) return c.json({ error: "unauthorized" }, 401);
    const resumeId = desktopIdFromQuery(c, deps);
    if (!deps.openEmailSession(c, user.id, resumeId)) {
      return c.json({ error: "unauthorized" }, 401);
    }
    return c.redirect(resumeId ? `/#/desktop/authorize/${resumeId}` : "/");
  });

  app.post("/mobile/cloudflare/options", async (c) => {
    const raw = await c.req.json().catch(() => ({}));
    const body = mobileCfOptionsBody.safeParse(raw);
    if (!body.success) return invalidBody(c);
    const user = await resolveCloudflareUser(deps.db, assertionFrom(c, body.data.assertion));
    if (!user) return c.json({ error: "unauthorized" }, 401);
    const nonce = createChallengeNonce();
    const { id: challengeId } = insertMobileChallenge(deps.db, {
      purpose: "pair",
      nonce,
      userId: user.id,
      ttlMs: FIVE_MIN_MS,
    });
    return c.json({ challengeId, nonce, rpOrigin: deps.rp.origin });
  });

  app.post("/mobile/cloudflare/verify", handleMobileVerify(deps));
}

export function cloudflareAdminRoutes(app: Hono<AuthEnv>, db: Database): void {
  app.get("/cloudflare/config", requireInstanceAdmin, requireStepUp, (c) =>
    c.json(getCloudflareConfig(db)),
  );
  app.put("/cloudflare/config", requireInstanceAdmin, requireStepUp, async (c) => {
    const body = await parseBody(c, configBody);
    if (!body) return invalidBody(c);
    return c.json(upsertCloudflareConfig(db, body));
  });
  app.delete("/cloudflare/config", requireInstanceAdmin, requireStepUp, (c) =>
    c.json({ ok: deleteCloudflareConfig(db) }),
  );
}
