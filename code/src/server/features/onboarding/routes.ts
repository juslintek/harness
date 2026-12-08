import type { Database } from "bun:sqlite";
import { Hono } from "hono";
import {
  type OnboardingCompleteBody,
  onboardingCompleteBodySchema,
} from "../../../shared/onboarding";
import { parseBody } from "../../route-kit";
import {
  type AuthEnv,
  createMobilePairCode,
  requireInstanceAdmin,
  requireStepUp,
} from "../auth/api";
import { readTunnelConfig, type Tunnel, writeTunnelConfig } from "../tunnel/api";
import { buildInstallGuides } from "./guides";

export interface OnboardingRouteDeps {
  db: Database;
  home: string;
  instanceId: string;
  origin: string;
  tunnel?: Tunnel;
}

type TunnelOutcome =
  | { ok: true; origin: string | null; running: string | null }
  | { ok: false; status: 400 | 409 | 502; error: string };

async function applyTunnelSetup(
  deps: OnboardingRouteDeps,
  body: OnboardingCompleteBody,
): Promise<TunnelOutcome> {
  let origin: string | null = deps.tunnel?.origin() ?? readTunnelConfig(deps.home)?.origin ?? null;
  let running: string | null = deps.tunnel?.running() ?? null;
  const provider = body.tunnelProvider;
  if (!provider) return { ok: true, origin, running };
  if (deps.tunnel?.busy() && body.startTunnel) {
    return { ok: false, status: 409, error: "stop the tunnel before changing its setup" };
  }
  if (!body.tunnelHostname && provider !== "cloudflare") {
    return { ok: false, status: 400, error: "hostname required" };
  }
  origin = body.tunnelHostname ? `https://${body.tunnelHostname}` : null;
  writeTunnelConfig(deps.home, { provider, ...(origin ? { origin } : {}) });
  if (!body.startTunnel || !deps.tunnel) return { ok: true, origin, running };
  if (provider !== "tailscale-serve" && body.confirmPublic !== true) {
    return {
      ok: false,
      status: 400,
      error: "confirmPublic required: this exposes the instance to the internet",
    };
  }
  const res = await deps.tunnel.start(provider);
  if (!res.ok) return { ok: false, status: res.status, error: res.error };
  running = provider;
  origin = res.origin ?? origin;
  return { ok: true, origin, running };
}

export function onboardingAdminRoutes(deps: OnboardingRouteDeps): Hono<AuthEnv> {
  const app = new Hono<AuthEnv>();
  app.use("*", requireInstanceAdmin);

  app.get("/guides", (c) =>
    c.json({
      origin: deps.origin,
      instanceId: deps.instanceId,
      guides: buildInstallGuides(),
    }),
  );

  app.post("/complete", requireStepUp, async (c) => {
    const body = await parseBody(c, onboardingCompleteBodySchema);
    if (body instanceof Response) return body;
    const tunnel = await applyTunnelSetup(deps, body);
    if (!tunnel.ok) return c.json({ error: tunnel.error }, tunnel.status);
    const pairOrigin = tunnel.origin ?? deps.origin;
    const pair = body.generateMobilePair
      ? createMobilePairCode(deps.db, c.get("actor").userId, pairOrigin)
      : null;
    return c.json({
      ok: true,
      origin: pairOrigin,
      tunnel: { running: tunnel.running, origin: tunnel.origin },
      ...(pair ? { mobilePair: pair } : {}),
    });
  });

  return app;
}
