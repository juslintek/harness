# Current goal checkpoint

## Main baseline (2026-12-06)

Consolidate platform work through PR #12 and retire the side branches. The checkpoints below describe earlier development branches and proof runs. Zig runtime parity, production checkout publication and agent execution, Windows GUI proof, native sign-in callbacks, and trusted release signing remain open. The Windows proof run stopped while waiting for the fixture to start.

## Windows native GUI proof preparation (2026-12-06)

- The reviewed, frozen proof files are integrated exactly: `.github/workflows/native-ui-proof.yml` SHA-256 `3dee914389e73342e95d9365ac71971cc8d7bb43e93367c559d95fe7a4253302` and `scripts/check-windows-native-ui.ps1` SHA-256 `081c496bb3f8b13d20b5b7c61a80b1d5e0098bc13cc1da1b30e1bb574e3ced2d`. This is preparation for a single opt-in hosted experiment, not Windows completion.
- Source review found no remaining blocker. macOS PowerShell AST, five argument quoting cases, JSON Windows-path round trip, YAML event/label/head-repository/head-ref structure, and `git diff --check` passed. `actionlint` is unavailable. Windows PowerShell 5.1 compilation, GUI/session behavior, packaged-app UIA, capture readability, and cleanup have not run.
- The workflow is opt-in through the exact `native-windows-ui-proof` label on this same-repository PR head, and uploads only the PNG and two fake-data JSONL/metadata receipts. One label-triggered experiment remains pending; inspect its first result before any retry. The final source review and validation records are `/tmp/windows-ui-argument-review.md` and `/tmp/windows-ui-argument-fix-proof/`.
- General CI `47577596712` is pending after its controlled UI run failure (173/174); the unrelated product interaction fix is active separately. Native packages CI `47577596704` had all seven jobs green on the recorded base. Do not claim current product CI green or repeat the product suite for this documentation/proof integration.
- Keep full 201-route parity, private filesystem publication and actual sandboxed-agent execution, Windows PowerShell/runtime/GUI behavior, native auth callbacks, trusted identities/signing, and phone approval open. Preserve run handles and pending states; do not infer Windows capability from source or macOS checks.

## Raw process foundation checkpoint (2026-12-06)

- The root-reviewed raw process and private local Git foundation is integrated in the seven-file allowlist. It remains an unwired lexical/layout and local-clone primitive: no production caller, canonical tool/path/template ownership, filesystem publication, SRT/admission, or actual sandboxed-agent execution is claimed. Native POST/runs remains gated and Zig chat-message POST remains 501.
- Pinned Zig 0.17.0 hash was verified. Formatting, raw process 13/13, private checkout 18/18, ACP filter, process filter, build check, and full `ReleaseSafe` suite (821/821) passed. Exact commands, logs, numeric exits, and compiler hash are in `/tmp/harness-raw-process-integration-20261206/`. Full-suite diagnostics are preserved in its log; its exit was 0.
- The approved review chain closed the child-owner lifetime, bounded cleanup, captured-output completeness, wait-consumed retry state, and reader-group join findings. Linux ARM64 private-checkout proof remains limited to the recorded VM evidence. No Windows GUI or safe-FS launch result is claimed; Windows proof preparation is separate and still open.
- Before this integration, local/tracking/remote all matched `06102ce9e1c2d819b26dbd6f49fb7be3ec97b677`; general CI `47575579064` and native packages CI `47575579073` both completed successfully. PR #12 remains OPEN/DRAFT. The run-list E2E lifecycle and previous push were recorded before publication in `/tmp/harness-resume.md`.
- Platform gates remain open: full 201-route Zig parity, native POST/wake runtime, filesystem owner/ref/config/reuse/publication, SRT and actual sandboxed agents, Windows GUI/package behavior, native auth callbacks, trusted identities/signing, and phone approval.

## Runs late-approval E2E checkpoint (2026-12-06)

- The CI trace for general run `47570471773` (failed UI job `145831889431`, 173/174) showed the run POST succeeding and the run already present as Active while its real fake ACP agent was held before requesting approval. The later pending-approval GET had no identifiable component initiator in the trace. The exact race remains unproven; this adds deterministic lifecycle coverage, not a product-code fix.
- The runs-list E2E removes an owned marker, starts the actual fake ACP process, returns to the mounted list, asserts Active and the original run ID, releases the marker, then retains the Waiting, ID, prompt, Review command link, and navigation assertions. `waitForFile` fails at 30 seconds. `afterEach` restores only the owned marker if an earlier assertion failed before release, without masking that failure.
- Approved candidate helper/spec sources were hash-checked before copying. Focused browser case passed 1/1; full UI E2E passed 174/174; `cd ui && bun run check` passed including Biome, TypeScript, 32 UI tests/91 expectations, and Vite build. Full `code` `bun run check` passed 2,417 tests/10,589 expectations across 338 files, with lint, typecheck, Knip, dependency, duplicate, and size checks. Focused ACP/manager tests passed 43/43; fake-agent Biome and `git diff --check` passed. Logs and exact commands: `/tmp/harness-runs-group-integration-20261205/`.
- Platform gates remain open: full 201-route Zig parity, `POST /api/channels/:id/messages` (501), native wake consumer, private filesystem publication, SRT and actual sandboxed agents, Windows GUI/package behavior, native callbacks, trusted signing, and phone approval. Native Linux GUI evidence and earlier CI remain bounded to their recorded environments.


## Scope and permissions

Complete the platform work across Bun/web, Zig parity, native clients, packaging, and runtime proof.
Commit and push verified changes to `feat/platform-completion-20261204` and draft PR #12 only. Do not
merge `main`, tag, publish, purchase identities, access signing credentials, or deploy production.
Keep unverified acceptance items open.

## Native Chat integration checkpoint (2026-12-05)

- Native visual proof is versioned in `docs/native-desktop/`: aligned before/after Avalonia frames plus an unaltered Linux ARM64 X11 capture with fake-data receipts and reproduction steps. The first pair uses Avalonia Headless/Skia on macOS; only the Linux frame proves an actual Linux app window. The Linux package checksums matched the recorded API/package values; root and thread-reply writes returned HTTP 201 and SQLite confirmed their fake records. Both reviewed workflows passed all seven jobs on code head `0b473eba2266a352c449bf4b8dd78e86966eb964`; the documentation commit still needs its own CI refresh. Windows GUI behavior, installed-package behavior on Windows, browser-auth callbacks, trusted Apple/Windows identities, and full 201-route Zig parity remain open. Android local signed APK is artifact-only; install and public release are unverified.

- The reviewed native Chat feature is integrated from the frozen source into the allowlisted .NET
  files only. It adds channel/unread navigation, paged history, threads, scoped drafts/sends, mentions,
  DMs/groups, realtime refresh, and access/session cleanup through the existing TypeScript backend.
  No Zig or backend route was added; message POST remains 501 in Zig, and there is no native wake
  consumer. The primary task capability-read handshake and safe diagnostics remain intact.
- Core.Check and Desktop.Check builds passed with zero warnings/errors; full Core.Check and full
  Desktop.Check passed, including Chat activation, paging races, pickers, access changes, and auth
  expiry. Isolated strict fixture TypeScript check passed. Windows x64, Linux x64 and Linux arm64
  release publishes passed after restoring each RID with the existing .NET 10.0.403 SDK. Logs and
  numeric exits: `/tmp/harness-native-chat-integration-20261205/`. Earlier `--no-restore` publish
  attempts correctly failed because current assets had no RID targets; see the same logs.
- Normal hook, coherent commit/push, remote equality, PR #12 draft state and new-head CI remain
  pending. Windows/Linux GUI and installed-package behavior, native browser-auth callbacks,
  trusted Apple/Windows identities, and full 201-route Zig parity remain open. The Android local
  signed APK remains artifact-only; device install and public release are unverified.

## Latest verification-fix checkpoint (2026-12-05)

- The approved native capability-race check and Android signing diagnostic changes are integrated
  from the exact reviewed sources. The capability check still arms the real task-detail hold,
  snapshots the read count immediately before refresh, requires a newer GET with a valid edit hash,
  releases the response, and retains the original loaded-status/disabled-Save predicate. Temporary
  private-field reflection diagnostics were removed; a timeout reports only editor status and Save
  enabled state. This is a fixture-capability proof, not a TaskEditor production fix.
- The Android checker reports both child exit codes and fixed allowlisted diagnostic categories,
  including a distinct unreadable-log result, without printing raw tool output or paths. Scratch
  self-checks and the full checker passed locally with a temporary signing directory. This improves
  CI diagnosis but does not explain or fix the concurrency failure.
- On the previous pushed head `0e2b1389ba30a638f2ad20aad4669b31c221428f`, native packages CI
  `47539695041` failed only Android job `145734967171` after release build, at the concurrent
  one-winner assertion; general CI `47539695077` passed all seven jobs. A new pushed CI run is the
  next bounded experiment. Do not treat the local macOS checker pass as a root-cause result.
- `dotnet build --no-restore` passed. The first full Desktop.Check run failed at the existing
  `native-form-clears-inputs-and-rejects-detached-actions` malformed-success-response assertion;
  the second full run passed all checks, including the stronger capability scenario. Preserve both
  outcomes and leave the Android concurrency failure open.
  Android checker, bash syntax, ShellCheck, and strict fixture TSC logs/exits are under
  `/tmp/harness-verification-fixes-integration-20261205/`.
- Local signed APK proof from the separate approved run remains artifact-only and unsigned/published
  release acceptance stays open. Native Chat paging/picker work is still active separately.

## Latest integration checkpoint (journal and native board, 2026-12-05)

- The clean integration base was `81078f650628772b754dfd526978abaa7a5ba44b`, equal to
  `origin/feat/platform-completion-20261204`. Parent general CI `47536526210` and native packages
  CI `47536526225` both passed all seven jobs on that exact head; the native artifacts are unsigned.
  The earlier general run was cancelled when a later head superseded it; that cancellation was
  concurrency behavior, not an observed test timeout. PR #12 remains a draft.
- The reviewed SQLite checkout-publication journal transitions and three tests are integrated in
  `zig/src/runtimes/checkout_owners.zig`. This remains DB storage only: no Git or filesystem
  publisher, checkout, sandbox, launch, heartbeat, or route claim was added. The pinned Zig 0.17.0
  formatter passed; full ReleaseSafe tests passed 803/803 across 16/16 steps and a fresh ReleaseSafe
  build passed 8/8. Source, compiler, commands, logs, and numeric exits are under
  `/tmp/harness-journal-board-integration-20261205/zig/`; the candidate's named and repository
  parity runs are under `/tmp/zig-checkout-journal-proof/` (7/7 named tests and 37/37 total).
- The reviewed `BoardView.ShowNoSelection` fix is integrated with a focused first-create boundary
  in `WorkspaceCheck.cs`. The test deselects the seeded task, settles a real board read, waits for
  the fixture's HTTP 201 receipt, and holds/releases the ensuing real task-list response. Restoring
  the original `BoardView.cs` made the full check fail at the intended status assertion; the fixed
  source passed the full Desktop.Check suite. Build and raw logs/exits are under
  `/tmp/harness-journal-board-integration-20261205/desktop/`.
- Two native Chat access findings have green proof: removed private-group membership returns a real
  history GET 404 and the 30-second fallback clears group/history/thread/member/draft state while a
  real org socket remains active; removed org membership clears the old view and scopes the
  replacement picker. Findings 3 (paging) and 6 (pickers) remain open. No Chat source was copied;
  `POST /api/channels/:id/messages` remains 501 and there is no native wake consumer. Proof and
  boundaries are in `/tmp/native-chat-access-remaining-proof/passover.md`.
- A prior full Desktop.Check attempt failed at the existing hashless task-editor assertion near
  `WorkspaceCheck.cs:342`, before the new create boundary. The final complete run passed; the
  intermittent assertion is preserved in `initial-fullcheck-failure.log` for root follow-up and was
  not changed as part of this integration.
- The changes are split into the journal and native UI commits. One normal push is authorized;
  verify the new-head CI, remote equality, and draft PR #12 after the push.

## Earlier integration snapshots (2026-12-05)

- The clean starting head was `de7cf945e1b066d79cca3c85c0bbf3299bd76957`, matching
  `origin/feat/platform-completion-20261204`. Earlier in this session the chat and wake helper
  commits `cba89397` and `de7cf945` were pushed; this checkpoint is the next bounded native store
  slice. Native packages run `47533637578` passed all seven jobs and produced unsigned artifacts.
  General run `47533637548` remains in progress: conformance, TypeScript, UI, iOS, and Linux Zig
  passed; macOS Zig job `145716158713` is running and Android job `145716158705` failed dependency
  downloads with HTTP 429. Retry only after the general run finishes, and only if Android is the
  remaining failure. PR #12 remains a draft pending live verification after this push.
- The approved checkout ownership store is integrated in `zig/src/runtimes/checkout_owners.zig`
  with one test discovery import in `zig/src/main.zig`. It persists validated owner/attempt mapping
  for migration 043, detects validation/collision conflicts, supports observed-revision ready
  transitions, and includes four embedded real-SQLite tests. It does not create checkout files or
  wire publisher, journal, sandbox, launch, heartbeat, or route effects. Candidate named tests
  passed 4/4; focused combined ReleaseSafe tests passed 31/31. In primary, owned-file formatting
  passed, the full ReleaseSafe suite passed 800/800 (16/16 steps), and a fresh ReleaseSafe build
  passed 8/8. Logs and numeric exits:
  `/tmp/zig-checkout-owner-proof/`; integration logs:
  `/tmp/harness-checkout-owner-integration-20261205/`.
- The reviewed embedded Preact desktop-consent slice is integrated across its 18 approved files,
  including the Solid auth ownership/timer fixes. The browser consent tests cover both UI shells;
  default Solid E2E passed 174/174, and embedded Preact consent E2E passed 21/21 against the
  fingerprinted `/_bun/client/index-000000004513bd38.js` bundle (SHA-256
  `b524797820615c5fe4c9800dc76322c26bf4f9c434bf4f2092138d64291b516f`). UI check passed. The
  initial full-suite run exposed four mobile landmark assumptions and one service-worker-controlled
  frame request; those test-only corrections are limited to `ui/e2e/fixtures.ts` and
  `ui/e2e/desktop-auth.spec.ts`. Browser proof does not establish native client callbacks, physical
  authenticator behavior, or native account sign-in.
- The approved native wake storage prerequisite is integrated in `zig/src/heartbeat/repo.zig` and
  the test import in `zig/src/main.zig`. ReleaseSafe tests passed 784/784 across configured test
  roots; the fresh ReleaseSafe build passed 8/8 steps. Binary SHA-256:
  `996c31bca2116ba684e204a8ae0ca8e36a44a6042c9cfc3c759d173d38c1189e`. This is storage only: the
  native wake consumer is absent and `POST /api/channels/:id/messages` remains 501.
- The reviewed chat message data helpers are integrated in `zig/src/chat/parse.zig` and
  `zig/src/chat/repo.zig`; the reviewed wake triage helper and shared JSON text wrapper are in
  `zig/src/laya/wake.zig`, `zig/src/laya/task.zig`, and `zig/src/logs/text.zig`, with a test-only
  import in `zig/src/main.zig`. The combined ReleaseSafe server test runner passed 796/796 and the
  fresh ReleaseSafe build passed 8/8. Binary SHA-256:
  `47bfd50b82f1caf25df7bac5d11afc5625c29235e0f6c3efee7821594009cff8`. Owned-file formatting
  passed. The repository-wide formatter attempt only reported eight cached `zig-pkg` files. Exact
  logs and exits: `/tmp/harness-message-helper-integration-20261205/`.
- These are unwired prerequisites only. The message POST remains 501; there is no native wake
  consumer, launch preparation, executor, or lifecycle integration. The separate .NET chat access
  review remains in `/Users/linasjusys/.codex/worktrees/native-chat/harness/proof/tmp/native-chat-access-proof/`.
- The normal pre-push hook and push are pending. New-head CI and PR #12 draft state need verification.
- Remaining platform work includes the seventh chat HTTP route, full 201-route Zig parity,
  sandbox/MCP/WebSocket parity, private-Git runtime/publication, real sandboxed-agent proof,
  Windows/Linux app-window and installed-package behavior, native chat/wake execution, trusted
  signing, and phone approval. Full message HTTP publication and native wake execution remain open.

## Earlier integrated checkpoints (2026-12-05)

- The approved Zig chat slice now covers scoped channel/member/message reads, immediate channel
  provisioning and startup backfill, actor-scoped mark-read, private group creation, and idempotent
  same-org direct messages. Group and DM scope checks run before the write transaction and are
  repeated inside it; constraint failures are classified before rollback. The conformance fixture
  now waits for public `/api/health` after the listening line, which comes before first-run enrollment
  writes to SQLite. `c2-chat-read` passed 7/7 with 87 assertions on TypeScript and Zig in normal and
  randomized seed-3 order; `c2-chat-conversations` passed 3/3 with 52 assertions on both runtimes in
  both orders. Full TypeScript conformance passed 124/124 with 1,800 expectations. Zig fmt, build
  check, Debug and ReleaseSafe server test roots, and a fresh ReleaseSafe build passed. The one
  remaining chat write route, `POST /api/channels/:id/messages`, is still 501; full 201-route parity,
  sandbox, MCP, and WebSocket semantics remain open. Evidence and numeric exits:
  `/tmp/harness-chat-conversation-integration-20261205/`.
  Fresh primary Zig binary SHA-256: `efa8515c7209241df421a35936c00ab2e8d44b5afda123af0872f043b238b2a2`.
  The clean pushed base was `1ed275e6e461417c865fe5af5c5ee8749c7d4816`; general CI
  `47516215727` failed only the held-writer conformance fixture, now fixed locally. Native CI
  `47516215729` was last observed running. The normal push hook and new-head CI remain pending.
- The approved desktop browser-session API guard is integrated: JSON passkey-options, approve, and
  deny actions require the browser session id shown to the user; any supplied session header is
  validated for other Accept values, while legacy non-JSON clients may omit it. Focused desktop
  auth tests passed 14/14 with 161 expectations; contract freshness passed 4/4 with 36 expectations.
  The Solid desktop consent checkpoint is now integrated, with explicit approve/deny, request-bound
  passkey step-up, expiry handling, session revalidation, and a latched callback transition. On this
  head `bun run check` passed (Biome 322 files, TypeScript, 32 UI tests/91 expectations, production
  build) and full `bun run e2e` passed 170/170, including 17 consent cases. Chromium uses its virtual
  authenticator and an HTTP fixture verifies separate-cookie redemption/replay; this does not prove
  physical authenticator behavior, Preact/provider-link consent, native callbacks, or full native
  account sign-in. Logs and numeric exits: `/tmp/harness-solid-consent-integration-20261205/`.
  The primary base was clean at `f4db1028133aae6fc5cb2b0c144bbdce5481e9c0`; general CI
  `47505492855` and native packages CI `47505492854` passed all seven jobs on that base and produced
  unsigned artifacts. Normal pre-push hooks, commit/push of this head, and new-head CI remain pending.
  Full 201-route Zig parity and WebSocket semantics remain open; the remaining message POST is not
  part of this bounded chat-write checkpoint.
- The reviewed macOS monitor/session follow-up is integrated from the frozen 12-path source archive;
  the original nine-file slice was already present at the primary base. Fresh pinned Zig 0.17
  ReleaseSafe build passed, and the full Swift suite passed 42/42 against that newly built binary
  from a fresh scratch path (5 HarnessKit, 11 MonitorLoadGate, 26 TypeScript server tests).
  Binary SHA-256 and full log: `/tmp/harness-macos-monitor-integration-20261205/current-zig-proof/`.
  This covers headless code paths only. Native window/VoiceOver, installed app, trusted signing,
  native authentication, and full combined SQL044 native packaging proof remain open. The new push
  and CI are pending; prior CI runs are not evidence for this head.

## Earlier delivery notes (2026-12-05)

- Desktop browser-auth backend prerequisite is integrated from the reviewed 17-file content archive
  (SHA-256 `978045aba2c7bc821276a6c88c3f66dda555562bd678cdf91454a27e554b7e79`), plus the approved
  Vite middleware typing correction. JSON desktop decisions return the redirect payload with HTTP
  200 when requested as JSON, browser OIDC resume uses a one-use origin-bound pending ID, and the
  shared generated contract includes the decision response schema; related cache versions were
  updated in the service workers. Candidate focused auth/store/
  OIDC/UI-dist tests passed 54 tests; the final UI check passed lint (320 files), typecheck, 32 tests
  with 91 expectations, and build. Full UI E2E passed 153/153. Actual canonical root requests to
  Bun with built UI, Bun embedded fallback, Vite dev, and Vite preview each returned 200 HTML with
  `frame-ancestors 'none'`, `X-Frame-Options: DENY`, and `Referrer-Policy: no-referrer`. Logs and
  numeric exits: `/tmp/harness-browser-backend-integration-20261205/`. Direct embedded `/_app` was
  not checked, so its frame/referrer headers remain unverified. This was the backend prerequisite
  checkpoint; the later Solid browser consent UI checkpoint is recorded above. Native Windows/Linux
  callbacks and full account sign-in remain open. CI after this push is pending. The preceding
  general CI run
  `47493360470` failed the memory-create list refresh E2E; this delivery includes that refresh and
  the passing full E2E rerun. Native packages run `47493360467` passed all seven jobs before this
  delivery.
- Desktop lock fixture coordination fix is integrated from the content-only reviewed archive. The child writer atomically publishes readiness, waits until the parent enters the real transaction, expires the browser session while holding SQLite’s real write lock, then releases it after expiry. The test verifies the session was live before the operation, confirms transaction entry, checks redemption/approval remain rejected and authorization rows stay unchanged, and requires the writer to exit successfully. Three separate focused file runs passed 2/2 tests and 11 expectations each; the combined lock/repository/migration run passed 11 tests and 75 expectations. Normal pre-push gates are pending. This proves the fixture reaches the intended lock-wait race and correct authorization behavior, not the precise cause of the earlier CI failure. Proof: `/tmp/desktop-lock-coordination-proof/PROOF.md`; safe one-file archive SHA-256 `7a680deee17b14f58e7f1dcb3d0fba2d4336a69e23d6d381f7af2ac494f1a073`.
- Zig realtime stress fixture EINTR handling and failure diagnostics are integrated from the
  reviewed one-file archive. Interrupted `poll` retries against its original two-second monotonic
  deadline and connection completion requires `POLLOUT` plus `SO_ERROR == 0`. Existing publisher
  threads, 25 rounds, handshake/frame checks, and zero-connection assertion remain unchanged. The
  candidate passed Zig 0.17 formatting, focused ReleaseSafe stress (30/30 steps), full ReleaseSafe
  tests (779/779), and diff check. In primary, the focused run passed 27/27 tests (16/16 build
  steps) and the full run passed 779/779 tests (16/16 build steps). This corrects the demonstrated EINTR connect-completion bug; it
  does not explain the remaining intermittent HTTP handshake timeouts or claim full CI recovery.
  No deterministic signal-injection test was added. Proof: `/tmp/zig-peer-eintr-proof/PROOF.md`;
  integration logs: `/tmp/harness-zig-peer-integration-20261205/`.
- Memory note deletion refresh is integrated in the two UI components and its E2E regression.
  After the real DELETE succeeds, the selected note view reloads both list and organisation facets;
  it only changes the URL when the deleted note is still selected. The regression checks the real
  note row and facet, forwards the real WebSocket while filtering memory frames, and keeps the
  confirmation, list URL, and empty-state assertions. In primary, `bun run check` passed (Biome 320
  files, TypeScript, 32 UI tests, Vite build), and `bun run e2e` passed all 153 Playwright tests
  including this deletion regression. Captured command output and numeric exit codes:
  `/tmp/harness-memory-delete-integration-20261205/`. This confirms the local UI deletion-refresh
  race is fixed; it does not establish that generic initial page loads catch every missed WebSocket
  update.
- The most recent pre-integration general CI run `47480752865` failed on macOS Zig with 947/948
  steps; fmt passed and the combined full-tests/build step failed. Native packages passed all seven
  jobs. New-head CI after this push is separate evidence. The precise failing Zig test/error from
  run `47480752865` was not captured.
- Reviewed MCP fixture ownership fix integrated from the exact two-file source archive. Both test
  listeners now bind to `127.0.0.1`; readiness requires a unique fixture response, and an occupied
  advertised port has a regression test. Focused MCP tests passed 8/8 with 13 expectations and
  targeted Biome passed. This fixes a reproduced test-fixture address ownership defect; the
  historical competing responder is unidentified, and this is not evidence of a production auth
  defect or its cause. Normal pre-push full backend gate, push, and new-head CI remain pending.
  Logs: `/tmp/harness-mcp-listener-integration-20261205/`.
- Desktop authorization now has six HTTP routes integrated with schema migration 044. On the
  integrated source, the focused desktop auth/store/passkey/HTTP and contract tests passed 58 tests
  with 1,523 expectations. The contract test confirms the generated 201-route inventory and the six
  desktop routes; mutating desktop routes require the actual Origin guard and step-up enforces the
  user-verification policy. This API checkpoint did not prove browser consent/resume, native
  callbacks, or end-to-end account sign-in; the later browser UI checkpoint is recorded above.
  Logs for this integration are in `/tmp/harness-desktop-auth-http-integration-20261205/`.
- The earlier store/migration validation remains separate: 32 focused auth/store tests with 1,148
  expectations; three C2 board scenarios passed 16 tests/167 expectations on TypeScript and freshly
  built Zig; Zig ReleaseSafe passed 948 tests (779 server), and its corpus fixture passed 75 tests.
  These historical counts are not rerun by the HTTP slice.
- Earlier general CI `47460042689` and native packages CI `47460042704` each passed all seven jobs
  on `f399eec`; both produced unsigned artifacts and predate the desktop auth store. CI for the
  current integration commit is pending.
- TypeScript task effects are integrated in `c466c974` across the six approved board/heartbeat
  files. The final `bun run check` passed 2,365 tests with 0 failures and 9,011 expectations across
  324 files; both SQLite fault paths were reproduced and their retry behavior is covered. Focused C2
  board-write/effects conformance passed 15/15 tests and 140/140 expectations on TypeScript.
- The integrated Zig slice adds board writes, committed heartbeat effects, and queued task triage.
  Fresh review fixes the SQLite writer-lock timestamp race and waits for triage completion in the
  conformance assertions. The candidate passed 779/779 ReleaseSafe server tests, a fresh
  ReleaseSafe build, and the three C2 board suites on TypeScript and Zig (16/16 tests, 167
  expectations each). Full Zig contract parity and sandbox execution remain open. Native Task 3
  field editing is integrated in `4f310c73`; target-OS GUI proof remains open.

The primary checkout is `/Users/linasjusys/harness` on `feat/platform-completion-20261204`. The
bounded Zig board-read slice is integrated in commit `e2b56e19` (`feat: add Zig board read routes`):
`GET /api/projects/:id/tasks`, `/members`, `/deps`, and `GET /api/tasks/:id`. Project scope is
resolved before querying SQLite. The shared HTTP scenario passed all 7 tests and 57 expectations
against both TypeScript and Zig. The focused name filter reached the new board scope/wide-number test; its matching server run had 27 tests versus 26 with a nonmatching filter. This is
only the read slice, not full Zig parity.

At base `be339be3`, the backend check passed 2,357 tests across 322 files, and the normal source
pre-push check passed. The latest recorded CI attempt on that base had successful general CI run
`47366464220` and native packages run `47366464193`. These are pre-slice results; the new push's
hooks and CI are separate evidence.

Conditional backend task edits are integrated in `392abe18` (`feat: reject stale task edits`):
task details expose an edit hash, and PATCH accepts an optional base hash, rechecking write scope
and applying the hash comparison and update inside one immediate SQLite transaction. The matching
lease timing test fix is `2983dfba` (`test: wait for elapsed time before renewing a lease`). Focused
board/realtime and lease tests passed. At base `a991e8fe`, general CI run `47379836703` and native
packages run `47379836771` both had all seven jobs successful. The current remote feature head
`5f1fe58e` also had successful general CI `47392845564` and native packages CI `47392845514`
(all seven jobs each); both predate this native Task 2 commit.

The normal backend gate for the delivered Task 2 state passed 2,365 tests with 0 failures and 9,011
expectations across 324 files; all quality hooks passed.
The delivery push completed at `4ee56d3d`; local and remote feature heads matched, and PR #12
remains a draft. The normal pre-push hook passed its selected Android, iOS, and protected-branch
checks. `deps`, `dup`, `knip`, `size`, `test`, and `typecheck` were skipped because the push had no
matching files, so they are not backend gate evidence. Fresh CI runs `47412168186` (general) and
`47412167926` (native packages) were queued for this earlier head. Later general CI run
`47451135016` and native packages run `47451135003` each passed all seven jobs on remote feature
head `50b0414e`; both produced unsigned artifacts and predate the current Zig integration. Check
CI again after the new push. Local .NET integration proof is recorded above and remains separate
from those workflows.

At the clean feature base `be81808d`, both GitHub workflows had all seven jobs successful. Native
Task 3 field editing is integrated in `4f310c73`. On that integrated head, Desktop and
Desktop.Check Release builds had 0 warnings and 0 errors, Core.Check passed 8/8 against the existing
Zig binary, the full Desktop.Check passed against the TypeScript fixture, and strict standalone
fixture TSC exited 0. Logs are in `/tmp/harness-task3-integrated-*.log`. These local results do not
prove a Windows/Linux GUI install; check PR workflows separately for CI status.

## Other active checkpoints

- Private Git storage is integrated in `f8b624e`; migration 043 tracks owner revisions and
  publication generations. The desktop authorization store and schema migration 044 are now
  integrated; desktop auth routes and client sign-in are still open. This storage contract is not
  yet wired into runtime checkout creation or live publication. Continue from
  `docs/superpowers/plans/2026-12-04-private-git-storage.md`; rehearse legacy linked-worktree
  adoption only while quiescent, preserving index, dirty/untracked files, and operation state.
- Owned Linux VM `harness-git-0becac68-99dd-47b3-848e-9b47d8eafeca` (ID
  `01M8ZXKFJVMR417FQ9TY5BRMHS`) is Debian 12 ARM64 with host shares and SSH forwarding disabled.
  Keep it for this goal and do not touch unrelated machines. Its toolchain is Node 22.12.0,
  Bun 1.4.4, SRT 0.0.81, distro Git 2.39.5, and built Git 2.54.0. The private-Git prototype
  passed 108 assertions on each Git version, including publication visibility, exact-OID import/CAS,
  conflict/delete recovery, and dirty-index/untracked retention. Logs and temporary driver are in
  `/tmp/harness-private-git-proof-9okJ7r/`; this is prototype evidence, not product/runtime proof.
- Native workspace Task 2 actions/realtime (`48469c84`) and Task 3 field editing (`4f310c73`) are
  integrated. The editor uses conditional saves and keeps stale drafts for explicit review, reapply
  or reload. Headless checks do not prove Windows/Linux GUI or installed-package behavior. Continue
  from `docs/superpowers/plans/2026-12-04-native-workspace.md`; passkey/OIDC, browser sign-in, chat
  and admin remain open.
- Android signer compatibility for V3.0 output is verified by native packages run `47366464193`,
  all 7 jobs successful, including Android helper job `145157521388`. CI used temporary keys and an
  unsigned artifact; trusted signing remains unverified. Earlier signer failures on runs
  `47350604723` and `47354627619` are resolved. No private signing identity was accessed.

## Remaining work

- Zig's 201-route contract parity, sandbox, MCP/WebSocket, and full shared conformance remain open.
- Windows/Linux app-window behavior, browser sign-in, chat, admin, and target-OS package checks
  remain open.
- Private Git checkout/runtime integration, live publication and recovery, SRT regression, and
  quiescent legacy worktree adoption remain open.
- Installed-package task/sandbox proof and trusted signing remain open. Apple and Windows signing
  identities and restricted signing infrastructure are unavailable; no credentials were accessed.
- Preserve the existing native workspace and macOS evidence in `tasks/todo.md`; neither proves
  target-OS window behavior or completes the full platform goal.

## Next steps

1. Check CI for the current feature head and keep PR #12 in draft.
2. Continue only approved platform scope; record local, CI, package, and live evidence separately.
