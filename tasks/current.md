# Current goal checkpoint

## Scope and permissions

Finish the full platform goal: Bun/web, native Zig parity, macOS features, Windows/Linux native
widget screens, real package/runtime proof and signed native release preparation. The user chose
native widgets on 2026-12-04; do not substitute a web wrapper. Commit and push verified work.
Do not merge main, publish releases, deploy production or purchase identities. Apple/Windows
trusted signing identities are unavailable. Keep incomplete gates open.

## Integration checkout

`/Users/linasjusys/harness`, branch `feat/platform-completion-20261204`. The latest implementation
commit is `f8b624e` (`feat(runtimes): add generation-safe checkout publication store`); the last verified push remains
`fab58981c445777d07039ec97e7b80b58192cfa5` until the current push finishes. The macOS checkpoint is committed as `ddc6795`
(`feat(desktop): add macOS runs and approvals`), and the .NET checkpoint as `d1d9789`
(`feat(desktop): add native Windows and Linux client`). Memory shutdown/Git and real-HOME guard
fixes remain in the branch; their hooks passed 2,333 backend tests plus type/dependency/duplicate/size checks.

The macOS integration passed `swift test` 21/21; log `/tmp/harness-macos-integrated-swift.log`.
The reviewed Windows/Linux .NET changes from `b3d16295`, `72b1d1e`, `96d7b7f`, `0ea78ce`,
`6ef2dcc` and `a3a6ef2` are integrated in primary and committed as `d1d9789`. Release builds of Desktop, Desktop.Check and
Core.Check passed with zero warnings or errors. Desktop.Check passed 10/10 and Core.Check passed
8/8 with `HARNESS_BIN` set to the separately built Zig binary; logs are
`/tmp/harness-desktop-check-primary.log` and `/tmp/harness-core-check-primary.log`. Avalonia UI
coverage was Headless on macOS, not a Windows/Linux app-window run. The three reviewed
`docs/superpowers/` planning files are committed in `ac2bd58`.
The normal pre-push hook ran `android-test`, `ios-test`, and `protected-branches` successfully;
`deps`, `dup`, `knip`, `size`, `test`, and `typecheck` reported no matching push files. The GitHub
connector found no push workflow runs or combined statuses for `fab58981`; CI is configured for
pull requests or main pushes, and this feature branch has no pull request yet.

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
- Native workspace is being implemented in `/Users/linasjusys/.codex/worktrees/native-workspace/harness`,
  branch `feat/native-workspace`, based on `fab58981`. Desktop.Check builds with zero warnings and
  errors; `zig build -Doptimize=ReleaseSafe` produced the test backend. The new real TS fixture
  creates separate passkey users, owner/grantee/secondary orgs, two projects, a cross-org grant,
  and a task with blocker, subtask, and comment. Headless UI has shown the grantee login, both
  projects, and task inspector. The complete workspace regression has not passed: current
  debugging is on held request races, account reactivation, revocation and cleanup. Do not claim
  checkpoint 1 complete from the partial run.
- Native release preparation is in `/Users/linasjusys/.codex/worktrees/native-release-preparation/harness`,
  branch `feat/native-release-preparation`, still uncommitted at `fab58981`. Owner has changed
  `.github/workflows/native-packages.yml`, `docs/native-release.md`, and `scripts/android-release.sh`.
  Root review found bundle, signing runner, Android key concurrency/checksum, dotnet PR-path/SDK,
  and iOS plist escaping issues; fixes are in progress. Local Android, Linux x64/arm64 .NET, and
  universal Swift builds and unsigned DMG checksum passed. Apple/Windows trusted identities remain
  external prerequisites. No release workflow is approved or integrated yet.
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

1. Push the reviewed store checkpoint, commit the approved native workspace plan, and open a draft
   PR for review/CI. Do not merge.
2. Finish native workspace checkpoint 1 from
   `docs/superpowers/plans/2026-12-04-native-workspace.md`. Add access-loss clearing and distinct
   auth/unsupported/transport states, finish held-request and account reactivation regressions,
   then obtain fresh review and integrate only after tests pass.
3. Continue wiring the proven storage/publisher contract into TypeScript and native runtimes; keep legacy and
   verify/self-update side-effect boundaries intact. Shared contracts/migrations precede consumers.
4. Continue remaining native UI feature tasks, browser authentication, Zig parity, packaging,
   signing preparation, and phone/distribution work from the approved plan.

Heavy models plan/review/integrate; delegate implementation to lightweight workers. Use fresh
contexts below the user's 50% ceiling. Never skip tests, relax assertions, hide exit failures,
or claim target-OS/signing/live proof from compilation or a smaller check.
