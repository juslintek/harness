# Harness

Self-hosted control plane for running multiple LLM coding agents (`claude`, `codex`) in sandboxed git worktrees, coordinating their work on a Kanban board and team chat, and keeping an OS-level guard and human approval gate between agents and your machine.

## Screenshots

### Web UI (`ui/`)

| Now (Home) | Kanban Board |
| :---: | :---: |
| ![Now](screenshots/onboarding/now.png) | ![Board](screenshots/onboarding/board.png) |

| Approvals | Runs |
| :---: | :---: |
| ![Approvals](screenshots/onboarding/approvals.png) | ![Runs](screenshots/onboarding/runs.png) |

| Chat | Memory |
| :---: | :---: |
| ![Chat](screenshots/onboarding/chat.png) | ![Memory](screenshots/onboarding/memory.png) |

<details>
<summary>Sign-in & Native Mobile (iOS / Android)</summary>

| Web Sign-in | iOS (Dark) | Android (Dark) |
| :---: | :---: | :---: |
| ![Sign-in](screenshots/onboarding/login.png) | ![iOS](screenshots/mobile/ios-dark.png) | ![Android](screenshots/mobile/android-dark.png) |

</details>

## How Harness differs from other agent harnesses

Most coding agent harnesses are either single-user CLI/IDE wrappers (running with your full shell permissions) or cloud-hosted sandboxes where your code and keys leave your infrastructure. Harness sits in between:

- **OS-level sandboxing + isolated worktrees**: Every run executes inside `@anthropic-ai/sandbox-runtime` (`srt` / macOS `sandbox-exec` / Linux `bubblewrap`) in its own git worktree. `~/.ssh`, `secrets.json`, and agent account credential directories are denied at the OS boundary.
- **Human-in-the-loop Guard + Passkey step-up**: Risky actions (`git push`, destructive commands, exfiltration flags) pause the run and require an explicit human approval. Approving actions, deploying, pairing peers, and self-updating require a WebAuthn passkey touch within the last 5 minutes (step-up auth).
- **Multi-runtime & multi-account ACP**: Drives both `@agentclientprotocol/claude-agent-acp` and `@agentclientprotocol/codex-acp` over the Agent Client Protocol (ACP), with per-runtime multi-account management, probing, and routing.
- **Team & org workspace**: Multi-org RBAC, projects, Kanban board with dependencies and checkout leases, team/project/DM chat with `@agent` mentions, budgets/provider quotas, and an agent hiring/review workflow.
- **Scoped Markdown Memory**: File-backed notes scoped to global, org, project, or agent, with automatic secret redaction, optimistic concurrency checks, and write-log revert.
- **Built-in Federation, Deploy & Self-Update**: Ed25519-signed peer-to-peer federation for sharing projects across instances (without replicating credentials/keys), human-approved SSH/Tailscale deployment with SHA-256 verification and `systemd`/`launchd` unit generation, and scratch-verified self-updating.

## Repository layout

| Directory | Description | Status |
| :--- | :--- | :--- |
| `code/` | Core Bun/TypeScript server, SQLite migrations, Guard, MCP server, ACP runtime manager, and embedded legacy Preact UI (`code/src/web`) | Active / Primary |
| `ui/` | Redesigned SolidJS web frontend + Playwright e2e suite | Active / Primary UI |
| `ios/` | Native SwiftUI iOS client (`Harness.xcodeproj` via `xcodegen`) | Built & tested in CI |
| `android/` | Native Kotlin/Gradle Android client | Built & tested in CI |
| `desktop/macos/` | Native SwiftUI macOS shell | Partial (board, chat, runs and approvals; signing and passkey/OIDC sign-in remain open) |
| `desktop/dotnet/` | Shared C# client (`Harness.Core`) for future Windows/Linux desktop apps | Core client only |
| `zig/` | Zig 0.17.0 port of the server | Partial port (core + select slices; most subcommands stubbed) |
| `tools/push-relay/` | Push notification relay for mobile clients | Active |
| `contract/` | Shared API route, error, schema, and MCP tool contracts | Active |
| `docs/` | Setup and distribution/federation documentation | Active |

## Quick start (Onboarding)

### Prerequisites

- [Bun](https://bun.sh) 1.4 or newer
- `git`
- macOS (`sandbox-exec`, built-in) or Linux (`bubblewrap`) for `srt` sandboxing
- Agent CLIs (`claude` and/or `codex`) logged in on the host if you want to run real agent sessions

### 1. Install dependencies

From the repository root:

```sh
(cd code && bun install --frozen-lockfile)
(cd ui && bun install --frozen-lockfile && bun run build)
```

### 2. Run the server + UI

**Option A: Single-server mode (recommended for local use)**

From the repository root, point the server at the built SolidJS UI in `ui/dist`:

```sh
(cd code && HARNESS_UI_DIST=../ui/dist bun run dev)
```

Open `http://localhost:4100`.

**Option B: Frontend dev mode (hot reload on `:5173`)**

Run the backend and Vite dev server in two terminals:

```sh
# Terminal 1 (from ui/)
bun run dev:server   # starts server on :4100 with HARNESS_ORIGIN=http://localhost:5173

# Terminal 2 (from ui/)
bun run dev          # Vite on :5173, proxies /api, /ws, and /mcp
```

Open `http://localhost:5173`.

### 3. First-run enrollment

On first boot with an empty database, the server prints a one-time enrollment link (valid for 24 hours) to stdout. Open that link in your browser to create the first instance admin account and register a passkey.

To enable email sign-in, configure **Email (SMTP)** in Integrations. Use TLS or STARTTLS for a remote relay. If SMTP is unconfigured and `NODE_ENV=development` is set explicitly, the server writes sign-in codes to its console.

### Configuration

| Variable | Default | Description |
| :--- | :--- | :--- |
| `HARNESS_HOME` | `~/.harness` | Data directory (SQLite DB, logs, memory notes, worktrees) |
| `HARNESS_PORT` | `4100` | HTTP/WebSocket port |
| `HARNESS_HOST` | `127.0.0.1` | Bind address |
| `HARNESS_ORIGIN` | `http://localhost:<port>` | Browser origin and WebAuthn passkey relying party |
| `HARNESS_UI_DIST` | *(auto / unset)* | Path to built `ui/dist`; packaged releases auto-detect `ui/` beside the binary or under `../share/harness/ui`, falling back to the legacy embedded Preact UI at `/_app` |
| `HARNESS_SHARE_DIR` | *(auto / unset)* | Override for the packaged assets directory (`ui/`, `adapters/`, `vendor/`) when installed outside `<bin>/../share/harness` |
| `HARNESS_TRUST_PROXY` | `false` | Set `true` behind a reverse proxy setting `X-Forwarded-For` |
| `HARNESS_PROGRESSIVE_DISCOVERY` | *(unset)* | Set to `1` for launched Bun backend agents to start with the discovery tools |

### Agent tool and skill discovery

The authenticated Bun run endpoint `/mcp?discovery=progressive` starts with five tools. Use `search_tools` with task keywords, `describe_tool` with the exact selected name, then `call_tool` with that name and a JSON object string in `arguments_json`. Calls use the run token's existing scopes and input validation. The default `/mcp` endpoint lists the full tool catalog.

For `search_skills` and `read_skill`, install skills under `$HARNESS_HOME/skills/<name>/SKILL.md`. Add YAML frontmatter with `name` matching the directory's lowercase hyphenated name, `description`, and optional `keywords`. Search returns names and descriptions. Read loads one selected skill body. Install skills whose contents can be shared with authenticated agent runs.

## Building & Distribution

### Installing from Releases (Linux / macOS)

Linux and macOS (`x64` / `arm64`):

```sh
curl -fsSL https://github.com/juslintek/harness/releases/latest/download/install.sh | sh
harness serve
```

By default, `install.sh` downloads `harness-<os>-<arch>.tar.gz`, verifies its SHA-256 checksum, installs the standalone TypeScript/Bun `harness` binary (with built-in `srt` sandbox and `guard-hook` subcommands) to `~/.local/bin/harness`, and installs the built SolidJS UI (`ui/`), bundled ACP adapters (`adapters/`), and Linux seccomp helper (`vendor/`) to `~/.local/share/harness/`. Set `HARNESS_BACKEND=zig` only if you want to try the incomplete Zig preview instead.

Release tags (`v*`) build via [`.github/workflows/release.yml`](.github/workflows/release.yml):
- `harness-<os>-<arch>.tar.gz` (`linux-x64`, `linux-arm64`, `darwin-x64`, `darwin-arm64`): default full-featured TypeScript/Bun release bundling `harness`, `ui/` (`ui/dist`), bundled ACP adapters (`adapters/`), and on Linux `vendor/seccomp/<arch>/apply-seccomp`
- `harness-zig-<os>-<arch>.tar.gz` (`linux-x64`, `linux-arm64`, `darwin-x64`, `darwin-arm64`): Zig preview archive bundling `harness`, `harness-hook`, and `ui/`
- `Harness-macos-universal.dmg`: macOS SwiftUI app preview bundling the universal Zig backend and `ui/` resources
- `harness-android-debug.apk` & `harness-android-release-unsigned.apk`
- `harness-ios-unsigned.ipa` & `harness-ios-simulator.app.zip`

### Building from source

Build a standalone binary or full release tarball for `darwin-arm64`, `darwin-x64`, `linux-x64`, or `linux-arm64`:

```sh
# Build the SolidJS UI first if packaging a release tarball
(cd ui && bun install --frozen-lockfile && bun run build)

cd code
bun run build                                                # single binary -> code/dist/harness-<target>
bun scripts/build.ts --package                               # tarball + sha256 -> code/dist/harness-<target>.tar.gz
bun scripts/build.ts --target linux-x64 --out /tmp/out --package
```

See [docs/distribution.md](docs/distribution.md) for SSH/Tailscale deployment, Ed25519 peer pairing, project sharing, and self-updating, and [docs/accounts.md](docs/accounts.md) for multi-account management, quota-aware routing, and failover.

### Known gaps before public distribution

1. **Zig backend preview and sandboxing**: [zig/src/http/routes.zig](zig/src/http/routes.zig) includes project-scoped board reads, task create/edit/comments, committed task effects, and asynchronous triage estimates. Focused TypeScript/Zig conformance covers those board scenarios. The last route inventory recorded 55 handlers and 143 of 195 contract routes missing before these slices; those totals have not been recalculated. Zig run launch still needs wiring for the new SRT and checkout helpers, so `POST /api/runs` returns `503 sandbox unavailable` outside `HARNESS_TEST=1`; use the default TypeScript/Bun release for full functionality.
2. **Unsigned desktop/mobile & incomplete secondary ports**: Android release APKs, iOS IPAs, and macOS `.app`/`.dmg` builds (which still bundle the Zig preview backend) are unsigned/unnotarized in CI; `desktop/macos/` has native runs and approvals but still needs passkey/OIDC sign-in; `desktop/dotnet/` has a native authenticated workspace with task create, field editing, subtask, move, comment, checkout release, dependency controls, and one-shot realtime updates with visible fallback refresh. Passkey/OIDC sign-in remains open.
3. **Host prerequisites for live runs**: On Linux, sandboxed agent runs require `bubblewrap` (`bwrap`), `socat`, and `rg` (`ripgrep`) installed on the host. Live `claude` / `codex` runs require the corresponding vendor CLI logged in on the host.

## Verification & Tests

From the repository root:

```sh
# Backend: lint, typecheck, unit/integration tests, knip, depcruise, jscpd, file-size check
(cd code && bun run check)

# Conformance suite
(cd code && HARNESS_TARGET=ts bun run conformance)

# Web UI: lint, typecheck, unit tests, production build, Playwright e2e
(cd ui && bun run check && bun run e2e)
```
