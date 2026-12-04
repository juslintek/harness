# Current goal checkpoint

## Scope and permissions

Finish the full platform goal: Bun/web, native Zig parity, macOS features, Windows/Linux native
widget screens, real package/runtime proof and signed native release preparation. The user chose
native widgets on 2026-12-04; do not substitute a web wrapper. Commit and push verified work.
Do not merge main, publish releases, deploy production or purchase identities. Apple/Windows
trusted signing identities are unavailable. Keep incomplete gates open.

## Integration checkout

`/Users/linasjusys/harness`, branch `feat/platform-completion-20261204`. The storage implementation
is `f8b624e` (`feat(runtimes): add generation-safe checkout publication store`). The latest source
integration push is `cdc1ab3eabf8ff6c6260dac515b97be3a8777704`; it includes the Android diagnostic
change (`2c02d365`), memory batching (`16019c0d`), database-owned runtime shutdown (`bc853999`),
and the reviewed native workspace checkpoint (`cdc1ab3e`). The macOS checkpoint is committed as
`ddc6795` (`feat(desktop): add macOS runs and approvals`), and the .NET checkpoint as `d1d9789`
(`feat(desktop): add native Windows and Linux client`).

The final backend `bun run check` passed 2,357 tests across 322 files in 202.81s; log
`/tmp/harness-backend-final-check-20261204.log` (exit 0). Lint reported two existing warnings and
11 infos; typecheck, Knip, dependency, duplicate (0 clones) and size checks passed. The normal
pre-push hook after integration repeated all backend checks successfully; its log is
`/tmp/harness-platform-final-source-push-20261204.log` (exit 0, tests 2,357/0 across 322 files).

The macOS integration passed `swift test` 21/21; log `/tmp/harness-macos-integrated-swift.log`.
The reviewed Windows/Linux .NET changes from `b3d16295`, `72b1d1e`, `96d7b7f`, `0ea78ce`,
`6ef2dcc` and `a3a6ef2` are integrated in primary and committed as `d1d9789`. Release builds of Desktop, Desktop.Check and
Core.Check passed with zero warnings or errors. Desktop.Check passed 10/10 and Core.Check passed
8/8 with `HARNESS_BIN` set to the separately built Zig binary; logs are
`/tmp/harness-desktop-check-primary.log` and `/tmp/harness-core-check-primary.log`. Avalonia UI
coverage was Headless on macOS, not a Windows/Linux app-window run. The three reviewed
`docs/superpowers/` planning files are committed in `ac2bd58`.
An earlier pre-push on the native-release-only push ran `android-test`, `ios-test`, and
`protected-branches` successfully;
`deps`, `dup`, `knip`, `size`, `test`, and `typecheck` reported no matching push files. The GitHub
connector found no push workflow runs or combined statuses for `fab58981`; CI is configured for
pull requests or main pushes. Draft PR #12 (`https://github.com/juslintek/harness/pull/12`) is
open. At source SHA `cdc1ab3eabf8ff6c6260dac515b97be3a8777704`, CI run `47341169156` is in progress
and native packages run `47341169154` is queued. Earlier evidence remains: TypeScript run
`47317292709` failed in the memory access shutdown hook at 2,352/1; native packages run
`47325873145` failed on the older `8b01f291` head; and diagnostic run `47338769610` on `2c02d365`
failed job `145060891330` because the signer output had an empty parsed certificate digest
(expected 64 hex characters, found 0), with apksigner 0.9, OpenSSL 3.5.5 and JDK 21.0.13.1. The
local real-APK self-check passed its version-output filtering and signer-mismatch regression, but
that is diagnostic evidence, not a fix for the CI signer-format failure. Superseded or cancelled
runs remain separate evidence. Commit `44beb64c` accepts the SDK-scoped v3.1 signer format while
requiring exact certificate SHA-256 digests and rejecting malformed, mixed, and conflicting output.
The real-APK self-check passed on macOS and Linux with legacy and SDK-scoped signer output,
including repeated SDK ranges, certificate mismatch and refusal cases. Logs:
`/tmp/harness-android-signer-formats-final-mac-20261204T135528Z-88327.log` and
`/tmp/harness-android-signer-formats-final-linux-20261204T135608Z-89873.log`. Hosted native
packages run `47350604723` on `ec5cc917` built the release APK but failed the signing-helper check
with an empty parsed certificate digest. The follow-up added bounded, shell-escaped verifier output
and a privacy assertion, but did not handle the later-observed V3.0 signer prefix. The current
compatibility fix covers that format; hosted verification is pending.

Native packages run `47354627619` on the older primary head `0ed703e` passed `assembleRelease`,
then job `145115798629` failed the Android release signing helper on the hosted `V3.0 Signer:`
output. The fingerprint is intentionally not recorded. The approved fix is source commit
`3d2688c` and is integrated with the native workspace API head. The full local checker passed
against the existing unsigned APK at `/tmp/android-v3-signer-final-20261204-r4/checker.log`
(exit 0); this uses a synthetic V3.0 output-format fixture delegated through real APK signing,
not a reproduction of Android's hosted V3.0 tool output. Bash syntax, ShellCheck, workflow YAML
parsing and `git diff --check` also passed. Hosted verification of this fix is pending. Separate
CI run `47354627679` hit Maven Central HTTP 429 while Android unit/build jobs fetched
`kotlin-reflect:2.0.21` and JetBrains annotations `13.0`; its workflow UI was cancelled and the
other jobs passed. This remains separate from the signer-format failure.

## Active worktrees

- Native UI/Core source is integrated in primary through commit `a3a6ef2`; source review findings
  are resolved. Desktop/Core checks now pass 10/10 and 8/8, including an independently enforced
  stalled-child deadline. Target Windows/Linux runtime UI and package checks remain open.
- Private owner store is integrated in `f8b624e` from `/Users/linasjusys/.codex/worktrees/private-git-owner-store/harness`,
  branch `feat/private-git-owner-store`, source commit `d357203dea0f508c566ee143f1675a314cc1c009`.
  Migration 043 contains monotonic owner revisions and distinct publication generations; stage,
  ready, finish, and conflict updates use the observed owner snapshot, and finish returns its own
  `UPDATE ... RETURNING` result. Fresh review found no remaining storage-scope issue. A mutation
  check bypassing the revision guard made the delayed-stage ABA test fail; the exact file was
  restored byte-for-byte, then the 20 focused SQLite tests passed. Primary integration also passed
  those 20 tests / 88 assertions in 1.13 s; commit hooks ran Biome and commitlint. The worker's full
  `bun run check` reported 2,353 tests passing across 321 files plus Knip, dependency, duplicate,
  and size gates. No durable full-gate log path was retained. This is storage only, not a real Git
  reservation, clone, live publisher, runtime integration, or legacy conversion.
- Native workspace checkpoint 1 is integrated as `cdc1ab3e` from reviewed source commit
  `96910c3a`. The read-only org/project/task workspace passed on the primary checkout: .NET 10.0.403
  Release builds of Desktop and Desktop.Check had 0 warnings/errors; fixture typecheck passed;
  Core.Check passed 8 scenarios and Desktop.Check passed 11, including the real TypeScript fixture's
  owner/grantee project selection, task inspection, A-B-A response race, held project-list response,
  and revoked-project clearing. Logs: `/tmp/harness-desktop-check-release-20261204.log`,
  `/tmp/harness-core-check-primary-integration-20261204.log`,
  `/tmp/harness-desktop-check-primary-integration-20261204.log`, and
  `/tmp/harness-workspace-fixture-typecheck-20261204.log`. The check ran under Avalonia Headless on
  macOS; Windows/Linux app-window behavior remains unverified. Native action controls and the
  realtime UI consumer, chat, admin, browser passkey/OIDC, target-OS testing and signing remain open.
- The API-only native workspace foundation is integrated in primary from approved source commit
  `95adabf99c650113c3fcab251fa8fb726961fee2`. It adds typed task writes and the authenticated
  one-shot realtime API plus real-fixture checks. It does not claim native board action controls;
  those remain in progress in the isolated native-workspace worktree. Primary Desktop and
  Desktop.Check Release builds, Core.Check Debug and Release, Desktop.Check Debug and Release,
  and strict `workspace-fixture.ts` typecheck passed on .NET SDK 10.0.403/Bun. Logs:
  `/tmp/harness-native-board-api-primary-desktop-build-20261204.log`,
  `/tmp/harness-native-board-api-primary-desktop-release-20261204.log`,
  `/tmp/harness-native-board-api-primary-desktop-check-release-build-20261204.log`,
  `/tmp/harness-native-board-api-primary-core-debug-20261204.log`,
  `/tmp/harness-native-board-api-primary-core-release-20261204.log`,
  `/tmp/harness-native-board-api-primary-desktop-check-20261204.log`, and
  `/tmp/harness-native-board-api-primary-desktop-check-release-20261204.log`, plus
  `/tmp/harness-native-board-api-primary-fixture-tsc-20261204.log`. Desktop.Check used Avalonia
  Headless on macOS; Windows/Linux window behavior remains unverified.
- Native release preparation is integrated from `/Users/linasjusys/.codex/worktrees/native-release-preparation/harness`
  as `5661d45`, limited to six approved files. Evidence includes Android release APK signing,
  concurrent key creation/signing, checksum recovery and refusal checks; .NET 10.0.403 Release
  publishes for win-x64, linux-x64 and linux-arm64; universal macOS Swift/Zig/UI builds; and a fresh-
  HOME macOS package health/shutdown check. The Android check used a temporary key; the existing
  developer key was not read or changed. Signed runner access controls and Apple/Windows identities
  remain unconfigured external gates. This is release preparation, not signed-release or end-user
  installation proof. The six-file commit did not change the existing tag release workflow. The
  Android real-APK diagnostic self-check passed locally; log `/tmp/harness-android-signer-diagnostic-proof-20261204.log`
  and exit file `/tmp/harness-android-signer-diagnostic-proof-20261204.rc`. The new native package
  CI on `2c02d365` exposed a v3.1 signer digest format not recognized by the current parser; see
  the failure recorded above. No certificate comparison was relaxed and no signing identity was
  probed.
- Desktop Core base: `/Users/linasjusys/.codex/worktrees/desktop-remote-core`, branch
  `feat/desktop-remote-core`, `72b1d1e` on `b3d16295`. This base is included in the native UI branch.
  It adds validated origins, blocks redirects, constrains paths and emits ASCII IDN Origin.
- Zig foundation: `/Users/linasjusys/.codex/worktrees/zig-sandbox-completion/harness`, branch
  `feat/zig-sandbox-completion`, `f6c1bb7f`. Keep it unintegrated: state grants can overlap protected
  roots, deny-path symlink handling is too strict, and linked shared-ref grants cannot support
  modern Linux Git. Production routes remain gated; this is not native run parity.

## Proven Linux contract and next runtime work

Owned isolated VM `harness-git-0becac68-99dd-47b3-848e-9b47d8eafeca`, ID
`01M8ZXKFJVMR417FQ9TY5BRMHS`, Debian 12 ARM64, ordinary runner user. Host shares/SSH forwarding are
disabled. Keep it for this goal; do not touch unrelated machines. Tooling: Node 22.12.0, Bun 1.4.4,
SRT 0.0.81, distro Git 2.39.5 and built Git 2.54.0.

Same live SRT prototype passed 108 assertions on each Git version, including private commit,
amend/repack/GC, source visibility before worker exit, no agent source-Git writes, exact-OID
import/CAS, conflict/delete recovery and dirty-index/untracked retention. Logs, ownership and
temporary driver: `/tmp/harness-private-git-proof-9okJ7r/`. Private packed refs are writable data;
empty readable immutable alternates prevent external object routing. This is a prototype,
not product/runtime or legacy conversion proof.

Implement private per-checkout Git storage with owner-side live publication, retaining public
`harness/<original-owner-id>` names and ownership across attempts. No agent writes to source refs,
objects or packed locks. Schema 043 is now committed for ownership/pending publication state;
desktop auth remains reserved as 044.
Follow `docs/superpowers/plans/2026-12-04-private-git-storage.md`. Legacy linked worktree adoption
must be rehearsed while quiescent, preserving index, dirty/untracked files and operation state.

## Next steps

1. Track PR #12 CI for the bounded Android signer diagnostic; do not merge. Inspect the captured
   verifier output and fix only the confirmed output-format mismatch without weakening verification.
2. Continue the native workspace plan in `docs/superpowers/plans/2026-12-04-native-workspace.md`.
   Remaining work includes mutations, realtime, chat, admin, authentication handoff and target-OS
   verification; checkpoint 1 is the read-only org/project/task workspace only.
3. Continue wiring the proven storage/publisher contract into TypeScript and native runtimes; keep legacy and
   verify/self-update side-effect boundaries intact. Shared contracts/migrations precede consumers.
4. Continue remaining native UI feature tasks, browser authentication, Zig parity, packaging,
   signing preparation, and phone/distribution work from the approved plan.

Heavy models plan/review/integrate; delegate implementation to lightweight workers. Use fresh
contexts below the user's 50% ceiling. Never skip tests, relax assertions, hide exit failures,
or claim target-OS/signing/live proof from compilation or a smaller check.
