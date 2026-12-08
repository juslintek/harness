import type { Database } from "bun:sqlite";
import type { AuthenticationResponseJSON, RegistrationResponseJSON } from "@simplewebauthn/server";
import { type Context, Hono } from "hono";
import {
  assertionBody,
  codeBody,
  emailBody,
  enrollOptionsBody,
  enrollVerifyBody,
} from "../../../shared/auth";
import { ensurePersonalOrg } from "../orgs/api";
import {
  claimEnrollment,
  completeEnrollment,
  createSession,
  enrollmentUser,
  finishLogin,
  finishRegistration,
  getUser,
  loginOptions,
  newRecoveryCodes,
  type Rp,
  redeemEnrollment,
  registrationOptions,
  releaseEnrollment,
  requestEmailCode,
  type Session,
  type User,
  useRecoveryCode,
  verifyEmailCode,
} from "./api";
import { cloudflarePublicRoutes } from "./cloudflare-access-routes";
import { pendingDesktopDescription } from "./desktop-repo";
import { setSessionCookie } from "./middleware";
import { mobilePublicRoutes } from "./mobile-routes";
import { oidcPublicRoutes } from "./oidc-routes";
import { rateLimit } from "./rate-limit";
import { invalidBody, parseBody } from "./routes-common";

export interface AuthDeps {
  db: Database;
  rp: Rp;
  home: string;
  trustProxy?: boolean;
  deliverEmailCode: (email: string, code: string) => void | Promise<void>;
}

const ATTEMPTS_PER_MINUTE = 10;

export { invalidBody, parseBody };

// Every way in ends here, so the personal org exists whichever method the user used first.
function openSession(
  c: Context,
  deps: AuthDeps,
  userId: string,
  method: Session["method"],
): User | null {
  const user = getUser(deps.db, userId);
  if (!user) return null;
  const agent = c.req.header("user-agent")?.slice(0, 200) ?? null;
  const { token } = createSession(deps.db, user.id, method, agent);
  ensurePersonalOrg(deps.db, user);
  setSessionCookie(c, deps.rp.origin, token);
  return user;
}

function signIn(
  c: Context,
  deps: AuthDeps,
  userId: string,
  method: Session["method"],
  extra: Record<string, unknown> = {},
): Response {
  const user = openSession(c, deps, userId, method);
  return user ? c.json({ user, ...extra }) : c.json({ error: "unauthorized" }, 401);
}

const unauthorized = (c: Context): Response => c.json({ error: "unauthorized" }, 401);

function loginRoutes(app: Hono, deps: AuthDeps): void {
  const { db, rp } = deps;
  app.post("/login/options", async (c) => c.json(await loginOptions(db, rp)));
  app.post("/login/verify", async (c) => {
    const body = await parseBody(c, assertionBody);
    if (!body) return invalidBody(c);
    const result = await finishLogin(
      db,
      rp,
      body.challengeId,
      body.response as AuthenticationResponseJSON,
    );
    return result.ok ? signIn(c, deps, result.userId, "passkey") : unauthorized(c);
  });
  app.post("/email/request", async (c) => {
    const body = await parseBody(c, emailBody);
    if (!body) return invalidBody(c);
    // Not awaited: a slow mailer would otherwise show whether the account exists.
    const deliver = (email: string, code: string): void =>
      queueMicrotask(() => {
        Promise.resolve()
          .then(() => deps.deliverEmailCode(email, code))
          .catch(() => console.error("email code delivery failed"));
      });
    const outcome = requestEmailCode(db, body.email, deliver);
    return outcome === "sent" ? c.json({ ok: true }) : c.json({ error: "too many attempts" }, 429);
  });
  app.post("/email/verify", async (c) => {
    const body = await parseBody(c, codeBody);
    if (!body) return invalidBody(c);
    const userId = verifyEmailCode(db, body.email, body.code);
    return userId ? signIn(c, deps, userId, "email") : unauthorized(c);
  });
  app.post("/recovery", async (c) => {
    const body = await parseBody(c, codeBody);
    if (!body) return invalidBody(c);
    const userId = useRecoveryCode(db, body.email, body.code);
    return userId ? signIn(c, deps, userId, "recovery") : unauthorized(c);
  });
}

// The options step fixes the user so the passkey can be bound to a real id and may be repeated
// after a cancelled prompt; only a registered passkey in verify finishes the code.
function enrollRoutes(app: Hono, deps: AuthDeps): void {
  const { db, rp } = deps;
  app.post("/enroll/:code/options", async (c) => {
    const body = await parseBody(c, enrollOptionsBody);
    if (!body) return invalidBody(c);
    const userId = redeemEnrollment(db, c.req.param("code"), body);
    if (!userId) return c.json({ error: "enrollment code is not valid" }, 400);
    return c.json({ ...(await registrationOptions(db, rp, userId)), userId });
  });
  app.post("/enroll/:code/verify", async (c) => {
    const body = await parseBody(c, enrollVerifyBody);
    if (!body) return invalidBody(c);
    // Without this the route would register a passkey for any user id, enrollment or not.
    if (enrollmentUser(db, c.req.param("code")) !== body.userId) {
      return c.json({ error: "enrollment code is not valid" }, 400);
    }
    const code = c.req.param("code");
    if (!claimEnrollment(db, code)) return c.json({ error: "enrollment already in progress" }, 409);
    const result = await finishRegistration(
      db,
      rp,
      body.userId,
      body.challengeId,
      body.response as RegistrationResponseJSON,
      body.name,
    );
    if (!result.ok) {
      releaseEnrollment(db, code);
      return c.json({ error: result.reason }, 400);
    }
    completeEnrollment(db, code);
    return signIn(c, deps, body.userId, "enroll", {
      recoveryCodes: newRecoveryCodes(db, body.userId),
    });
  });
}

// Everything here works without a session, so it is mounted ahead of the session middleware.
export function publicAuthRoutes(deps: AuthDeps): Hono {
  const app = new Hono();
  const limiter = rateLimit(ATTEMPTS_PER_MINUTE, 60_000, deps.trustProxy);
  for (const path of [
    "/login/*",
    "/email/*",
    "/recovery",
    "/enroll/*",
    "/mobile/enroll/*",
    "/mobile/pair/options",
    "/mobile/pair/verify",
    "/mobile/cloudflare/*",
    "/cloudflare/login",
    "/cloudflare/start",
    "/oidc/callback",
    "/oidc/:id/start",
  ])
    app.use(path, limiter);
  loginRoutes(app, deps);
  enrollRoutes(app, deps);
  mobilePublicRoutes(app, deps);
  cloudflarePublicRoutes(app, {
    db: deps.db,
    rp: deps.rp,
    openEmailSession: (c, userId) => openSession(c, deps, userId, "email"),
  });
  // An OIDC login opens the same kind of session as an email code: it proves the address, not a
  // passkey, so it never unlocks step-up.
  oidcPublicRoutes(app, {
    db: deps.db,
    home: deps.home,
    origin: deps.rp.origin,
    login: (c, userId, desktopRequestId) => {
      if (!openSession(c, deps, userId, "email")) return c.json({ error: "unauthorized" }, 401);
      const resume =
        desktopRequestId && pendingDesktopDescription(deps.db, deps.rp.origin, desktopRequestId);
      return c.redirect(resume ? `/#/desktop/authorize/${desktopRequestId}` : "/");
    },
  });
  return app;
}
