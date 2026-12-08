import type { Database } from "bun:sqlite";
import type { OnboardingStatus } from "../../../shared/onboarding";
import { countUsers, isCloudflareAccessEnabled, listOidcProviders } from "../auth/api";
import { readTunnelConfig, type Tunnel } from "../tunnel/api";

export interface OnboardingStatusInput {
  db: Database;
  home: string;
  instanceId: string;
  version: string;
  origin: string;
  tunnel?: Tunnel;
}

export function getOnboardingStatus(input: OnboardingStatusInput): OnboardingStatus {
  const hasUsers = countUsers(input.db) > 0;
  const savedTunnel = readTunnelConfig(input.home);
  const running = input.tunnel?.running() ?? null;
  const tunnelOrigin = input.tunnel?.origin() ?? savedTunnel?.origin ?? null;
  const oidcProviderCount = listOidcProviders(input.db).filter((p) => p.enabled).length;
  return {
    initialized: hasUsers,
    hasUsers,
    instanceId: input.instanceId,
    version: input.version,
    platform: process.platform,
    origin: input.origin,
    tunnel: {
      running,
      origin: tunnelOrigin,
    },
    cloudflareAccessEnabled: isCloudflareAccessEnabled(input.db),
    oidcProviderCount,
  };
}
