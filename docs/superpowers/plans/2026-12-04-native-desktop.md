# Native Desktop Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver installable Windows and Linux native-widget clients for the existing Harness workflows.

**Architecture:** Extend the existing BCL-only `Harness.Core`; use Avalonia only in the desktop app. A concrete session owner manages the current client, cancellation and identity. Feature views use the same server contracts and authorization rules as the existing web and macOS clients.

**Tech Stack:** .NET 10; `Avalonia.Desktop` 12.2.1; `Avalonia.Themes.Fluent` 12.2.1; existing Bun/TypeScript API and shared contracts. Use system fonts. Add further dependencies only when an actual feature requires them.

**Spec:** `docs/superpowers/specs/2026-12-04-windows-linux-desktop-design.md`.

## Global constraints

- Native widgets are approved. Do not replace feature screens with a web view or browser tab.
- Preserve remote HTTPS, loopback-only HTTP, certificate checks, origin-constrained API requests and cookies held only in the current client instance.
- `Harness.Core` stays BCL-only. No UI dependency enters that project.
- Use `design/DESIGN.md` for colors, system fonts, status words and keyboard/accessibility behavior.
- Server roles, project grants, conflict checks, approvals and passkey step-up stay authoritative.
- Only a verified browser-to-app handoff completes native passkey/OIDC authentication.
- No production deployment, certificate purchase or public release is authorized by this implementation plan.
- Test with real ephemeral backends and disposable data. Keep local, target-OS, CI and signing proof separate.
- Three agent slots permit root and two workers. Sequence shared contracts and migrations; keep feature ownership disjoint.

## Review focus

- Switching server or signing out during an outstanding request must not restore the old session; Task 2 tests cancellation and identity generations.
- Redirects, malformed paths and IDN origins must not send authentication data to another origin; Task 1 tests actual HTTP transport.
- Shared projects belong to their owning organisation but remain visible to grantees; Task 4 checks the server-scoped list and stale replies.
- Authentication expiry and another person's decision must not turn a stale approval into an actionable row; Task 6 checks refresh failure, 401 and 409.
- Closing the client must cancel its requests without stopping a remote backend; Tasks 2 and 9 verify lifecycle ownership.

## File ownership and first deliverable

`desktop/dotnet/Harness.Desktop/` owns the native executable and feature views.
`Harness.Core` owns HTTP transport and typed API operations; feature DTOs follow the current shared schemas.
`Harness.Desktop.Check/` is one executable self-check using assertions and real backends, not a new test framework.
Use a small concrete `DesktopSession` rather than a service container, generic navigation framework or transport interface.

The first executable must connect, sign in with the existing email-code flow, show account/session state and sign out.
It is a checkpoint, not completion of the desktop scope. Do not add disabled placeholder tabs for unfinished features.

### Task 1: Finish and integrate secure desktop transport

**Files:** `Harness.Core/ApiClient.cs`, `Harness.Core.Check/Program.cs`, `desktop/dotnet/README.md`.
**Contract:** preserve `ApiClient(int)`, `ApiClient(string)` and `ApiClient(Uri)`; `Origin` is normalized ASCII. Existing auth methods and cancellation signatures remain compatible.

- [ ] Inspect and integrate candidate `72b1d1e` after checking its redirect, rooted-path and IDN corrections.
- [ ] Run the existing seven real-backend scenarios, including two-listener redirect replay rejection and invalid-path/origin checks.
- [ ] Build with zero warnings/errors; retain default TLS verification and per-instance cookies.
- [ ] Commit the final coherent transport change through normal hooks.

### Task 2: Native connection, email sign-in and account window

**Create:** `Harness.Desktop/Harness.Desktop.csproj`, `App.cs`, `MainWindow.cs`, `DesktopSession.cs`; `Harness.Desktop.Check/Harness.Desktop.Check.csproj`, `Program.cs`.
**Modify:** `desktop/dotnet/README.md`.
**Contract:** `DesktopSession` implements `INotifyPropertyChanged` and `IDisposable`. `DesktopPhase` has `Disconnected`, `Connecting`, `SignedOut`, `Authenticating` and `Authenticated` states. The session exposes `Phase`, `Origin`, `CurrentUser`, `ErrorMessage`, `Sessions`, read-only `Client` and `Generation`, with `ConnectAsync(string, CancellationToken)`, `RequestCodeAsync(string, CancellationToken)`, `VerifyAsync(string, string, CancellationToken)` and `SignOutAsync(CancellationToken)`. It owns exactly one current `ApiClient`; it never stops a remote server. Future feature views capture client/generation before awaiting and discard results after either changes.

- [ ] Add failing executable checks for actual backend connection/sign-in/sign-out, changing origin while a request is pending, and disposal while connecting. Check old results cannot change the active origin/user and cookies do not cross client instances.
- [ ] Implement the Avalonia app with the pinned two packages, system fonts and native controls. Use the existing API; validate backend health before asking for sign-in data. The main window presents connection, sign-in or account state, with visible errors and keyboard operation.
- [ ] Keep verification codes out of logs and persistent settings. Clear local authentication on logout even if server revocation cannot be acknowledged; expose that failure rather than retaining a misleading signed-in view.
- [ ] Build the executable and run `Harness.Desktop.Check` against an actual temporary backend. Observe the actual native window in an isolated profile. No constructor-only or screenshot-only completion claim.
- [ ] Commit this bounded checkpoint and keep the remaining tasks open.

### Task 3: Shared browser authentication handoff

**Create:** `code/src/server/features/auth/desktop-routes.ts`, `desktop-repo.ts`, focused tests, reserved migration `044_desktop_authorizations.sql` after private-Git storage migration 043, and `ui/src/features/auth/desktop-authorization.tsx`.
**Modify:** shared auth schemas, auth routing and contract dump; `Harness.Core/ApiClient.cs`; add `Harness.Desktop/DesktopAuthentication.cs`. Coordinate the same contract with macOS before implementing its client.
**Contract:** under `/api/auth/desktop`, create an authorization request, inspect its non-secret description, approve/deny it in an authenticated browser, and redeem a one-use code with its S256 verifier. The start response contains `requestId`, `authorizationUrl`, `expiresAt`; inputs bind `purpose` (`login` or `step_up`), challenge, state and a strictly allowed app callback. The code is short-lived, stored only as a hash, atomically consumed and never available through public polling.

- [ ] Write replay, wrong verifier/state/origin/callback, expiry, revoked-browser-session, account mismatch, concurrent redemption and step-up tests before implementation. Use existing real auth/WebAuthn test infrastructure.
- [ ] Implement the shared transaction and browser consent. Login copies the verified authentication method; step-up upgrades only its bound native session after the existing passkey requirement. Never mint freshness from an email or OIDC label alone.
- [ ] Keep the authorization return destination across web sign-in/OIDC redirects without adding an open redirect. Raw session credentials do not enter callback URLs.
- [ ] Implement OS browser launch/callback handling and retry an action at most once after successful step-up. Cancel and discard a stale transaction after logout, server change or window closure.
- [ ] Run backend/contract checks and actual browser-to-native fixture flows; then commit the shared contract before dependent feature actions.

### Task 4: Organisations, projects and board

**Create:** `Harness.Core/WorkspaceApi.cs`, `Harness.Desktop/WorkspaceView.cs`, `BoardView.cs`, feature checks.
**Reference:** `code/src/shared/orgs.ts`, `board.ts`, `ui/src/features/board/board-page.tsx`.
**Contract:** add typed API operations to the existing client for organisation/project lists, task detail/move/edit/comment and checkout/dependency actions. Views consume server-returned identities and permissions.

- [ ] Pin real-backend tests for owned plus granted projects, grant revocation, stale org replies, stale edit hashes and dependency/checkout conflicts.
- [ ] Implement the organisation/project picker, board columns and task inspector with keyboard move/edit/comment actions. Use captured request/client identity after every asynchronous load.
- [ ] Run feature checks and observe a signed-in native board on both target OSes before closing this task; commit.

### Task 5: Native chat

**Create:** `Harness.Core/ChatApi.cs`, `Harness.Desktop/ChatView.cs`, feature checks.
**Reference:** `code/src/shared/chat.ts`, `ui/src/features/chat/chat-page.tsx`.

- [ ] Test actual channel access, paged history, thread replies, mentions, message editing and direct/group conversation creation. A removed member must lose access and subscriptions.
- [ ] Implement channel/unread navigation, composer and thread/detail controls with the existing API and realtime messages. Cancel readers and discard old responses on identity changes.
- [ ] Run feature checks, keyboard and native UI proof; commit without claiming mocked message transport as a server test.

### Task 6: Runs, approvals and logs

**Create:** typed run/approval operations in `Harness.Core/RunApi.cs`; `Harness.Desktop/RunsView.cs`, `ApprovalsView.cs`, `LogsView.cs`; feature checks.
**Reference:** shared `runs.ts`, `logs.ts`, `policies.ts`; existing run/approval web pages and macOS controls.

- [ ] Test real start/detail/event/stop state, optional account/model choice, expired requests, 401, 409 and a failed final refresh. Preserve last successful data with a visible refresh error and retry.
- [ ] Implement native lists/inspectors, streamed logs, explicit stop confirmation and server-authorized approve/deny through Task 3. Never bypass step-up or silently retry an action after a conflicting decision.
- [ ] Exercise an actual sandboxed task and approval workflow on a supported backend from each target client; retain provider/runtime proof separately from UI proof. Commit.

### Task 7: Memory and search

**Create:** `Harness.Core/MemoryApi.cs`, `Harness.Desktop/MemoryView.cs`, `SearchView.cs`, feature checks.
**Reference:** shared `memory.ts`, current memory/search pages.

- [ ] Test scoped read/search/edit/create/revert, redaction feedback and a stale-hash conflict against a real vault. A different organisation must not expose a note or backlink.
- [ ] Implement native browsing, body editing/reading, facets/backlinks, history and conflict recovery. Preserve note content and scope; do not make a generic raw-JSON editor stand in for these flows.
- [ ] Run the feature and native UI checks, then commit.

### Task 8: Administration feature slices

Implement each row as a separately reviewed vertical task with typed operations in `Harness.Core` and a matching native feature view in `Harness.Desktop`. Use the referenced existing page and shared schemas as the behavior contract.

| Slice | Existing page | Required check |
| --- | --- | --- |
| Members, teams, projects and positions | `orgs/settings-page.tsx` | Role/grant changes and forbidden actions |
| Agent accounts and pool health | `agents/agents-page.tsx` | Add/test/remove restrictions and account isolation |
| Policies, routing and budgets | `policies/policies-page.tsx`, `dashboard/dashboard-page.tsx` | Layering, limits, conflict and role checks |
| Hiring and review | `hiring/hiring-page.tsx` | Actual interview/review state and authorization |
| Notifications and integrations | `integrations/integrations-page.tsx` | Delivery failures, secret handling and explicit user actions |
| Federation and deployment | `federation/federation-page.tsx`, `deploy/deploy-page.tsx` | Trusted peers, step-up, approval and failure recovery |
| Self-update and account controls | `updates/updates-page.tsx`, `auth/account-page.tsx` | Approval, rollback, session/device revocation |

- [ ] For each slice, add a meaningful real-backend check, implement the native form/list/details, run it and commit. Keep unfinished rows open; no placeholder or browser shortcut completion claims.

### Task 9: Platform packages and signing

**Files:** desktop publish/package scripts and the platform CI/release jobs. Coordinate CI ownership with the Zig workstream before edits.

- [ ] Build and run the actual app on Windows and Linux. Provision real test services, display support and accessibility automation; do not skip missing infrastructure.
- [ ] Test connection, sign-in, every completed feature, logout, revocation and exit without orphaning an app-owned process or stopping a remote backend.
- [ ] Produce the platform packages, icons and launch entries. Verify install, update and uninstall while preserving user/backend data.
- [ ] Configure trusted Windows signing and signature verification when an identity is available. Label unsigned development artifacts truthfully; missing issuer identity remains an external prerequisite.
- [ ] Run final independent code/accessibility/behavior review, publish the evidence and push through normal repository checks. Signed distribution, actual target-OS behavior and remaining tasks must all pass before this plan or the full goal is complete.
