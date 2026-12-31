import type { Database } from "bun:sqlite";
import { Hono } from "hono";
import { cors } from "hono/cors";
import { z } from "zod";
import { mutationOriginGuard, type Rp, sessionMiddleware } from "./features/auth/api";
import { budgetGate } from "./features/budgets/api";
import { appendEvent } from "./features/logs/api";
import {
  localMcpHandler,
  type McpDeps,
  mcpHandler,
  remoteMcpHandler,
  verifyRunToken,
} from "./features/mcp/api";
import { consentRoutes, oauthPublicRoutes } from "./features/oauth/api";
import { addEstimate, taskTrackingFields } from "./features/tracking/api";

const hookBody = z.object({
  runId: z.string().min(1),
  verdict: z.enum(["allow", "ask", "deny"]),
  rule: z.string().max(200).nullable(),
  command: z.string().max(20000),
});

function bearer(header: string | undefined): string | null {
  return /^Bearer (\S+)$/.exec(header ?? "")?.[1] ?? null;
}

// The one /api route an agent may call: needs a run token scoped guard_hook, for its own run only.
export function guardHook(db: Database): Hono {
  const app = new Hono();
  app.post("/", async (c) => {
    const token = bearer(c.req.header("authorization"));
    const identity = token ? verifyRunToken(db, token) : null;
    if (!identity) return c.json({ error: "unauthorized" }, 401);
    if (!identity.scopes.includes("guard_hook")) return c.json({ error: "forbidden" }, 403);
    const body = hookBody.safeParse(await c.req.json().catch(() => null));
    if (!body.success) return c.json({ error: "invalid body" }, 400);
    if (body.data.runId !== identity.runId) return c.json({ error: "forbidden" }, 403);
    appendEvent(db, {
      kind: "guard",
      source: "hook",
      runId: body.data.runId,
      command: body.data.command,
      guardVerdict: body.data.verdict,
      ...(body.data.rule === null ? {} : { guardRule: body.data.rule }),
    });
    return c.json({ ok: true });
  });
  return app;
}

const trackingPort: McpDeps["tracking"] = {
  addEstimate,
  taskFields: taskTrackingFields,
  budgetState: (d, memberId) => budgetGate(d, memberId).state,
};

export function mountMcp(
  app: Hono,
  deps: { db: Database; home: string; port: number; rp: Rp },
): void {
  const mcp = mcpHandler(
    deps.db,
    {
      harnessHome: deps.home,
      tracking: trackingPort,
      onReport: (runId, text) =>
        appendEvent(deps.db, { kind: "message", source: "mcp", runId, body: text }),
    },
    deps.port,
  );
  app.all("/mcp", (c) => mcp(c.req.raw));
  const local = localMcpHandler(deps.db, { harnessHome: deps.home, tracking: trackingPort });
  app.all("/mcp/local", (c) => local(c.req.raw));
  // Not in LOOPBACK_PATHS: only the configured origin host reaches it. Bearer-token calls carry no
  // cookie, and mutationOriginGuard only covers /api.
  const remote = remoteMcpHandler(
    deps.db,
    { harnessHome: deps.home, tracking: trackingPort },
    deps.rp.origin,
  );
  app.use(
    "/mcp/remote",
    cors({
      origin: "*",
      allowMethods: ["POST", "OPTIONS"],
      allowHeaders: [
        "content-type",
        "authorization",
        "mcp-protocol-version",
        "mcp-session-id",
        "last-event-id",
      ],
      exposeHeaders: ["www-authenticate", "mcp-protocol-version", "mcp-session-id"],
    }),
  );
  app.all("/mcp/remote", (c) => remote(c.req.raw));
}

// Public: discovery, registration and the token endpoint carry no cookie, so no Origin check
// applies, but hostGuard above still does. Consent and deny act on the signed-in human's cookie,
// so they get the same Origin check as /api mutations.
export function mountOauth(app: Hono, deps: { db: Database; rp: Rp }): void {
  const { db } = deps;
  const oauth = { db, origin: deps.rp.origin };
  app.route("/", oauthPublicRoutes(oauth));
  for (const path of [
    "/oauth/consent",
    "/oauth/consent/options",
    "/oauth/consent/verify",
    "/oauth/deny",
  ]) {
    app.use(path, mutationOriginGuard(deps.rp.origin), sessionMiddleware(db, deps.rp.origin));
  }
  app.route("/oauth", consentRoutes(db, deps.rp.origin, deps.rp, Date.now));
}
