import type { Database } from "bun:sqlite";
import type { AuthenticationResponseJSON } from "@simplewebauthn/server";
import { type Context, Hono, type MiddlewareHandler } from "hono";
import { getCookie } from "hono/cookie";
import { assertionBody } from "../../../shared/auth";
import {
  desktopCreateBody,
  desktopEmptyBody,
  desktopRedeemBody,
  desktopRequestId,
  desktopStepUpBody,
} from "../../../shared/desktop-auth";
import { callbackRedirect } from "./desktop-decision-response";
import { denyDesktopAuthorization, redeemDesktopAuthorization } from "./desktop-redeem-repo";
import {
  approveDesktopAuthorization,
  bindDesktopChallenge,
  captureDesktopStepUpBinding,
  createDesktopAuthorization,
  desktopDecisionPurpose,
  pendingDesktopDescription,
  pruneDesktopAuthorizations,
} from "./desktop-repo";
import { type AuthEnv, SESSION_COOKIE, sessionMiddleware, setSessionCookie } from "./middleware";
import type { Rp } from "./passkeys";
import { stepUpOptions, verifyStepUpAssertion } from "./passkeys";
import { rateLimit } from "./rate-limit";
import { parseBody } from "./routes-common";
import { sessionFromToken } from "./sessions";

interface DesktopAuthDeps {
  db: Database;
  rp: Rp;
  trustProxy?: boolean;
}

const WINDOW_MS = 60_000;
const MAX_REQUEST_ID_LENGTH = 43;

export const desktopResponsePolicy: MiddlewareHandler = async (c, next) => {
  c.header("Cache-Control", "no-store");
  c.header("Referrer-Policy", "no-referrer");
  await next();
};

function postOriginGuard(origin: string): MiddlewareHandler {
  return async function desktopPostOriginGuard(c, next) {
    if (c.req.header("authorization") !== undefined || c.req.header("origin") !== origin) {
      return c.json({ error: "forbidden" }, 403);
    }
    await next();
  };
}

function cookiePresent(c: Context): boolean {
  return (c.req.header("cookie") ?? "").split(";").some((part) => {
    const separator = part.indexOf("=");
    const name = (separator < 0 ? part : part.slice(0, separator)).trim();
    return name === SESSION_COOKIE;
  });
}

function unavailable(c: Context): Response {
  return c.json({ error: "not_found" }, 404);
}

async function emptyBodyRequestId(c: Context<AuthEnv>): Promise<string | Response> {
  if (!(await parseBody(c, desktopEmptyBody))) return c.json({ error: "invalid_body" }, 400);
  const requestId = c.req.param("id");
  return requestId !== undefined && desktopRequestId.safeParse(requestId).success
    ? requestId
    : unavailable(c);
}

function storeError(
  c: Context,
  error: string,
  options: { invalidInput?: "body" | "conflict"; existingSession?: "forbidden" | "grant" } = {},
): Response {
  if (
    error === "forbidden" ||
    (error === "existing_session" && options.existingSession !== "grant")
  ) {
    return c.json({ error: "forbidden" }, 403);
  }
  if (error === "unavailable") return unavailable(c);
  if (error === "conflict" || (error === "invalid_input" && options.invalidInput === "conflict")) {
    return c.json({ error: "conflict" }, 409);
  }
  if (error === "capacity") {
    c.header("Retry-After", "60");
    return c.json({ error: "rate_limited" }, 429);
  }
  if (error === "existing_session" && options.existingSession === "grant") {
    return c.json({ error: "invalid_grant" }, 400);
  }
  return c.json({ error: "invalid_body" }, 400);
}

function registerCreateRoute(app: Hono<AuthEnv>, deps: DesktopAuthDeps): void {
  app.post("/requests", async (c) => {
    const body = await parseBody(c, desktopCreateBody);
    if (!body) return c.json({ error: "invalid_body" }, 400);
    const cookie = getCookie(c, SESSION_COOKIE);
    if (body.purpose === "login" && cookiePresent(c)) return c.json({ error: "forbidden" }, 403);
    const target = cookie ? sessionFromToken(deps.db, cookie) : null;
    if (body.purpose === "step_up" && !target) return c.json({ error: "unauthorized" }, 401);
    const result = createDesktopAuthorization(
      deps.db,
      deps.rp.origin,
      body,
      body.purpose === "step_up"
        ? {
            nativeCookie: cookie as string,
            targetSessionId: (target as NonNullable<typeof target>).id,
          }
        : {},
    );
    return result.ok
      ? c.json(result.value, 201)
      : storeError(c, result.error, { existingSession: "forbidden" });
  });
}

function registerOptionsRoute(app: Hono<AuthEnv>, deps: DesktopAuthDeps): void {
  app.post("/requests/:id/passkey-options", async (c) => {
    const requestId = await emptyBodyRequestId(c);
    if (requestId instanceof Response) return requestId;
    const description = pendingDesktopDescription(deps.db, deps.rp.origin, requestId);
    if (!description) return unavailable(c);
    if (description.purpose !== "step_up") return c.json({ error: "forbidden" }, 403);
    const actor = c.get("actor");
    const options = await stepUpOptions(deps.db, deps.rp, actor.userId);
    const bound = bindDesktopChallenge(
      deps.db,
      deps.rp.origin,
      requestId,
      actor.id,
      options.challengeId,
    );
    return bound.ok ? c.json(options) : storeError(c, bound.error, { invalidInput: "conflict" });
  });
}

async function approveLogin(
  c: Context<AuthEnv>,
  deps: DesktopAuthDeps,
  requestId: string,
  actorId: string,
): Promise<Response> {
  const body = await parseBody(c, desktopEmptyBody);
  if (!body) return c.json({ error: "invalid_body" }, 400);
  const approved = approveDesktopAuthorization(deps.db, deps.rp.origin, requestId, actorId, null);
  return approved.ok
    ? callbackRedirect(c, approved.value)
    : storeError(c, approved.error, { invalidInput: "conflict" });
}

async function approveStepUp(
  c: Context<AuthEnv>,
  deps: DesktopAuthDeps,
  requestId: string,
  actorId: string,
): Promise<Response> {
  const body = await parseBody(c, desktopStepUpBody);
  if (!body) return c.json({ error: "invalid_body" }, 400);
  const assertion = assertionBody.safeParse(body);
  if (!assertion.success) return c.json({ error: "invalid_body" }, 400);
  const captured = captureDesktopStepUpBinding(deps.db, deps.rp.origin, requestId, actorId);
  if (!captured.ok) return storeError(c, captured.error, { invalidInput: "conflict" });
  if (captured.value.challengeId !== body.challengeId) return c.json({ error: "conflict" }, 409);
  const verified = await verifyStepUpAssertion(
    deps.db,
    deps.rp,
    captured.value.userId,
    captured.value.challengeId,
    assertion.data.response as AuthenticationResponseJSON,
  );
  if (!verified.ok) return c.json({ error: "step_up_failed" }, 401);
  const approved = approveDesktopAuthorization(deps.db, deps.rp.origin, requestId, actorId, {
    ...captured.value,
    verifiedAt: verified.verifiedAt,
  });
  return approved.ok
    ? callbackRedirect(c, approved.value)
    : storeError(c, approved.error, { invalidInput: "conflict" });
}

function registerApprovalRoutes(app: Hono<AuthEnv>, deps: DesktopAuthDeps): void {
  app.post("/requests/:id/approve", async (c) => {
    const requestId = c.req.param("id");
    if (!desktopRequestId.safeParse(requestId).success) return unavailable(c);
    const purpose = desktopDecisionPurpose(deps.db, deps.rp.origin, requestId, c.get("actor").id);
    if (purpose === "conflict") return storeError(c, "conflict");
    if (!purpose) return unavailable(c);
    if (purpose === "login") return approveLogin(c, deps, requestId, c.get("actor").id);
    return approveStepUp(c, deps, requestId, c.get("actor").id);
  });
}

function registerDenyRoute(app: Hono<AuthEnv>, deps: DesktopAuthDeps): void {
  app.post("/requests/:id/deny", async (c) => {
    const requestId = await emptyBodyRequestId(c);
    if (requestId instanceof Response) return requestId;
    const decision = desktopDecisionPurpose(deps.db, deps.rp.origin, requestId, c.get("actor").id);
    if (decision === "conflict") return storeError(c, decision);
    const denied = denyDesktopAuthorization(deps.db, deps.rp.origin, requestId, c.get("actor").id);
    return denied.ok
      ? callbackRedirect(c, denied.value)
      : storeError(c, denied.error, { invalidInput: "conflict" });
  });
}

function registerRedeemRoute(app: Hono<AuthEnv>, deps: DesktopAuthDeps): void {
  app.post("/redeem", async (c) => {
    const body = await parseBody(c, desktopRedeemBody);
    if (!body) return c.json({ error: "invalid_grant" }, 400);
    const cookie = getCookie(c, SESSION_COOKIE) ?? null;
    const result = redeemDesktopAuthorization(
      deps.db,
      deps.rp.origin,
      body,
      cookie,
      c.req.header("user-agent")?.slice(0, 200) ?? null,
    );
    if (!result.ok) return c.json({ error: "invalid_grant" }, 400);
    if (result.value.cookie) {
      setSessionCookie(c, deps.rp.origin, result.value.cookie);
    }
    return c.json({ ok: true });
  });
}

export function desktopAuthRoutes(deps: DesktopAuthDeps): Hono<AuthEnv> {
  const app = new Hono<AuthEnv>();
  const createLimit = rateLimit(10, WINDOW_MS, deps.trustProxy, "rate_limited");
  const redeemLimit = rateLimit(10, WINDOW_MS, deps.trustProxy, "rate_limited");
  const decisionLimit = rateLimit(10, WINDOW_MS, deps.trustProxy, "rate_limited");
  const descriptionLimit = rateLimit(30, WINDOW_MS, deps.trustProxy, "rate_limited");

  app.use("*", desktopResponsePolicy);
  app.use("/requests", postOriginGuard(deps.rp.origin), createLimit);
  app.use("/redeem", postOriginGuard(deps.rp.origin), redeemLimit);
  app.use("/requests/:id", descriptionLimit);
  for (const path of [
    "/requests/:id/passkey-options",
    "/requests/:id/approve",
    "/requests/:id/deny",
  ]) {
    app.use(
      path,
      postOriginGuard(deps.rp.origin),
      decisionLimit,
      sessionMiddleware(deps.db, deps.rp.origin),
      async function desktopBrowserSessionPrecondition(c, next) {
        const browserSessionId = c.req.header("x-harness-browser-session");
        if (
          (c.req.header("accept") === "application/json" || browserSessionId !== undefined) &&
          browserSessionId !== c.get("actor").id
        ) {
          return c.json({ error: "forbidden" }, 403);
        }
        await next();
      },
    );
  }
  registerCreateRoute(app, deps);

  app.get("/requests/:id", (c) => {
    const requestId = c.req.param("id");
    if (
      requestId.length > MAX_REQUEST_ID_LENGTH ||
      !desktopRequestId.safeParse(requestId).success
    ) {
      return unavailable(c);
    }
    const requestOrigin = c.req.header("origin");
    if (requestOrigin !== undefined && requestOrigin !== deps.rp.origin) {
      return unavailable(c);
    }
    const description = pendingDesktopDescription(deps.db, deps.rp.origin, requestId);
    return description ? c.json(description) : unavailable(c);
  });

  registerOptionsRoute(app, deps);
  registerApprovalRoutes(app, deps);
  registerDenyRoute(app, deps);
  registerRedeemRoute(app, deps);

  return app;
}

export function startDesktopAuthorizationPruning(db: Database): () => void {
  pruneDesktopAuthorizations(db);
  const timer = setInterval(() => pruneDesktopAuthorizations(db), 60_000);
  timer.unref();
  return () => clearInterval(timer);
}
