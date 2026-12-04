# Current goal checkpoint

## Scope and permissions

Complete the platform work across Bun/web, Zig parity, native clients, packaging, and runtime proof.
Commit and push verified changes to `feat/platform-completion-20261204` and draft PR #12 only. Do not
merge `main`, tag, publish, purchase identities, access signing credentials, or deploy production.
Keep unverified acceptance items open.

## Current integration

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
- Native workspace checkpoint remains limited to read-only org/project/task work and API
  foundations. Continue from `docs/superpowers/plans/2026-12-04-native-workspace.md`. Native board
  action controls have four fresh review findings and remain uncommitted and unapproved. The
  existing macOS Swift suite passed 21/21; Avalonia checks ran headless on macOS, so Windows/Linux
  window behavior remains open.
- Android signer compatibility for V3.0 output is verified by native packages run `47366464193`,
  all 7 jobs successful, including Android helper job `145157521388`. CI used temporary keys and an
  unsigned artifact; trusted signing remains unverified. Earlier signer failures on runs
  `47350604723` and `47354627619` are resolved. No private signing identity was accessed.

## Remaining work

- Zig's 195-route contract parity, sandbox, MCP/WebSocket, and full shared conformance remain open.
- Native board action controls are unapproved and incomplete. Windows/Linux app-window behavior,
  native editor, browser sign-in, chat, admin, and target-OS package checks remain open.
- Private Git checkout/runtime integration, live publication and recovery, SRT regression, and
  quiescent legacy worktree adoption remain open.
- Installed-package task/sandbox proof and trusted signing remain open. Apple and Windows signing
  identities and restricted signing infrastructure are unavailable; no credentials were accessed.
- Preserve the existing native workspace and macOS evidence in `tasks/todo.md`; neither proves
  target-OS window behavior or completes the full platform goal.

## Next steps

1. Finish normal pre-push hooks for this integration and capture their exit status and log.
2. Push the feature branch without force, verify the remote SHA and PR #12 head, and record new CI
   runs without merging.
3. Continue only approved platform scope; record local, CI, package, and live evidence separately.
