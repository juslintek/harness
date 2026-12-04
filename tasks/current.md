# Current goal checkpoint

## Scope and permissions

Complete the platform work across Bun/web, Zig parity, native clients, packaging, and runtime proof.
Commit and push verified changes to `feat/platform-completion-20261204` and draft PR #12 only. Do not
merge `main`, tag, publish, purchase identities, access signing credentials, or deploy production.
Keep unverified acceptance items open.

## Current integration

## Latest delivery (2026-12-05)

- TypeScript task effects are integrated in `c466c974` across the six approved board/heartbeat
  files. The final `bun run check` passed 2,365 tests with 0 failures and 9,011 expectations across
  324 files; both SQLite fault paths were reproduced and their retry behavior is covered. Focused C2
  board-write/effects conformance passed 15/15 tests and 140/140 expectations on TypeScript.
- The Zig heartbeat cap-log OOM boundary fix and restored per-member rolling-hour assertion remain
  uncommitted in the Zig worktree pending fresh review. The native test build reports 765/765 tests
  passed in its main test artifact; the standalone build passed 8/8 steps. The same two C2
  board-write/effects scenarios passed 15/15 tests and 140/140 expectations against the final Zig
  binary. Full contract parity remains open. Native Task 3 editor work is unmerged, with three new
  review fixes still underway.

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

The latest backend full gate used a temporary observational preload during the test phase: 2,362
tests passed, none failed, all 8,996 expectations passed across 323 files; lint, typecheck, knip,
dependency, duplicate, and size checks also passed. This run observed but did not change MCP
authorization. A preceding normal uninstrumented full gate had one unexplained MCP 401 in
`mcp/tools-lessons.test.ts`; the cause remains open. See `/tmp/native-task-edit-contract-logs/auth-observed-valid-001/`
and `/tmp/native-task-edit-contract-logs/native-task-edit-auth-observed-diagnostic.tar.gz`.
The delivery push completed at `4ee56d3d`; local and remote feature heads matched, and PR #12
remains a draft. The normal pre-push hook passed its selected Android, iOS, and protected-branch
checks. `deps`, `dup`, `knip`, `size`, `test`, and `typecheck` were skipped because the push had no
matching files, so they are not backend gate evidence. Fresh CI runs `47412168186` (general) and
`47412167926` (native packages) were queued for this head. Local .NET integration proof is recorded
above and remains separate from those workflows.

## Other active checkpoints

- Private Git storage is integrated in `f8b624e`; migration 043 tracks owner revisions and
  publication generations. Desktop auth is reserved as migration 044. This storage contract is not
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
- Native workspace Task 2 is integrated in `48469c84` (`feat: add native task actions and live updates`):
  create/subtask/move/comment/checkout-release/dependency controls, one-shot realtime updates,
  coalesced refresh, and access/uncertain-write guards. Desktop Release and Desktop.Check Release
  builds passed with 0 warnings/errors; Core.Check passed 8/8 against the existing Zig binary; the
  full Desktop.Check passed against the primary TypeScript fixture; strict standalone fixture TSC
  passed. Logs are in `/tmp/native-task2-delivery-20261204-214132/`. These are headless macOS checks,
  not Windows/Linux window or installed-package proof. Continue from
  `docs/superpowers/plans/2026-12-04-native-workspace.md`. Native Task 3 editor UI, passkey/OIDC,
  browser sign-in, chat, and admin remain open.
- Android signer compatibility for V3.0 output is verified by native packages run `47366464193`,
  all 7 jobs successful, including Android helper job `145157521388`. CI used temporary keys and an
  unsigned artifact; trusted signing remains unverified. Earlier signer failures on runs
  `47350604723` and `47354627619` are resolved. No private signing identity was accessed.

## Remaining work

- Zig's 195-route contract parity, sandbox, MCP/WebSocket, and full shared conformance remain open.
- Task 3 native editor UI, Windows/Linux app-window behavior, browser sign-in, chat, admin, and
  target-OS package checks remain open.
- Private Git checkout/runtime integration, live publication and recovery, SRT regression, and
  quiescent legacy worktree adoption remain open.
- Installed-package task/sandbox proof and trusted signing remain open. Apple and Windows signing
  identities and restricted signing infrastructure are unavailable; no credentials were accessed.
- Preserve the existing native workspace and macOS evidence in `tasks/todo.md`; neither proves
  target-OS window behavior or completes the full platform goal.

## Next steps

1. Track CI runs `47412168186` and `47412167926` against head `4ee56d3d`; keep PR #12 in draft.
2. Continue only approved platform scope; record local, CI, package, and live evidence separately.
