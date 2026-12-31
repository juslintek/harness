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
import { hostnameSchema, readTunnelConfig, type Tunnel, writeTunnelConfig } from "../tunnel/api";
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

function validateTunnel(body: OnboardingCompleteBody): TunnelOutcome {
  if (!body.tunnelHostname && body.tunnelProvider !== "cloudflare") {
    return { ok: false, status: 400, error: "hostname required" };
  }
  if (
    body.startTunnel &&
    body.tunnelProvider !== "tailscale-serve" &&
    body.confirmPublic !== true
  ) {
    return {
      ok: false,
      status: 400,
      error: "confirmPublic required: this exposes the instance to the internet",
    };
  }
  const host = hostnameSchema.safeParse(body.tunnelHostname);
  if (body.tunnelHostname && !host.success)
    return { ok: false, status: 400, error: "invalid hostname" };
  return { ok: true, origin: host.success ? `https://${host.data}` : null, running: null };
}

async function applyTunnelSetup(
  deps: OnboardingRouteDeps,
  body: OnboardingCompleteBody,
): Promise<TunnelOutcome> {
  const origin: string | null =
    deps.tunnel?.origin() ?? readTunnelConfig(deps.home)?.origin ?? null;
  const running: string | null = deps.tunnel?.running() ?? null;
  const provider = body.tunnelProvider;
  if (!provider) return { ok: true, origin, running };
  if (deps.tunnel?.busy()) {
    return { ok: false, status: 409, error: "stop the tunnel before changing its setup" };
  }
  const validated = validateTunnel(body);
  if (!validated.ok) return validated;
  return configureTunnel(deps, provider, validated.origin, body.startTunnel === true);
}

async function configureTunnel(
  deps: OnboardingRouteDeps,
  provider: NonNullable<OnboardingCompleteBody["tunnelProvider"]>,
  origin: string | null,
  launch: boolean,
): Promise<TunnelOutcome> {
  if (!launch || !deps.tunnel) {
    writeTunnelConfig(deps.home, { provider, ...(origin ? { origin } : {}) });
    return { ok: true, origin, running: null };
  }
  const res = await deps.tunnel.start(provider, origin ?? undefined);
  if (!res.ok) return { ok: false, status: res.status, error: res.error };
  if (provider !== "cloudflare" && origin) {
    try {
      writeTunnelConfig(deps.home, { provider, origin });
    } catch {
      const stopped = await deps.tunnel.stop();
      if (!stopped.ok) return stopped;
      return { ok: false, status: 502, error: "tunnel setup could not be saved" };
    }
  }
  return { ok: true, origin: res.origin ?? origin, running: provider };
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
