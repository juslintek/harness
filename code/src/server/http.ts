import type { Database } from "bun:sqlite";
import { Hono } from "hono";
import { secureHeaders } from "hono/secure-headers";
import { type Health, healthSchema } from "../shared/health";
import { searchQuerySchema, usageQuerySchema } from "../shared/query";
import { quotaBodySchema } from "../shared/router";
import { agentRoutes } from "./features/agents/routes";
import {
  hostGuard,
  mutationOriginGuard,
  originGuard,
  type Rp,
  requireInstanceAdmin,
  sessionMiddleware,
} from "./features/auth/api";
import { desktopAuthRoutes, desktopResponsePolicy } from "./features/auth/desktop-routes";
import { publicAuthRoutes } from "./features/auth/routes";
import { accountRoutes } from "./features/auth/routes-account";
import { boardRoutes } from "./features/board/routes";
import { bridgeRoutes } from "./features/bridge/api";
import { budgetsRoutes } from "./features/budgets/routes";
import { chatRoutes } from "./features/chat/routes";
import { deployRoutes } from "./features/deploy/api";
import { federationRoutes, peerRoutes } from "./features/federation/api";
import { approvalRoutes } from "./features/guard/routes";
import { wakeRoutes } from "./features/heartbeat/routes";
import { hiringRoutes } from "./features/hiring/routes";
import { integrationRoutes } from "./features/integrations/api";
import { searchEvents } from "./features/logs/api";
import { logsRoutes } from "./features/logs/routes";
import { memoryRoutes } from "./features/memory/routes";
import { notifyRoutes } from "./features/notify/api";
import { grantRoutes } from "./features/oauth/api";
import { getOnboardingStatus } from "./features/onboarding/api";
import { onboardingAdminRoutes } from "./features/onboarding/routes";
import { orgRoutes } from "./features/orgs/routes";
import { harnessPolicyRoutes, policiesRoutes } from "./features/policies/routes";
import { profilesRoutes } from "./features/profiles/routes";
import { routerRoutes } from "./features/router/routes";
import { type RunDeps, refreshAcpModels } from "./features/runtimes/api";
import { toolJobCallbackRoutes } from "./features/runtimes/job-callback-routes";
import { haltRoutes, runRoutes } from "./features/runtimes/routes";
import { selfupdateRoutes } from "./features/selfupdate/api";
import { trackingRoutes } from "./features/tracking/routes";
import { createTunnel, type Tunnel, tunnelRoutes } from "./features/tunnel/api";
import { probeQuota, recordQuota, usageEfficiency, usageSummary } from "./features/usage/api";
import { guardHook, mountMcp, mountOauth } from "./http-mount";
import { wsUpgrade } from "./realtime";
import { parseBody } from "./route-kit";

// Applied by Bun.serve before any handler runs, so it also covers /mcp and the guard hook.
export const MAX_REQUEST_BODY_BYTES: number = 1024 * 1024;

export interface AppDeps {
  db: Database;
  home: string;
  port: number;
  rp: Rp;
  trustProxy?: boolean;
  deliverEmailCode?: (email: string, code: string) => void | Promise<void>;
  instanceId: string;
  version: string;
  runDeps?: RunDeps;
  // Owned by the caller when it must stop the child process on shutdown.
  tunnel?: Tunnel;
}

function adminRoutes(deps: AppDeps): Hono {
  const { db } = deps;
  const runDeps = deps.runDeps ?? { home: deps.home, port: deps.port };
  const app = new Hono();
  for (const path of [
    "/runs",
    "/halt",
    "/agents",
    "/search",
    "/usage",
    "/quota",
    "/router",
    "/policies",
    "/tunnel",
    "/integrations",
  ]) {
    app.use(`${path}/*`, requireInstanceAdmin);
  }
  app.route("/runs", runRoutes(db, runDeps));
  app.route("/approvals", approvalRoutes(db, deps.home));
  app.route("/halt", haltRoutes(db));
  app.route(
    "/tunnel",
    tunnelRoutes(deps.tunnel ?? createTunnel({ home: deps.home, port: deps.port }), deps.home),
  );
  app.route("/integrations", integrationRoutes(db, deps.home, deps.port));
  app.route("/router", routerRoutes(db));
  app.route("/policies", harnessPolicyRoutes(db));
  app.route(
    "/agents",
    agentRoutes(db, { listAcp: (spec) => refreshAcpModels(runDeps, spec) }, deps.home),
  );
  app.get("/search", (c) => {
    const query = searchQuerySchema.safeParse(c.req.query());
    if (!query.success) return c.json({ error: "invalid query" }, 400);
    return c.json(searchEvents(db, query.data.q));
  });
  app.get("/usage", (c) => {
    const query = usageQuerySchema.safeParse(c.req.query());
    if (!query.success) return c.json({ error: "invalid query" }, 400);
    return c.json(usageSummary(db, query.data.by, query.data.since));
  });
  app.get("/usage/efficiency", (c) => {
    const query = usageQuerySchema.pick({ since: true }).safeParse(c.req.query());
    if (!query.success) return c.json({ error: "invalid query" }, 400);
    return c.json(usageEfficiency(db, query.data.since));
  });
  app.get("/quota", async (c) => c.json(await probeQuota(db)));
  app.post("/quota", async (c) => {
    const body = await parseBody(c, quotaBodySchema);
    if (body instanceof Response) return body;
    recordQuota(db, { ...body, resetsAt: body.resetsAt ?? null, source: "manual" });
    return c.json({ ok: true });
  });
  return app;
}

function mountSessionRoutes(app: Hono, deps: AppDeps): void {
  const { db } = deps;
  app.use("/api/*", sessionMiddleware(db, deps.rp.origin));
  app.route("/api/auth", accountRoutes(db, deps.rp, deps.home));
  app.route(
    "/api/onboarding",
    onboardingAdminRoutes({
      db,
      home: deps.home,
      instanceId: deps.instanceId,
      origin: deps.rp.origin,
      ...(deps.tunnel ? { tunnel: deps.tunnel } : {}),
    }),
  );
  app.route("/api", orgRoutes({ db, origin: deps.rp.origin }));
  app.route("/api", boardRoutes(db));
  app.route("/api", chatRoutes(db));
  app.route("/api", wakeRoutes(db));
  app.route("/api", profilesRoutes(db));
  app.route("/api", policiesRoutes(db));
  app.route("/api", hiringRoutes(db));
  app.route("/api", budgetsRoutes(db));
  app.route("/api", trackingRoutes(db));
  app.route("/api", memoryRoutes(db, deps.home));
  app.route("/api", logsRoutes(db));
  app.route("/api/notify", notifyRoutes(db, deps.home));
  app.route("/api/bridge", bridgeRoutes(db));
  app.route("/api/federation", federationRoutes(db, { home: deps.home, ownUrl: deps.rp.origin }));
  app.route("/api/deploy", deployRoutes(db, { home: deps.home, ownUrl: deps.rp.origin }));
  app.route("/api/selfupdate", selfupdateRoutes(db, { home: deps.home, port: deps.port }));
  app.route("/api/oauth", grantRoutes(db, Date.now));
  app.route("/api", adminRoutes(deps));
}

export function consoleEmailCode(email: string, code: string): void {
  if (process.env.NODE_ENV !== "development") {
    throw new Error("email code delivery unavailable: SMTP is not configured");
  }
  console.log(`email code for ${email}: ${code}`);
}

export function createApp(deps: AppDeps): Hono {
  const { db } = deps;
  const app = new Hono();
  app.use(secureHeaders());
  app.use("/api/auth/desktop/*", desktopResponsePolicy);
  // The browser entry on the loopback IP cannot sign in (WebAuthn refuses IP RP IDs), so send it on.
  app.get("/", (c, next) =>
    c.req.header("host") === `127.0.0.1:${deps.port}` ? c.redirect(deps.rp.origin) : next(),
  );
  app.use(hostGuard(deps.rp.origin, deps.port));
  app.get("/api/health", (c) => {
    const body: Health = healthSchema.parse({
      ok: true,
      instanceId: deps.instanceId,
      version: deps.version,
    });
    return c.json(body);
  });
  app.route("/tool-jobs", toolJobCallbackRoutes(db));
  app.get("/api/onboarding/status", (c) =>
    c.json(
      getOnboardingStatus({
        db,
        home: deps.home,
        instanceId: deps.instanceId,
        version: deps.version,
        origin: deps.rp.origin,
        ...(deps.tunnel ? { tunnel: deps.tunnel } : {}),
      }),
    ),
  );
  mountMcp(app, deps);
  app.route("/api/guard/hook", guardHook(db));
  mountOauth(app, deps);
  app.route("/api/auth/desktop", desktopAuthRoutes(deps));
  app.use("/api/*", mutationOriginGuard(deps.rp.origin));
  app.route(
    "/api/auth",
    publicAuthRoutes({
      db,
      rp: deps.rp,
      home: deps.home,
      ...(deps.trustProxy === undefined ? {} : { trustProxy: deps.trustProxy }),
      deliverEmailCode: deps.deliverEmailCode ?? consoleEmailCode,
    }),
  );
  app.route("/federation", peerRoutes(db, deps.home, deps.rp.origin));
  mountSessionRoutes(app, deps);
  app.use("/ws", sessionMiddleware(db), originGuard(deps.rp.origin));
  app.get("/ws", wsUpgrade(db));
  return app;
}
