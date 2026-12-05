# Platform completion plan

This plan tracks the user's 2026-12-04 request to finish every supported platform and version the result. It carries forward the architecture and six-phase build order in `working-docs/design.md`, the latest runtime and Zig status in `working-docs/handoff.md`, and the account and swarm dependencies in `working-docs/plans/multi-account.md`. Those ignored working documents remain local source material; do not force-add them or edit them as part of this plan.

## Completion standard

A platform is complete only when its production implementation, focused automated checks, full relevant gates, packaging/install path, and end-user proof all pass. Keep local checks, CI, deployment, and observed live behavior as separate evidence. A stub, proxy/facade to TypeScript, mock-only run, unsigned artifact called signed, or a checklist item with no evidence does not pass. TypeScript remains the current behavior oracle until parity is demonstrated.

Preserve the existing guard model and approval boundaries. Do not remove isolation or weaken policy to make a route or platform pass. Do not publish releases, deploy to production, purchase certificates, or create provider accounts under this request. The user has no Apple or Windows signing identity: prepare the workflows and enrollment instructions, record those external prerequisites, and leave trusted signing and public release blocked until credentials are supplied. Android signing material, when its slice is reached, must be generated and kept in a private user configuration directory with restrictive permissions; never store passwords or private keys in the repository or task output.

## Workstreams and ownership

1. **Packaging, install and actual-agent proof** — `/root/packaged_release` owns build/install scripts and the installed-product checks. Verify the installed application, not only a source checkout, with a real Claude CLI and real Codex CLI when available. Run each through the actual sandbox, including denied writes outside the worktree and denied secret reads, and retain reproducible transcripts. Missing login, CLI, or host capability is a blocked gate with the exact prerequisite, never a pass.
2. **macOS desktop features** — integrate only the scoped implementation from the existing `desktop/macos-slice` work: inspect its runs, approvals, status, tests, and its 11-file, 887-addition/37-deletion change. Reuse only relevant files and evidence; never merge the whole historical branch. Verify native UI behavior and guard-sensitive flows on macOS.
3. **Zig native parity** — bring Zig to parity for every route in the current 195-row contract plus MCP and WebSocket behavior. TypeScript remains the oracle. Implement real native behavior; no forwarding facade. Preserve all security checks. Begin with the sandbox and board/chat, then split the remaining independent slices: accounts and router; budgets and usage; memory; reach and federation; deploy and update. Respect dependencies in `working-docs/plans/multi-account.md`; port matching TypeScript slices and their contracts before claiming parity. Verify both targets against the same conformance scenarios and real sandboxed Claude and Codex runs.
4. **Windows and Linux desktop UI** — reuse the BCL-only `Harness.Core` and add a real cross-platform desktop client in a separate app (evaluate existing installed UI choices; Avalonia is the sensible default if none fits). The client must connect to supported existing backends over HTTPS or loopback HTTP. Linux may bundle a supported backend. Windows does not require a new native sandbox/backend port; do not silently add one. Package and exercise the app on Windows and Linux, including connection, authentication, run lifecycle, approvals, and error states.
5. **Signed native release workflows** — prepare repeatable release workflows and instructions for Android, iOS, macOS, and Windows. Each workflow must produce the platform's native package and verify its signature when a trusted identity is available. Android key creation is a later private local setup step. Apple and Windows signing require externally supplied trusted identity/certificate enrollment. Keep unsigned builds explicitly labeled for development; they do not satisfy signed release acceptance. Do not publish artifacts under this task.
6. **Phone reach and real distribution proof** — complete phone push/passkey approval behavior and pairing/sync/distribution gates from the design. Exercise real remote/live-account paths when available. Record unavailable phone hardware, account enrollment, credentials, CI capacity, or remote infrastructure as explicit blockers with the exact next action; never mark an unobserved live gate complete.

Each implementation batch has a named owner and disjoint file scope. Root coordinates integration and performs a fresh review after each batch. With three concurrent slots total, run at most two workers beside root, in waves; sequence shared contracts, migrations, route tables, guarded sandbox files, and release contracts before dependent slices. A reviewer does not approve their own implementation. Keep the task checklist as the source of truth for evidence and blockers.

## Ordered waves and acceptance

### Wave 0: baseline and ownership

Capture current branch/SHA, worktree state, contract row count, open PR/worktree state, available host/toolchain/CI capabilities, and existing tests and packaging. Reconcile this plan against current source before dispatch. Preserve ignored working documents. Assign one owner per checklist item and write exact file ownership and dependencies into the task before implementation.

**Pass:** baseline is recorded; no existing work is overwritten; guarded files and external prerequisites are identified; current TypeScript and Zig gates are run and their failures recorded without being mistaken for regressions or passes.

**Evidence recorded (2026-12-04):** the UI `bun run check` passed lint, typecheck, 32 tests, and build. The backend `bun run check` is still running; reported memory hook timeouts are unresolved in `/tmp/harness-completion-checks.7gLyWj/backend.log`. Packaging reports 14/14 focused checks and a fresh-prefix install proof; the installed-product real-agent run is pending. Commit `6771c9cf` was pushed and its remote SHA verified. These reports do not complete Wave 0 or the packaging workstream; reconcile them against artifacts and finish the remaining baseline evidence.

### Wave 1: packaging and macOS slice

Run packaging/install and actual-agent validation in parallel with a focused review and selective integration of the macOS slice. Keep macOS changes scoped to the feature contract and inspect every reused file. Do not pull unrelated historical branch commits.

**Pass:** installed package launches; real Claude and Codex runs pass the runtime and sandbox checks where host login is available; macOS runs, approvals, status, and tests work in the native client; checks and visual evidence are attached to the corresponding checklist entries.

### Wave 2: Zig foundations and UI foundation

Sequence Zig sandbox and route/conformance foundations before dependent route families. In parallel, establish the separate Windows/Linux client contract against `Harness.Core`, then implement connection and core run/approval flows. Keep route table, contract and migration changes coordinated; reserve guarded files for their explicitly assigned owner.

**Pass:** native Zig server covers the selected foundational routes with no facade, matches TS conformance for those scenarios, and proves sandbox denies; Windows/Linux client connects to an existing supported backend and passes core interaction checks on both OSes.

### Wave 3: Zig parity and desktop completion

Complete all route families and MCP/WebSocket behavior using dependency-ordered, disjoint slices: accounts/router, budgets/usage, memory, reach/federation, deploy/update. Port account behavior only after its TypeScript source slices and follow the explicit account phase dependencies. Finish platform-specific UI states and packaging. For every route, compare method/path/schema/status/auth behavior and real outcome against the contract and TS oracle.

**Pass:** all 195 current contract rows plus MCP and WebSocket are implemented in Zig; zero unexplained conformance deltas against TS; both real-agent sandboxed flows pass on the native implementation; Windows and Linux packages pass connection, authentication, lifecycle, approvals, error-state, and install checks.

### Wave 4: native release and phone workflows

Prepare native Android/iOS/macOS/Windows release automation, signing verification, enrollment documentation, phone push/passkey flows, and pairing/sync distribution checks. Use private Android key setup only when explicitly reached; require external Apple/Windows identities for trusted signatures. Exercise remote/live-account gates on real infrastructure where available.

**Pass:** each platform workflow builds its native package and validates signing with a trusted identity; each phone/distribution flow has an observed end-to-end record. Any unavailable identity, hardware, account, or remote service is listed as blocked with owner/action and does not count as completion.

### Wave 5: integration, review and delivery

Run the complete repository gates on a clean integrated checkout, the per-platform package and runtime checks, Zig formatting/tests/static scans, shared TS/Zig conformance, release workflow validation, and fresh independent review. Resolve findings and rerun affected gates. Record precise versions, commands, results, environment, artifact hashes, CI state, deployment state, and observed behavior. Keep unpublished release artifacts unpublished. Version all agreed non-ignored project files, inspect staged paths and diff, commit, push the requested branch without force, and verify remote SHA.

**Delivery checkpoint:** record every acceptance item as evidenced complete or blocked with its external prerequisite and next action; no hidden failures may be presented as passes. Confirm the pushed branch contains the documented plan, checklist, and all authorized versioned project files, and that no merge to main, tag, public release, or production deploy occurred without a separate request. This checkpoint does not mean the overall goal is complete while any acceptance item remains blocked or unfinished. Keep the goal active while work continues; use `blocked` only when the system's blocked-status criteria are met.

## Evidence record format

For each gate record: owner; commit SHA; host and OS; exact command or user-visible flow; exit/result; linked log, screenshot, transcript, or artifact hash; whether the evidence is local, CI, deployed, or live; and any prerequisite that prevented execution. Redact credentials and private signing material. Do not put keys, passwords, tokens, private URLs, or account secrets in evidence.
