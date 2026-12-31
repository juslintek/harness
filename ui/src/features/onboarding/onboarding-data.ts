import { z } from "zod";

export type PlatformKey = "macos" | "linux" | "windows" | "android" | "ios";

export interface PlatformGuideItem {
  platform: PlatformKey;
  label: string;
  role: "full_server" | "control_plane" | "foreground_hub";
  summary: string;
  installCommand: string;
  serviceCommand: string;
  notes: string[];
}

export const onboardingCompleteResultSchema = z.object({
  ok: z.literal(true),
  origin: z.string(),
  tunnel: z.object({
    running: z.string().nullable(),
    origin: z.string().nullable(),
  }),
  mobilePair: z
    .object({
      code: z.string(),
      expiresAt: z.number(),
      uri: z.string(),
    })
    .optional(),
});

export const DEFAULT_GUIDES: PlatformGuideItem[] = [
  {
    platform: "macos",
    label: "macOS Service (launchd)",
    role: "full_server",
    summary: "Runs the full Harness control plane and sandbox-exec agent workers as a LaunchAgent.",
    installCommand:
      "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
    serviceCommand: "harness service install --port 4100",
    notes: [
      "Built-in macOS sandbox-exec (srt) isolates every agent worktree.",
      "Installs ~/Library/LaunchAgents/dev.harness.server.plist.",
    ],
  },
  {
    platform: "linux",
    label: "Linux Service (systemd)",
    role: "full_server",
    summary:
      "Runs the full Harness control plane and bubblewrap agent workers as a systemd user unit.",
    installCommand:
      "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
    serviceCommand: "harness service install --port 4100",
    notes: [
      "Requires bubblewrap (bwrap), socat, and ripgrep (rg) for sandboxed agent runs.",
      "Installs ~/.config/systemd/user/harness.service.",
    ],
  },
  {
    platform: "windows",
    label: "Windows (WSL2)",
    role: "control_plane",
    summary: "Run both commands inside a WSL2 Linux distribution with systemd enabled.",
    installCommand:
      "curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh",
    serviceCommand: "~/.local/bin/harness service install --port 4100",
    notes: [
      "Use the Linux installer inside WSL2. There is no native Windows server download.",
      "Use a paired Linux or macOS worker for sandboxed agent runs.",
    ],
  },
  {
    platform: "android",
    label: "Android APK (Control-Plane Hub)",
    role: "control_plane",
    summary: "Hosts the Harness control-plane hub inside an Android Foreground Service.",
    installCommand:
      "Download harness-android-debug.apk from https://github.com/juslintek/harness/releases/latest",
    serviceCommand: "Open Harness app -> Host server on this Android device",
    notes: [
      "Serves board, chat, memory, and client pairing over LAN or Tailscale.",
      "Coding agent CLIs execute on paired macOS/Linux peers (Android has no bubblewrap).",
    ],
  },
  {
    platform: "ios",
    label: "iOS App (Remote Setup + Foreground Hub)",
    role: "foreground_hub",
    summary:
      "Provisions/connects to a remote server, or runs a foreground-only local hub on iPhone/iPad.",
    installCommand:
      "On a Mac, run xcodegen generate in the ios directory. Open Harness.xcodeproj in Xcode, select your signing team and run on your device. The release IPA is unsigned.",
    serviceCommand:
      "Open Harness app -> Onboarding Wizard -> Start Local Hub or Set Up Remote Host",
    notes: [
      "iOS suspends background TCP servers and forbids local claude/codex subprocesses.",
      "Recommended: use the iOS wizard to set up a Mac, Linux, Windows, or Android host and scan its QR code.",
    ],
  },
];
