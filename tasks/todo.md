# Platform completion checklist

These are historical checkpoints and remaining acceptance items. The December 6 consolidation ends the separate workstreams and uses `main` as the development baseline.

## Windows native GUI proof preparation (2026-12-06)

- [x] Copy the two reviewed frozen files exactly and verify their SHA-256 hashes. Source review: `/tmp/windows-ui-argument-review.md`.
- [x] Run PowerShell AST/quoting/JSON-path checks, workflow event/label/repository/ref structure validation, and `git diff --check`. `actionlint` is unavailable; no Windows execution is claimed.
- [ ] Commit and make the single authorized normal push after hooks pass, then verify local/tracking/remote SHA equality, PR #12 OPEN/DRAFT/mergeable state, and new general/native CI handles. Preserve the existing pending/failure state for general run `47577596712`; do not rerun product UI suites.
- [ ] If PR #12 is still open and mergeable, register/apply `native-windows-ui-proof` once using the connected user credential. Observe one matching hosted Windows workflow run on the pushed SHA/PR merge ref, capture run/job IDs, and inspect only its three allowlisted fake-data artifacts. Diagnose the first failure before considering any retry. Owner: platform integration; next action: one authorized label experiment after push.
- [ ] Windows PowerShell 5.1 compilation, argv delivery, native GUI/UIA behavior, screenshot contents, private cleanup, and package runtime remain unverified. Full platform gates remain open.

## Raw process foundation checkpoint (2026-12-06)

- [x] Integrate the reviewed seven-file raw process/private local Git foundation. Pinned Zig 0.17.0 formatting, raw 13/13, private checkout 18/18, ACP and process filters, build check, and full `ReleaseSafe` 821/821 passed. Logs and numeric exits: `/tmp/harness-raw-process-integration-20261206/`.
- [ ] Keep the slice unwired until canonical tool/path/template ownership, target-config policy, filesystem owner/ref/ready/reuse/publication, SRT/admission, and actual sandboxed-agent execution are implemented and proven. Do not treat this foundation as full native execution.
- [ ] Windows GUI/package proof and safe-FS launch behavior remain open; current Windows work is preparation only. Owner: platform integration; next action: complete and inspect the separate Windows proof before claiming launch behavior.
- [ ] Full 201-route Zig parity, native chat-message POST/wake runtime, browser-auth callbacks, trusted Apple/Windows identities and signing, and phone approval remain open.
- [x] Prior run-list E2E integration commit/push lifecycle was confirmed in `/tmp/harness-resume.md` with matching external refs; the new raw-foundation publication is tracked by this checkpoint.

## Runs late-approval E2E checkpoint (2026-12-06)

- [x] Integrate the controlled real-process late-approval lifecycle E2E, including owned-marker recovery after earlier assertion failures. Focused E2E 1/1, full UI E2E 174/174, UI check, full backend check (2,417 tests/10,589 expectations), focused ACP/manager tests (43/43), fake-agent Biome, and diff check passed. Evidence: `/tmp/harness-runs-group-integration-20261205/`.
- [x] The run-list E2E commit/push lifecycle was already completed and its pre-publication checkpoint recorded in `/tmp/harness-resume.md`; its external refs and CI were verified before this raw-foundation integration.
- The CI trace for general run `47570471773` (failed UI job `145831889431`, 173/174) showed the run POST succeeding and the run already present as Active while its real fake ACP agent was held before requesting approval. The later pending-approval GET had no identifiable component initiator in the trace. The exact race remains unproven; this adds deterministic lifecycle coverage, not a product-code fix.
- The runs-list E2E removes an owned marker, starts the actual fake ACP process, returns to the mounted list, asserts Active and the original run ID, releases the marker, then retains the Waiting, ID, prompt, Review command link, and navigation assertions. `waitForFile` fails at 30 seconds. `afterEach` restores only the owned marker if an earlier assertion failed before release, without masking that failure.
- Approved candidate helper/spec sources were hash-checked before copying. The full UI E2E, `ui` checks, focused browser case, ACP/manager real-runtime tests, fake-agent lint, final diff, commit and push are being verified for this integration. Evidence directory: `/tmp/harness-runs-group-integration-20261205/`.
- Platform gates remain open: full 201-route Zig parity, `POST /api/channels/:id/messages` (501), native wake consumer, private filesystem publication, SRT and actual sandboxed agents, Windows GUI/package behavior, native callbacks, trusted signing, and phone approval. Native Linux GUI evidence and earlier CI remain bounded to their recorded environments.


Use `tasks/plan.md` for scope, dependencies, and pass criteria. Each item must end with evidence or an explicit blocker, owner, and next action. Do not call an item complete from a source diff alone.

## Latest verification-fix checkpoint (2026-12-05)

- [x] Integrate the reviewed stronger task-edit capability regression and Android checker failure
  diagnostics. Fresh valid GET/hash/read sequence and original Save predicate remain; temporary
  reflection diagnostics are removed. Android output is restricted to child exit codes and safe
  diagnostic categories. Local real Android checker, shell syntax, ShellCheck, strict fixture TSC,
  and .NET build results are recorded in `/tmp/harness-verification-fixes-integration-20261205/`.
- [x] `dotnet build --no-restore` and the second full Desktop.Check run passed; preserve the first
  run's existing malformed-success-response failure in the logs. Normal commit hook/push, remote
  equality, PR #12 draft state, and new-head CI remain pending. Previous Android CI failed only the
  concurrent one-winner assertion; local Mac success is diagnostic plumbing evidence, not a
  root-cause fix. Keep that failure open until the new CI run.

## Native Chat integration checkpoint (2026-12-05)

- [x] Version the aligned Avalonia before/after frames and Linux ARM64 native X11 screenshot in `docs/native-desktop/`, with checksums, fake-data receipts and reproduction steps. Avalonia frames are Headless/Skia on macOS; the Linux capture is the actual OS-window proof. Both prior workflows passed all seven jobs on code head `0b473eba2266a352c449bf4b8dd78e86966eb964`; this docs commit still needs new-head CI.
- [ ] Windows GUI and Windows installed-package behavior, native browser-auth callbacks, trusted Apple/Windows identities, and full 201-route Zig parity remain open. Linux ARM64 actual-window proof does not establish Windows behavior. Android signed APK is artifact-only; device install and public release remain unverified.

- [x] Integrate the reviewed desktop Chat client and checks through the explicit allowlist. Preserve
  the primary task capability-read handshake and diagnostics. Core.Check and Desktop.Check builds,
  both full checks, isolated strict fixture TSC, and Windows x64/Linux x64/Linux arm64 publishes
  passed. The fixture and exact commands/exits are in `/tmp/harness-native-chat-integration-20261205/`.
  Chat uses the existing TypeScript backend; Zig message POST remains `501` and native wake execution
  is absent.
- [ ] Run the normal hook, commit and make the single authorized push. Then record the new SHA,
  local/tracking/remote equality, PR #12 draft state, and new CI handles in `tasks/current.md`,
  `tasks/todo.md`, and `/tmp/harness-resume.md`; do not wait for full CI.
- [ ] Windows/Linux GUI and installed-package behavior, native browser-auth callbacks, trusted
  Apple/Windows identities, and full 201-route Zig parity remain unverified. The local signed Android
  APK is artifact-only; device installation and public release remain open.

## Latest integration checkpoint (journal and native board, pre-push, 2026-12-05)

- [x] Start clean at `81078f650628772b754dfd526978abaa7a5ba44b`, equal to the remote feature head.
  Parent general CI `47536526210` and native packages CI `47536526225` passed all seven jobs on that
  SHA; native artifacts are unsigned. The older general run was cancelled when a later head
  superseded it, due to CI concurrency, not a proven test timeout. PR #12 remains a draft.
- [x] Integrate the reviewed checkout-publication journal transitions and three SQLite tests in
  `zig/src/runtimes/checkout_owners.zig`. This is DB storage only and adds no publisher, checkout,
  sandbox, launch, heartbeat, or route claim. Pinned Zig 0.17.0 formatting passed; full ReleaseSafe
  tests passed 803/803 across 16/16 steps and a fresh ReleaseSafe build passed 8/8. The candidate
  named run passed 7/7 and repository run 37/37. Evidence and numeric exits:
  `/tmp/harness-journal-board-integration-20261205/zig/` and `/tmp/zig-checkout-journal-proof/`.
- [x] Integrate the reviewed `BoardView.ShowNoSelection` fix and a first-create native regression
  boundary. The test removes the seeded selection, settles a real board read, observes fixture HTTP
  201, then releases the held real task-list response and checks the exact successful status and
  enabled create control. Full Desktop.Check passed; the same full check with the original
  BoardView failed at the intended assertion. Logs and numeric exits:
  `/tmp/harness-journal-board-integration-20261205/desktop/`.
- [x] Record native Chat access proof only: private-group membership removal produced a real GET
  404 and the 30-second fallback cleared scoped state while the org socket remained active;
  org-membership removal cleared the old view and correctly scoped the replacement picker. No
  Chat source was copied. Findings 3 (paging) and 6 (pickers) remain open, as do the message POST
  (`501`), native wake consumer, full 201-route parity, trusted signing, and phone approval. Evidence:
  `/tmp/native-chat-access-remaining-proof/passover.md`.
- [ ] After the single authorized push, record the new SHA, remote equality, new CI handles, and
  draft PR #12 status in both checkpoint notes and `/tmp/harness-resume.md`.
- [ ] The final full Desktop.Check run passed. An earlier run intermittently failed the existing
  hashless editor capability assertion near `WorkspaceCheck.cs:342`, before the new create test;
  root owns diagnosis; preserve it rather than marking it resolved. Raw log:
  `/tmp/harness-journal-board-integration-20261205/desktop/initial-fullcheck-failure.log`.

## Earlier integration checkpoint (checkout ownership store, 2026-12-05)

- [x] Start clean at `de7cf945e1b066d79cca3c85c0bbf3299bd76957`, equal to the remote feature head.
  Native packages run `47533637578` passed all seven jobs with unsigned artifacts. General run
  `47533637548` is still in progress: macOS Zig job `145716158713` runs, Android job `145716158705`
  failed dependency downloads with HTTP 429. Retry Android after the run ends if it is the only
  remaining failure. PR #12 remains a draft pending post-push verification.
- [x] Integrate the approved checkout ownership SQLite store in
  `zig/src/runtimes/checkout_owners.zig` and its test import in `zig/src/main.zig`. Candidate
  owner-specific tests passed 4/4 and the focused combined ReleaseSafe runner passed 31/31. This
  stores migration 043 ownership/attempt mapping, validation/collision state, and revision-checked
  ready transitions. No checkout filesystem creation, publisher/journal, sandbox/launch/heartbeat
  wiring, or route effect is included. Owned-file formatting passed; full ReleaseSafe tests passed
  800/800 (16/16 steps), and a fresh ReleaseSafe build passed 8/8. Evidence:
  `/tmp/zig-checkout-owner-proof/`; integration logs:
  `/tmp/harness-checkout-owner-integration-20261205/`.
- [x] Integrate the approved embedded Preact consent and Solid account ownership/timer fixes.
  `cd ui && bun run check` passed. Full default Solid E2E passed 174/174. Embedded Preact consent
  E2E passed 21/21 against `/_bun/client/index-000000004513bd38.js`, SHA-256
  `b524797820615c5fe4c9800dc76322c26bf4f9c434bf4f2092138d64291b516f`. Native callbacks,
  physical authenticator behavior, and native account sign-in remain unproved.
- [x] Integrate the approved native chat message data helpers and unwired wake triage helper.
  Pinned Zig 0.17.0 ReleaseSafe server tests passed 796/796; the fresh ReleaseSafe build passed
  8/8. Binary SHA-256: `47bfd50b82f1caf25df7bac5d11afc5625c29235e0f6c3efee7821594009cff8`.
  Formatting passed for the six owned sources. The repository-wide formatter attempt reported only
  eight cached `zig-pkg` files; it did not report an owned source. Exact logs and exits:
  `/tmp/harness-message-helper-integration-20261205/`.
- [ ] This is the recorded pre-publication checkpoint. Run the normal commit hook and push, then
  record the resulting SHA, remote equality, PR #12 state, and new CI handles in
  `/tmp/harness-resume.md` and PR #12. The chat POST remains 501 and no wake consumer, executor,
  or lifecycle integration was added.
- [ ] Full 201-route parity, sandbox, MCP/WebSocket behavior, private-Git runtime/publication,
  real sandboxed-agent proof, Windows/Linux UI/package behavior, native chat/wake execution, trusted
  signing, and phone approval remain open. A separate .NET chat access review is active at
  `/tmp/native-chat-access-proof/`. Fresh finish evidence is at `/tmp/native-chat-access-finish-proof/`.
  The worker reports its BoardView null-selection refresh fix passes full `Desktop.Check`, but it is
  unintegrated; ChatView regression coverage, group membership fallback, and org-reset cases remain
  in progress in `/Users/linasjusys/.codex/worktrees/native-chat/harness`.

## Prior checkpoints (2026-12-05)

- [x] Approved bounded Zig chat slice: scoped reads, immediate org/team/project channel
  provisioning, startup backfill, actor-scoped mark-read, private group creation, and idempotent
  same-org direct messages. Group/DM checks preflight before writing and recheck in the transaction;
  constraint errors are mapped before rollback. `c2-chat-read` passed 7/7 with 87 assertions on
  TypeScript and Zig in normal and randomized seed-3 order. `c2-chat-conversations` passed 3/3 with
  52 assertions on both runtimes in both orders. The shared fixture now waits for `/api/health` after
  the listening line so first-run enrollment writes finish before lock tests begin. Full TypeScript
  conformance passed 124/124 with 1,800 expectations. Zig fmt, build check, Debug and ReleaseSafe
  server test roots, and a fresh ReleaseSafe build passed. `POST /api/channels/:id/messages` remains
  501; full 201-route parity, sandbox, MCP and WebSocket semantics remain open. Evidence and numeric
  exits: `/tmp/harness-chat-conversation-integration-20261205/`. Fresh primary Zig binary SHA-256:
  `efa8515c7209241df421a35936c00ab2e8d44b5afda123af0872f043b238b2a2`.
- [x] Approved desktop browser-session API guard: JSON browser decision and passkey-options actions
  require the session id displayed to the user, and supplied session ids are checked for other
  Accept values. Focused desktop auth passed 14/14 with 161 expectations; contract freshness passed
  4/4 with 36 expectations. The Solid desktop consent UI is integrated and proved with the Chromium
  virtual authenticator plus the HTTP redemption fixture. `bun run check` passed (Biome 322 files,
  TypeScript, 32 UI tests/91 expectations, build) and full `bun run e2e` passed 170/170, including
  17 consent cases. Physical authenticator behavior, Preact/provider-link consent, native callbacks,
  and full native account sign-in remain open. Logs and numeric exits:
  `/tmp/harness-solid-consent-integration-20261205/`.
- [ ] Normal pre-push hook, commit/push, and CI for the new head remain pending. The clean pushed
  base is `1ed275e6e461417c865fe5af5c5ee8749c7d4816`; general CI `47516215727` failed only the
  held-writer conformance fixture, now fixed locally, and native CI `47516215729` was last observed
  running. The root will refresh CI after this push. Full 201-route Zig parity and WebSocket parity
  remain open; the remaining message POST is outside this bounded chat slice.
- [x] Reviewed Zig realtime fixture EINTR correction and safe failure diagnostics integrated. The
  interrupted completion wait retries `poll` inside the original two-second monotonic deadline; it
  accepts completion only with `POLLOUT` and zero `SO_ERROR`. Existing stress assertions and 25
  rounds remain. Candidate fmt, focused ReleaseSafe stress (30/30 steps), and full ReleaseSafe
  suite (779/779) passed with Zig 0.17. This fixes the demonstrated connect EINTR defect, while
  intermittent HTTP handshake timeouts remain independently reproduced; full CI recovery is not
  established. No deterministic signal-injection test was added. See
  `/tmp/zig-peer-eintr-proof/PROOF.md` and `/tmp/harness-zig-peer-integration-20261205/`.
- [x] Memory note deletion refresh fix is integrated in the two UI components and the E2E regression.
  Successful deletion reloads notes and facets and only navigates away if the deleted note remains
  selected. In primary, `bun run check` passed (Biome 320 files, TypeScript, 32 UI tests and Vite
  build); `bun run e2e` passed all 153 Playwright tests including real delete, WebSocket filtering,
  and the empty-state assertion. Commands, complete output and numeric exits:
  `/tmp/harness-memory-delete-integration-20261205/`. This resolves the reproduced stale list/facet
  state after deletion; it does not prove that a generic initial page load observes every WebSocket
  update.
- [ ] Prior general CI `47480752865` failed at 947/948 on macOS Zig (fmt passed; combined full-tests
  and build step failed; exact underlying test/error was not captured). Native packages passed all
  seven jobs. Check new-head CI after push.

- Reviewed MCP test-fixture ownership fix integrated from the exact two-file source archive.
  Both fixture hosts are explicitly `127.0.0.1`; readiness requires a unique fixture response, and
  an occupied advertised IPv4 port is covered by a regression test. Focused tests passed 8/8 with
  13 expectations; targeted Biome passed. The fixture race was reproduced, but the historical
  competing responder remains unidentified. This is not a production authentication fix. Normal
  pre-push full backend gate and new-head CI are pending. Logs:
  `/tmp/harness-mcp-listener-integration-20261205/`.
- The reviewed macOS monitor/session follow-up is integrated from the exact 12-path frozen source
  archive. Fresh pinned Zig 0.17 ReleaseSafe build passed. Full Swift tests passed 42/42 against the
  fixed binary built from current primary source, with a fresh Swift scratch path (5 HarnessKit,
  11 MonitorLoadGate, 26 TypeScript server tests). Binary SHA-256 and test/build logs are in
  `/tmp/harness-macos-monitor-integration-20261205/current-zig-proof/`. This is headless proof;
  window/VoiceOver, installed app, native authentication, signing, and target-OS interaction remain
  open. New-head hooks/CI are still pending.

- Zig board writes, committed task effects, and asynchronous triage are integrated on the feature
  branch. Review fixes ensure patch timestamps are sampled after SQLite grants the writer lock and
  triage assertions wait for the in-process prior transaction. Candidate verification passed 779/779
  ReleaseSafe server tests, a fresh ReleaseSafe server build, and the three C2 board scenarios on
  both TypeScript and Zig (16/16 tests, 167 expectations per target). TypeScript typecheck, targeted
  Biome, Zig formatting, and `git diff --check` passed. Full Zig parity, sandbox, MCP/WebSocket, and
  installed-runtime proof remain open. Full command output is in
  `/tmp/zig-board-review-fixes-20261205/verification-current-final.log`.

- Integrated Zig board-read slice: commit `e2b56e19` adds `GET /api/projects/:id/tasks`,
  `/members`, `/deps`, and `GET /api/tasks/:id`, resolving project scope before SQLite queries.
  The shared HTTP scenario passed 7/7 tests and 57/57 expectations against TypeScript and Zig;
  the focused name filter reached the new board scope/wide-number test; its matching server run had
  27 tests versus 26 with a nonmatching filter. Full Zig parity remains open.
- Baseline at primary base `be339be3`: backend `bun run check` passed 2,357 tests across 322 files;
  the normal pre-push check also passed. Latest recorded CI on that base had successful general CI
  run `47366464220` and native packages run `47366464193`. These predate the board-read commit.
- At base `a991e8fe`, general CI run `47379836703` and native packages run `47379836771` each had
  all seven jobs successful. Backend conditional task edits are integrated in `392abe18`; the
  lease-test timing fix is `2983dfba`. The observational full gate passed 2,362 tests and 8,996
  expectations across 323 files, but a prior normal full gate had one unexplained MCP 401. The
  normal uninstrumented pre-push hooks still need to run for new changes. Evidence:
  `/tmp/native-task-edit-contract-logs/auth-observed-valid-001/`.
- Historical headless checks cover the integrated native actions/realtime (`48469c84`) and field
  editor (`4f310c73`) on macOS. Windows/Linux window behavior, chat, admin, and browser passkey/OIDC
  remain open; headless results do not prove target-OS behavior.
- Installed-package task/sandbox proof, full Zig conformance, private checkout/runtime integration,
  live publication/recovery, SRT regression, and quiescent legacy worktree adoption remain open.
  Signing infrastructure and trusted Apple/Windows identities also remain unavailable.

## Desktop authorization store checkpoint

- [x] Migration 044 and the desktop authorization repository, challenge, approval, redemption, and
  session store are integrated. Focused store/auth tests passed 32/32 with 1,148 expectations;
  contract tests passed 3/3 with 33 expectations. The three C2 board scenarios passed 16/16 with
  167 expectations on both TypeScript and the freshly built Zig server. Zig ReleaseSafe tests passed
  948 total, including 779 server tests; the corpus fixture binary passed 75 tests directly.
- [x] Six desktop authorization HTTP routes, Origin/Host policy, browser-session binding, approval,
  denial, redemption and step-up are integrated. Focused store/auth/passkey/HTTP and contract tests
  passed 58 tests with 1,523 expectations; the generated contract has 201 routes. This is API and
  isolated-store evidence only.
- [x] Solid browser consent and resume checkpoint is integrated and passes 17 focused Chromium
  cases within the 170-test UI suite. The browser uses its virtual authenticator and the HTTP
  fixture verifies redemption and replay using separate cookie jars.
- [ ] Physical authenticator behavior, Preact/provider-link consent, native callbacks, and full
  account sign-in remain open. Route tests verify the user-verification policy; browser tests do not
  establish native-client completion.
- [ ] CI for the HTTP integration commit is pending. Earlier general CI `47460042689` and native
  packages CI `47460042704` passed all seven jobs on `f399eec` and produced unsigned artifacts.
  Focused local logs: `/tmp/harness-desktop-auth-http-integration-20261205/`.

## Desktop browser-auth backend prerequisite

- [x] JSON desktop decisions return the redirect payload with HTTP 200 when requested as JSON;
  browser OIDC resume uses a one-use origin-bound pending ID; the generated contract includes the
  decision response schema, and related cache versions were updated in the service workers. Reviewed
  source archive SHA-256:
  `978045aba2c7bc821276a6c88c3f66dda555562bd678cdf91454a27e554b7e79`.
- [x] UI lint/typecheck/unit tests/build passed; full E2E passed 153/153. Actual canonical root
  responses from Bun with built UI, Bun embedded fallback, Vite dev, and Vite preview each returned
  200 HTML with frame, referrer, and CSP headers. Direct embedded `/_app` is unverified. Evidence:
  `/tmp/harness-browser-backend-integration-20261205/`.
- [ ] Complete the browser sign-in handoff through the existing native Windows/Linux widgets.
  The separate Solid browser consent UI checkpoint now has browser and HTTP-fixture evidence;
  native callbacks, full account sign-in, and direct `/_app` security headers remain unverified.

## Private Git storage checkpoint

- [x] Storage contract: migration 043, owner attempt mapping, monotonic revisions, publication generations, stale-stage/finish/readiness rejection, and operation-specific SQLite return snapshots are integrated in `f8b624e`.
- [x] Review and mutation evidence: fresh source review found no remaining storage-scope issue; bypassing the owner revision guard made the delayed-stage ABA regression fail, then the original source hash was restored and 20 focused SQLite tests passed.
- [ ] TypeScript and Zig runtime integration, real private checkout creation, live source publication/recovery, SRT regression, and quiescent legacy worktree adoption remain open.

## Wave 0: baseline and ownership

- Historical pre-integration baseline: UI passed 32 tests/build; backend had memory hook failures and installed task/sandbox proof was pending. The current evidence above supersedes that snapshot.
- [ ] Record baseline branch/SHA, clean/dirty and ignored state, contract count, open PRs/worktrees, toolchains, hosts, CI and available test infrastructure.
- [ ] Reconcile the current TS/Zig conformance results and package state; retain failures as baseline evidence.
- [ ] Assign owners, disjoint files, guarded-file approvals, dependencies, and reviewer for every workstream.

## Wave 1: packaging and macOS

- [ ] Packaging owner: build and install from a clean checkout; verify the installed app launches and its version is reported correctly.
- [ ] Packaging owner: run real Claude CLI and Codex CLI through the installed app, each in a scratch repo.
- [ ] Packaging owner: prove denied writes outside the worktree and denied secret reads are blocked and logged for each real runtime.
- [ ] macOS owner: inspect and selectively reuse only relevant files from `desktop/macos-slice`; document excluded historical changes.
- [ ] macOS owner: verify native runs, approvals, status, error states, and focused tests on macOS.

## Wave 2: Zig foundations and desktop UI foundation

- [x] Bounded Zig board-read slice: project tasks, members and dependencies plus task detail; fresh project-scope check, repository tests, and shared HTTP scenario pass for TypeScript and Zig. Full Zig parity remains open.
- [x] Zig board writes/effects/triage slice: task create, conditional edit, comments, committed heartbeat effects, and asynchronous estimates; reviewed SQLite timestamp and triage ordering regressions have deterministic coverage. ReleaseSafe tests and focused C2 scenarios pass on both TypeScript and Zig; full parity and sandbox remain open.
- [x] Bounded Zig chat slice: scoped reads, cursor paging, task visibility, startup backfill,
  immediate channel provisioning, actor-scoped mark-read, private group creation, and idempotent
  same-org direct messages. Full parity, sandbox, MCP, WebSocket semantics, and message POST remain
  open.
- [ ] Zig owner: implement sandbox parity and tests without loosening guard policy.
- [ ] Zig owner: implement board/chat foundation and MCP/WebSocket semantics required by the contract.
- [ ] Zig owner: add shared conformance scenarios and prove TS passes while Zig's initial failure is meaningful.
- [x] Desktop owner: document selected cross-platform UI and backend connection contract; keep `Harness.Core` BCL-only (`docs/superpowers/specs/2026-12-04-windows-linux-desktop-design.md`; `Harness.Core.csproj` has no package references).
- [x] Native Task 2 actions/realtime (`48469c84`) and Task 3 field editing (`4f310c73`) are integrated. Desktop and Desktop.Check Release builds passed with 0 warnings/errors, Core.Check passed 8/8 against the existing Zig binary, full Desktop.Check passed against the TypeScript fixture, and strict standalone fixture TSC exited 0 on macOS. These headless checks do not prove a Windows/Linux GUI install.
- [ ] Desktop owner: implement Windows/Linux connection and core run/approval flows against HTTPS and loopback HTTP backends.
- [ ] Review Wave 2 independently; rerun affected checks after findings.

## Wave 3: Zig full parity and desktop completion

- [ ] Zig: reconcile contract inventory and implement all 201 method/path rows, schemas, statuses, and authorization behaviors.
- [ ] Zig: complete MCP and WebSocket parity; verify no route forwards to TypeScript.
- [ ] Zig: accounts and router slices follow TypeScript source and `working-docs/plans/multi-account.md` dependencies.
- [ ] Zig: budgets and usage; memory; reach and federation; deploy and update are implemented and covered by matching scenarios.
- [ ] Zig: run the same conformance suite for TS and Zig; resolve every delta or record a specific blocker without claiming parity.
- [ ] Zig: run real sandboxed Claude and Codex tasks on Zig; verify outside-write and secret-read denials.
- [ ] Windows/Linux: exercise authentication, connection failures, run lifecycle, approvals, and error states on both OSes.
- [ ] Windows/Linux: install packaged client on both OSes; Linux backend bundling is verified if selected.
- [ ] Confirm no Windows native sandbox/backend port was added without explicit scope approval.
- [ ] Review Wave 3 independently; rerun affected checks after findings.

## Wave 4: signed releases and phone/distribution

- [x] Native release preparation checkpoint: add the unsigned package workflow, manual main-only signed preflight, Android signing/recovery helper and check, macOS bundle runtime check, and signing prerequisites. Source review passed; normal commit hooks passed. Android APK signing/recovery/concurrency and .NET 10.0.403 Release publishes for win-x64/linux-x64/linux-arm64 have local evidence; universal macOS Swift/Zig/UI build and fresh-HOME health/shutdown check passed. Android testing used disposable keys; no production signing key was accessed.
- [ ] Signed CI remains blocked on a restricted `harness-signing` runner group and protected `native-signing` environment, plus Apple Developer ID/notarization and Apple Distribution identities/provisioning profile, and a trusted Windows Authenticode identity. Owner: repository owner; next action: configure these external prerequisites, then run signed mode from `main` and verify the resulting signatures. No credentials or identities are configured in this checkpoint.
- [ ] Check PR #12 CI after pushing this integration; the PR remains a draft. General CI run
  `47451135016` and native packages run `47451135003` each passed all seven jobs on the preceding
  feature head `50b0414e` with unsigned artifacts, so they predate this delivery. The earlier
  TypeScript shutdown failure in `47317292709` is historical; its fix is included.
- [ ] Android: build native package; document private local signing-key generation and verify signature without exposing key material.
- [ ] iOS: prepare native package workflow and document required Apple identity/enrollment; trusted signature remains blocked until supplied.
- [ ] macOS: prepare native release workflow and verify trusted signature/notarization when Apple identity is available.
- [ ] Windows: prepare native release workflow and verify trusted signature when Windows signing identity is available.
- [ ] Verify development unsigned packages are labeled as unsigned and are not represented as release-complete.
- [ ] Phone: complete push notification and passkey step-up approval end to end on a real device/account.
- [ ] Distribution: verify pairing, two-way sync, cross-instance sharing, approved deploy, and existing self-update/rollback behavior on test infrastructure.
- [ ] Record every unavailable identity, hardware, live account, or remote service with exact owner and next action.
- [ ] Review Wave 4 independently; rerun affected checks after findings.

## Wave 5: integrated evidence and delivery

- [x] Desktop lock fixture coordination: parent observes its real transaction entry before the child expires the browser session under SQLite’s write lock; the focused fixture run passes. Broader backend gate, push, and new-head CI evidence are recorded in `tasks/current.md` as they complete.
- [ ] Run full project gates on the integrated checkout and record exact output and environment.
- [ ] Run Zig format, ReleaseSafe tests, static scan, route inventory, and full shared conformance.
- [ ] Verify installed packages on every available OS and platform; keep unavailable host checks explicit.
- [ ] Validate all four native release workflows; trusted-signature gaps remain blocked where identities are unavailable.
- [ ] Review all changed files and findings independently; resolve valid findings and rerun affected gates.
- [ ] Record local, CI, deployed, and live evidence as distinct states; attach artifact hashes and redacted transcripts.
- [ ] Confirm every acceptance item is evidenced complete or explicitly blocked with a concrete next action.
- [ ] Inspect staged paths and full staged diff; include all authorized non-ignored project files and exclude ignored working documents and unrelated generated artifacts.
- [ ] Commit to `feat/platform-completion-20261204`, push without force, verify remote branch SHA, and record commit/push evidence.
- [ ] Confirm no tag, merge to main, public release, purchase, or production deployment was made under this task.
