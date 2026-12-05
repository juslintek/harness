# Private Git storage for sandboxed runs

Keep the public branch `harness/<owner-uuid>`, the checked-out branch of the same name and the existing run API. Each writable run works in an independent Git repository. The harness imports commits into the source repository and advances exactly the branch it registered. Only the harness can write the source repository. A second attempt reuses the first attempt's checkout, index and branch.

The current linked-worktree rules allow individual ref and lock files. Linux SRT 0.0.81 skips absent writable paths and bind-mounts existing ones. Git needs to create and rename sibling lock files. Giving each run a writable ref directory fixed the branch update in a permissions experiment, but Git 2.54.0 and 2.56.1 on macOS still reported a failure to lock shared `packed-refs` during `AUTO_MERGE` cleanup. Debian Git 2.39.5 completed quietly. Packing also pruned an empty run ref directory.

## Verified prototype and retained Linux host

The isolated Debian 12 ARM64 machine `harness-git-0becac68-99dd-47b3-848e-9b47d8eafeca`
(ID `01M8ZXKFJVMR417FQ9TY5BRMHS`) is retained for this goal. Its ordinary `runner` user passed the
namespace probe and the same live SRT 0.0.81 test on Git 2.39.5 and 2.54.0: 108 assertions each.
Node is 22.12.0 and Bun is 1.4.4. Host shares and SSH agent forwarding are disabled.

The corrected proof includes normal commit, amend, repack and GC, source visibility before the
worker exits, source write denials, exact-OID import/CAS, conflict/delete preservation, pending
recovery and dirty-index/untracked retention. Private `packed-refs` is writable Git data; source
Git remains protected. An empty readable, immutable private alternates file prevents external
object-store routing without breaking normal Git reads. The script, ownership record and logs
`stock-run-corrected-2.log` / `modern-run-corrected-2.log` are in
`/tmp/harness-private-git-proof-9okJ7r/`.

This is a prototype, not runtime integration or legacy adoption proof. Reuse this explicitly
owned machine for follow-on tests; do not create or alter unrelated machines. The commands below
document how it was provisioned and how the experiment can be reproduced.

## 1. Prove the contract in a dedicated Linux machine first

Use an isolated OrbStack machine for this experiment. OrbStack 2.2.5 exposes the flags below. Use its explicit machine name on every command. This creates a new machine with outbound package access, blocks access to host IPs and peer machines, and disables host shares and SSH agent integration.

```sh
vm="harness-git-$(uuidgen | tr '[:upper:]' '[:lower:]')"
orbctl create --isolated --isolate-network -a arm64 --user runner debian:12 "$vm"
orbctl info "$vm"
orbctl run -m "$vm" -u root -- apt-get update
orbctl run -m "$vm" -u root -- apt-get install -y bubblewrap socat ripgrep git ca-certificates curl xz-utils build-essential libssl-dev libcurl4-openssl-dev libexpat1-dev zlib1g-dev gettext
orbctl run -m "$vm" -u runner -- sh -ec 'test "$(id -u)" -ne 0 && bwrap --unshare-user --unshare-pid --ro-bind / / --proc /proc --dev /dev /usr/bin/true'
```

Inspect the machine's mounts and verify the host checkout and SSH agent socket are absent. If the namespace probe fails, record the error and run the same canary on a dedicated namespace-capable Linux runner. Keep other machines, Docker settings, kernel policy and AppArmor settings intact.

Stage a source-only archive in a fresh host temporary directory. From the selected checkout use `git archive --format=tar.gz -o "$stage/inputs.tar.gz" HEAD code/package.json code/bun.lock code/bunfig.toml code/src/server/test-support/no-git-env.ts`. Put the new focused test at `$stage/private-git-live.test.ts`; include any production modules it imports by explicit tracked path. Transfer the two files with `orbctl push -m "$vm" "$stage/inputs.tar.gz" "$stage/private-git-live.test.ts" ./`. Do not export the checkout, its Git history, local run data, host credentials or dependency caches.

Run the following inside the guest as `runner` (enter with `orbctl run -m "$vm" -u runner -- bash`). The SHA-256 values below are from the official release lists. Keep distro Git installed for the first pass.

```sh
set -euo pipefail
cd "$HOME"
mkdir -p tooling/node inputs
curl -fsSLO https://nodejs.org/dist/v22.12.0/node-v22.12.0-linux-arm64.tar.xz
echo '8cfd5a8b9afae5a2e0bd86b0148ca31d2589c0ea669c2d0b11c132e35d90ed68  node-v22.12.0-linux-arm64.tar.xz' | sha256sum -c -
tar -xf node-v22.12.0-linux-arm64.tar.xz --strip-components=1 -C tooling/node
export PATH="$HOME/tooling/node/bin:$PATH"
npm install --prefix "$HOME/tooling/bun" bun@1.4.4
export PATH="$HOME/tooling/bun/node_modules/.bin:$PATH"
tar -xf inputs.tar.gz -C inputs
cp private-git-live.test.ts inputs/code/
cd inputs/code
bun install --frozen-lockfile
node --version
git --version
bun test ./private-git-live.test.ts
cd "$HOME"
curl -fsSLO https://www.kernel.org/pub/software/scm/git/git-2.54.0.tar.xz
echo 'f689162364c10de79ef89aa8dbf48731eb057e34edbbd20aca510ce0154681a3  git-2.54.0.tar.xz' | sha256sum -c -
tar -xf git-2.54.0.tar.xz
make -C git-2.54.0 -j2 prefix="$HOME/tooling/git-modern" NO_TCLTK=YesPlease install
export PATH="$HOME/tooling/git-modern/bin:$PATH"
git --version
cd inputs/code
bun test ./private-git-live.test.ts
```

The test starts an ordinary nonroot worker with the installed `node_modules/.bin/srt` and an offline policy. Use fixture repositories inside the guest user's home, outside SRT's system temp allowances. Capture the effective Git version inside the worker. Use two pipes or a run-owned ready file and release file to hold the worker alive after its commit. From the trusted process assert that the registered source branch reaches the exact new commit **before releasing the worker**, the changed blob is readable, direct writes to source refs, objects, config, hooks and packed refs fail, the default branch and another run's ref stay at their original OIDs, and Git emits no lock errors. Exercise private metadata denies too. In separate cases impose a source-side conflict and stop the publisher on either side of CAS. Reopen its journal, check both tips and the private index, and verify an idempotent retry. Keep the fixture as a regression test exercised through the implemented runtime entry points. Record exit codes and OIDs for both versions before claiming Linux support.

## 2. Fix ownership and persistence before splitting the implementation

- Allocate one storage owner per original checkout. Store the canonical source Git directory, checkout and private Git directory, branch and last published OID against that owner. Map attempts to the owner. Never derive ownership from the latest attempt ID or accept a path or ref supplied by the worker. Probes and read-only manager/interview runs get no publisher. Keep manager scratch checkouts detached and subject to their existing policy.
- Register the private checkout at the usual `<home>/worktrees/<owner>`. Use Git's `--separate-git-dir` to keep its immutable `.git` pointer and store metadata outside the writable working directory. Use a local transport clone with `--no-local`, no alternates and no shallow history. Pin the source start commit before creating the branch. Verify the private object database can read its objects after source repack/prune. This also avoids hard-linked object files and a recovery dependency on source retention.
- Cloning from the local source initially makes its filesystem path `origin` and usually creates only one local branch. Restore the intended fetch/push URLs, refspecs and tracking semantics from the trusted source, preserve effective repository settings actually consumed by the supported workflow, and keep credentials in their existing protected locations. Test local and multi-remote repos, repo-level commit identity, peer-branch review with `git log`/`git diff`, repo hooks, worktree-specific config and relative remotes. Refresh peer refs from the authoritative source before review using a trusted update or an explicit source-repo read in the agent instructions. Do not silently leave agents reviewing stale cloned refs or substitute the local source path for the user's push destination.
- The worker may write its working files and private index, objects, refs, reflogs and ephemeral Git locks. Pin private config, includes, hooks, worktree pointers, alternates and other Git execution/routing controls under the existing SRT denies, including canonical targets. Place server journals, source and other owners entirely outside every writable root. Do not let a host-side Git invocation execute worker-controlled hooks, helpers or config. Verify the actual upload-pack side of local transport under a scrubbed environment and protected config; isolate the reader if those protections cannot be established. Test symlink replacement and nonexistent protected entries using the pinned SRT on both platforms.
- Use one shared SQLite migration under `code/src/server/db/migrations/`, registered in `code/src/server/db/migrations.ts` and embedded by `zig/build.zig`. Track one pending `(owner, expected, new)` publication and the last confirmed OID. Serialize publications per owner, including overlap between attempts. For a fresh owner reserve the public ref with a create-only update. Reject an occupied ref. Take OID length from the repository's object format.

The first shared schema is reserved as `043_private_git_storage.sql`, with ownership and attempt
mapping in `features/runtimes/checkouts-repo.ts`. This phase preserves existing run rows and does
not itself create Git repositories or prove a publication. Native embedding uses the existing
build-time migration directory enumeration. The later desktop authorization migration is reserved
as 044 to avoid parallel numbering conflicts.

## 3. Publish and recover

The controller watches the registered private branch while its worker runs. An OS notification wakes a reconciliation of the current OID. Recheck periodically, on startup, after worker exit and before terminal status. Watch the containing directories so atomic rename and packed refs cannot lose later notifications. Keep the watch active even when the adapter emits no events. Validate the private branch and identity at each launch. The worker has no authority to name the publication destination.

1. Capture the exact private commit. Commit the pending expected/new pair to SQLite. Import that OID, verify it is a commit, and keep it reachable until reconciliation finishes. A source-side Git fetch can use `--no-tags --no-write-fetch-head --no-recurse-submodules --no-auto-maintenance` with an exact OID and an owner-specific internal pending ref. Preserve the private commit until its import is durable. Test an immediate private amend/repack during import.
2. Use a Git ref transaction to advance the public ref from the expected OID to the new OID and drop the internal pin atomically. Reject unexpected symbolic destinations. When the transaction succeeds, advance the SQLite last-confirmed OID and clear pending. No SQLite transaction or application-wide mutex spans a Git subprocess. Leave unrelated refs, source config and `FETCH_HEAD` untouched.
3. On restart compare the public ref with the pending pair. Already at new means finish recording. Still at expected means resume import/CAS. Any other tip, disappearance or changed destination means retain the private checkout and pending state and report a conflict. Apply this same protocol on shutdown, kill and failover. Preserve unpublished commits and dirty files on all failures. Test host-side branch changes and deletions, a private amend, two commits in quick succession and a retry after the Git transaction succeeded but before SQLite recorded it.

## 4. Implement each runtime against the proven contract

The TypeScript and Zig changes can proceed in parallel once the shared migration, storage paths, publication behavior and Linux canary agree.

- **TypeScript.** Update `features/runtimes/worktree.ts` creation, reuse and removal, `launch.ts` settings preparation, `manager.ts` prepare/execute/finalize and `orphans.ts` restart recovery under `code/src/server/`. Update `runs-repo.ts` and `features/guard/sandbox.ts` to pass the storage owner's paths. Exercise `features/router/failover-runs.test.ts` with staged, unstaged and untracked changes. Extend `sandbox-live.test.ts` and correct the synthetic mismatched branch/worktree in `sandbox-kit.ts`. Read the returned branch in `code/scripts/smoke.ts` and name the actual peer review command in `features/heartbeat/prompt.ts`.
- **Zig.** Work against the candidate containing `zig/src/runtimes/worktree.zig` and `zig/src/guard/sandbox.zig` (inspected at `f6c1bb7f`). Connect private creation/reuse and the live publisher to `runtimes/launch.zig`, `runtimes/manager.zig` preparation, `finishRun` and restart recovery. Its existing production preparation still calls `setStarting(..., null, null)`; isolated worktree or settings tests cannot establish native launch parity. Reach new tests through the build and run the live canary with the real fake-agent lane.
- **Integrated verification.** Run the established Bun checks, TS/native conformance against the same fake-agent scenario, and `zig build test -Doptimize=ReleaseSafe --summary all`. Run macOS and Linux real SRT gates, including the modern-Git case. The API returns the same checkout and branch across attempts. Verify source visibility while the worker is alive, manager read-only behavior, normal peer review, recovery after restart and branch retention after cleanup.

## 5. Adopt existing linked worktrees without losing work

Historical rows and branches remain readable with their recorded values. A writable continuation of an existing linked checkout needs a quiescent handoff before spawning its worker. **The conversion algorithm is unproven.** Build it first against disposable real linked checkouts. Preserve the original registration, path, branch and complete admin state as a recovery copy. Prepare private metadata on the same filesystem as its replacement pointer. Use a durable journal with old/new identities and phases, verify the prepared repository independently, then atomically replace the checkout's `.git` pointer. Retain the old metadata until restart has verified the handoff and publication. Resume or reverse each interrupted phase by verifying recorded identities. Never force-remove or recreate the working directory.

Exercise staged and unstaged edits to the same tracked file, deletions, ignored and untracked files, split index, sparse checkout, conflicts and interrupted merge/rebase state, linked admin paths, packed refs and repository object format. Compare index stages, file bytes/modes, status, HEAD, reflog and operation progress before/after, then finish the operation and publish from the same directory. Check Git's original worktree registration and cleanup behavior explicitly. Inject a crash at every pointer/journal boundary. A failed proof must leave the original checkout inspectable and recoverable. Passing those fixtures, a clean retry and both runtime conformance gates are required before enabling adoption on real run data.
