import { z } from "zod";

type ServerPlatform = "macos" | "linux" | "windows" | "android" | "ios";

const serverPlatformSchema: z.ZodType<ServerPlatform> = z.enum([
  "macos",
  "linux",
  "windows",
  "android",
  "ios",
]);

export interface OnboardingStatus {
  initialized: boolean;
  hasUsers: boolean;
  instanceId: string;
  version: string;
  platform: string;
  origin: string;
  tunnel: {
    running: string | null;
    origin: string | null;
  };
  cloudflareAccessEnabled: boolean;
  oidcProviderCount: number;
}

export const onboardingStatusSchema: z.ZodType<OnboardingStatus> = z.object({
  initialized: z.boolean(),
  hasUsers: z.boolean(),
  instanceId: z.string(),
  version: z.string(),
  platform: z.string(),
  origin: z.string(),
  tunnel: z.object({
    running: z.string().nullable(),
    origin: z.string().nullable(),
  }),
  cloudflareAccessEnabled: z.boolean(),
  oidcProviderCount: z.number().int().nonnegative(),
});

export interface PlatformInstallGuide {
  platform: ServerPlatform;
  label: string;
  role: "full_server" | "control_plane" | "foreground_hub";
  summary: string;
  installCommand: string;
  serviceCommand: string;
  notes: string[];
}

const platformInstallGuideSchema: z.ZodType<PlatformInstallGuide> = z.object({
  platform: serverPlatformSchema,
  label: z.string(),
  role: z.enum(["full_server", "control_plane", "foreground_hub"]),
  summary: z.string(),
  installCommand: z.string(),
  serviceCommand: z.string(),
  notes: z.array(z.string()),
});

export interface OnboardingGuides {
  origin: string;
  instanceId: string;
  guides: PlatformInstallGuide[];
}

export const onboardingGuidesSchema: z.ZodType<OnboardingGuides> = z.object({
  origin: z.string(),
  instanceId: z.string(),
  guides: z.array(platformInstallGuideSchema),
});

export interface OnboardingCompleteBody {
  tunnelProvider?: "tailscale-serve" | "tailscale-funnel" | "cloudflare" | undefined;
  tunnelHostname?: string | undefined;
  startTunnel?: boolean | undefined;
  confirmPublic?: boolean | undefined;
  generateMobilePair?: boolean | undefined;
}

export const onboardingCompleteBodySchema: z.ZodType<OnboardingCompleteBody> = z.object({
  tunnelProvider: z.enum(["tailscale-serve", "tailscale-funnel", "cloudflare"]).optional(),
  tunnelHostname: z.string().max(253).optional(),
  startTunnel: z.boolean().optional(),
  confirmPublic: z.boolean().optional(),
  generateMobilePair: z.boolean().optional(),
});
