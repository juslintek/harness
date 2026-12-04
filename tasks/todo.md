# Platform completion checklist

Use `tasks/plan.md` for scope, dependencies, and pass criteria. Each item must end with evidence or an explicit blocker, owner, and next action. Do not call an item complete from a source diff alone.

## Current evidence (2026-12-04)

- Latest backend gate after memory batching and per-database shutdown ownership: `bun run check` passed 2,357 tests across 322 files in 202.81s, exit 0. Log: `/tmp/harness-backend-final-check-20261204.log`. Lint reported two warnings and 11 infos; typecheck, Knip, dependency checks, duplicate-code scan (0 clones) and size gate passed. The primary pre-push hook after integration repeated the backend checks successfully; `/tmp/harness-platform-final-source-push-20261204.log` records 2,357/0 across 322 files and all hook commands passing. Earlier focused real-Git checks passed 21/21, including the unchanged `<400 ms` assertion at 251.50 ms and regressions that failed before the rename fix. Guard tests passed 18/18 in 1.10s with an isolated temporary HOME.
- Before memory integration, source TypeScript real-agent smoke passed Claude and Codex scratch commits plus guard denials (`real-agent-smoke.log`), TypeScript conformance passed 91/91 (`ts-conformance.log`), and the UI check passed 32 tests and build. Installed-package focused checks passed 14/14; these are source checks and do not prove an installed-product task/sandbox run. Packaging, installed health/UI/SRT/adapters passed; installed real task/sandbox gate remains unchecked.
- Native workspace checkpoint 1 is integrated from reviewed source commit `96910c3a` as `cdc1ab3e`. On primary with .NET SDK 10.0.403, Desktop and Desktop.Check Release builds passed with 0 warnings/errors, the scoped `workspace-fixture.ts` TypeScript check passed, Core.Check passed 8/8, and Desktop.Check passed 11 scenarios. Its private real TypeScript fixture exercised owner/grantee org and project selection, task inspection, A-B-A stale-response ordering, a held project-list response and clearing a revoked project. Logs: `/tmp/harness-desktop-check-release-20261204.log`, `/tmp/harness-core-check-primary-integration-20261204.log`, `/tmp/harness-desktop-check-primary-integration-20261204.log`, `/tmp/harness-workspace-fixture-typecheck-20261204.log`. The check ran under Avalonia Headless on macOS. Target Windows/Linux window behavior, native board controls and realtime UI consumer, chat, admin and browser passkey/OIDC remain open.
- PR #12 Android signer-format history: real-APK checks passed on macOS and Linux. Native packages run `47350604723` on `ec5cc917` still failed `Check Android release signing helper` after the release APK built: the parsed digest was empty and no certificate rows matched the diagnostic prefix. Its follow-up added capped shell-escaped verifier output and filtered known JAVA option notices; a later run exposed the V3.0 prefix, which the current fix handles. Preserve earlier failures: `47317292709` failed the memory access shutdown hook at 2,352/1; `47325873145` failed native packages on the older `8b01f291` head; and `47338769610` on `2c02d365` failed job `145060891330` because the v3.1 certificate digest was parsed as empty (expected 64 hex characters, found 0; apksigner 0.9, OpenSSL 3.5.5, JDK 21.0.13.1). Logs: `/tmp/harness-android-signer-formats-final-mac-20261204T135528Z-88327.log` and `/tmp/harness-android-signer-formats-final-linux-20261204T135608Z-89873.log`.
- macOS integration passed 21/21 Swift tests; 9 organization API checks passed, including the shared-project filtering regression. A temporary app showed sign-in, SMTP guidance, send-code, and reset UI; native runs/approvals and Windows/Linux runtime UI behavior remain unverified. Zig candidate `c510908e` remains unintegrated after review found ownership/path/pattern issues and Linux canary/CI gaps. Apple and Windows trusted signing identities are unavailable; release preparation is authorized, purchases and publication are not.
- Native workspace API foundation only: integrated in primary from approved source commit `95adabf99c650113c3fcab251fa8fb726961fee2`. Typed task writes and the authenticated one-shot realtime API passed the private real TypeScript fixture. Native board action controls remain in progress and are not claimed complete. Primary Desktop build, Core.Check Debug/Release, Desktop.Check and strict fixture typecheck passed; Avalonia Headless ran on macOS, so Windows/Linux window behavior remains open.
- Android v3.0 signer-format failure: native packages run `47354627619` on older primary `0ed703e` passed `assembleRelease`, then job `145115798629` failed the Android signing helper on hosted `V3.0 Signer:` output. Do not record the fingerprint. Approved source fix `3d2688c` is integrated with the current API head; full local checker passed against the existing unsigned APK at `/tmp/android-v3-signer-final-20261204-r4/checker.log` (exit 0). Its V3.0 output is a synthetic format fixture delegated through real signing, not a native hosted-tool reproduction. Hosted verification is pending. Separate run `47354627679` hit Maven Central HTTP 429 fetching `kotlin-reflect:2.0.21` and JetBrains annotations `13.0` in Android unit/build; its workflow UI was cancelled and the other jobs passed.
- These results do not complete Wave 0 or the full platform goal. Keep remaining checklist items open until their own evidence is recorded.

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

- [ ] Zig owner: implement sandbox parity and tests without loosening guard policy.
- [ ] Zig owner: implement board/chat foundation and MCP/WebSocket semantics required by the contract.
- [ ] Zig owner: add shared conformance scenarios and prove TS passes while Zig's initial failure is meaningful.
- [x] Desktop owner: document selected cross-platform UI and backend connection contract; keep `Harness.Core` BCL-only (`docs/superpowers/specs/2026-12-04-windows-linux-desktop-design.md`; `Harness.Core.csproj` has no package references).
- [ ] Desktop owner: implement Windows/Linux connection and core run/approval flows against HTTPS and loopback HTTP backends.
- [ ] Review Wave 2 independently; rerun affected checks after findings.

## Wave 3: Zig full parity and desktop completion

- [ ] Zig: reconcile contract inventory and implement all 195 method/path rows, schemas, statuses, and authorization behaviors.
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
- [ ] Await fresh PR #12 CI after push. Prior six reported jobs passed; TypeScript run `47317292709` failed in the memory access shutdown hook at 2,352/1, with its fix pending in `fix/memory-drain-shutdown`. New CI is separate from the superseded run.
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
