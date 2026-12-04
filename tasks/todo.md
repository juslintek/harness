# Platform completion checklist

Use `tasks/plan.md` for scope, dependencies, and pass criteria. Each item must end with evidence or an explicit blocker, owner, and next action. Do not call an item complete from a source diff alone.

## Wave 0: baseline and ownership

- Baseline evidence so far (2026-12-04): UI `bun run check` passed lint/typecheck/32 tests/build; backend check is running with unresolved memory hook timeouts at `/tmp/harness-completion-checks.7gLyWj/backend.log`; packaging reports 14/14 focused checks plus fresh-prefix install proof, with real installed-product runs pending; plan commit `6771c9cf` remote SHA verified. These reports do not complete Wave 0 or packaging.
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
- [ ] Desktop owner: document selected cross-platform UI and backend connection contract; keep `Harness.Core` BCL-only.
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
