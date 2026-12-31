# Native self-update

The native server implements the existing self-update HTTP request and review contract. Legacy installation and the standalone swap CLI fail closed with `WriteSafeHandoffRequired`. A reproduced rollback removed a real API write that had returned 201 after the snapshot. These legacy entry points remain closed pending complete write-safety and release qualification.

The current Darwin Swift owner and native role dispatch implement a separate write-safe embedded path. Isolated fullpair qualification fixtures exercise actual success, cooperative rollback, subsequent updates, cancellation and selected acknowledgement-loss/host-death boundaries. Public packages still advertise startup-only capability; those fixtures do not establish public update readiness. The [current checkpoint](../tasks/current.md) separates source-qualified receipts, remaining fault cases, real-builder activation, target-OS proof and trusted signing.

Creating or approving an update requires a current instance-admin session, a permitted Origin and a fresh step-up. Git resolution runs outside the App lock; authority and step-up are checked again before the database claim.

`POST /api/selfupdate/requests` accepts `repo` and `branch`, resolves a full Git object ID and atomically claims the idle update slot. Unknown running commits and guarded changes enter approval before checkout hooks, dependency installation or branch commands can run. Approval resolves the branch again and applies only to the stored pin. A moved branch needs a new request.

```mermaid
stateDiagram-v2
    queued --> checking
    checking --> awaiting_approval: guarded change or unknown base
    awaiting_approval --> queued: approve unchanged pin
    awaiting_approval --> denied
    checking --> building
    building --> verifying
    verifying --> swapping
    swapping --> done
    swapping --> rolled_back: standby fails before activation
    swapping --> failed: restoration unsafe or failed
    checking --> failed
    building --> failed
    verifying --> failed
```

The builder runs locked installs, UI checks and build, native formatting, the full ReleaseSafe unit gate and the ReleaseSafe native build. It checks checkout cleanliness and HEAD around those operations. Candidate metadata must identify the Zig backend, the approved full commit and the preserved `freshLinuxRuns` build setting.

Each retained version contains:

```text
<version>/
  bin/harness
  bin/harness-hook
  bin/harness-mcp-stdio
  ui/
  adapters/
  version.json
```

Adapters resolve relative to the retained executable. Removing the detached build checkout does not remove these files.

The verifier takes a consistent `VACUUM INTO` snapshot through a separate read-only SQLite connection. It invokes `harness selfupdate-verify --home <copy>` with isolated home variables. This command opens and migrates only its supplied database, serves the exact health GET on loopback port zero, probes it and exits. It bypasses normal recovery, notifications, runtime startup and agent setup. The verifier reaps the candidate before removing its scratch directory.

Immediately before installation, the pipeline rechecks authority, stored pin and approval, worktree HEAD, cleanliness and the guarded diff. After claiming `swapping`, it takes the late rollback snapshot and revalidates before flipping `current`.

The standalone helper acknowledges its request, PID and random nonce before the old server stops. The parent checks its liveness and drains and closes the old transport before transferring ownership. The helper waits for the old process, starts the candidate with explicit `serve`, and checks the exact child PID in the home lock as well as the expected instance and version. It records success and supervises the new process for its lifetime.

On failed health, the candidate must be stopped and reaped before rollback. Restoration acquires the normal home lock and rechecks the swapping row and commit. SQLite's backup API copies the staged snapshot into the live database transactionally. It does not manually unlink live WAL or SHM files. Live or unreadable ownership, changed request state, and unresolved process cleanup prevent restoration. The previous version has its own expected health version.

Boot recovery fails interrupted pre-swap jobs. It retains a live helper's swapping request. Missing or confirmed-dead helpers produce `swap_interrupted`; unreadable or malformed ownership remains unresolved. Cleanup uses retained directory descriptors and nonreplacing quarantine moves. A cleanup error retains its owner and blocks another update.

## Supported installation

Standalone installation requires a complete previous version beneath `<home>/bin/`, with `<home>/bin/current` pointing to its executable. Missing or incomplete retained installations are refused. Public embedded and service-managed restarts require the complete host-owned handoff and its release qualification. The private embedded path retains the parent monitor and authenticated control transaction; startup-only metadata cannot enable it.

Git commands have a 30-second budget. Each build command has a 600-second budget, scratch verification has 30 seconds, and the standalone helper has separate old-exit and health budgets. These are failure boundaries. A timeout does not authorize extending the gate or removing assertions.

## Legacy write-safety boundary and release gate

The former standalone sequence takes its late snapshot before the old backend finishes shutdown, and starts the candidate through ordinary boot before health is accepted. Shutdown writers or candidate background work can therefore change data after that snapshot. The existing successful-update and guarded-restore fixtures do not establish preservation of those later writes during rollback. The temporary entry-point gate prevents using that sequence; its library fixtures remain to preserve the original evidence and rollback checks.

The write-safe path must drain all old writers, preserve continuous home exclusion, take the final snapshot after confirmed old-process termination, and start the candidate in migration-only standby. Application traffic and external effects must remain gated until activation. Once activation can have occurred, automatic snapshot restoration is prohibited. The current Darwin owner/role implementation provides these stages, with bounded live fixtures recorded separately from the legacy helper evidence. The remaining acknowledgement-loss, activation-uncertainty, cleanup and release gates still prevent public full-update advertisement.

Remove the legacy gate only when an authenticated live owner can provide those guarantees and the acknowledged-write, handoff-loss, activation-uncertainty and cleanup fixtures pass. Startup `controlProtocol:1`, local receipts and a successful build do not satisfy that condition. This gate intentionally limits installation availability; it does not weaken the request, approval, validation or rollback assertions.

## Embedded control prerequisites

The closed wire implementations in `selfupdate/update_wire.zig` and macOS `BackendUpdateWire.swift` cover framing, typed bodies and command correlation. They do not dispatch an update or grant home ownership. Both preserve exact UTF8 pin text. Zig input queues require monotonic timestamps and `checkDeadline` calls while the connection is idle; a partial frame has five seconds from its first byte, without extension by trickle traffic. Transport integration must record an outgoing response only after its complete frame is written, so cancellation and retirement cannot unbind a transaction early.

`selfupdate/control_db.zig` implements the database part of the frozen control ABI. `readPin` takes an arena allocator whose lifetime must cover the returned pin. It retains the exact stored `flagged_paths` text instead of decoding and reserializing it. `requirePin` compares every immutable field, exact status and the previously accepted `swapping_at`; a later database read cannot redefine that timestamp.

`probeABI` requires an exclusively owned, quiescent connection outside an existing transaction. It checks the strict table, required column types and sole primary key, then tests all existing status values in rollback-only transactions. It checks deferred foreign keys and reads back the pin. After each rollback it verifies every control row and column, including diagnostics and additive ordinary columns. Generated or hidden columns are refused. Failed rollback or uncertain state blocks readiness; no probe commits a terminal status.

`commitTerminal` requires an authenticated active holder to establish its current home ownership before calling it under the application's database lock. The helper itself grants no authority. It requires SQLite `synchronous` FULL or EXTRA and no outer transaction, performs a full-pin and timestamp conditional update, verifies the pin and unrelated control rows, commits and reads back. Commit or readback uncertainty cannot produce a successful acknowledgement. The private Darwin active-role dispatch supplies those ownership checks before invoking this helper; its bounded live qualification does not enable public updates.

`restorePinnedWithHeld` borrows an already validated local home lock. It checks the full live pin and ABI before copying the snapshot, checks the staged copy, rechecks the live connection immediately before replacement and checks the restored database afterward. A missing or changed live pin cannot be authorized by a valid snapshot. The caller must separately prove candidate drain/reap, continuous verified lock handoff and that activation has never become possible. The private Darwin coordinator invokes this helper only after the authenticated rollback handoff and confirmed candidate drain/reap. The earlier helper-only fixture does not establish the acknowledged-write requirement; later whole-lifecycle receipts and their limits are recorded in the current checkpoint.

The persistent native transport now authenticates both directions, owns bounded frame queues and observes response state only after the full write. Binding and handoff claims refer to exact frames accepted from the live parent; a parsed plan or grant alone cannot create a claim. `auth/home_transfer.Controller` consumes those claims, checks its local role/phase, the actual home and both live participants, and issues one-use opaque authorizations. Issued backing addresses stay distinct for the controller lifetime, so an old pointer cannot become a fresh grant. Real native children have exercised publication, adoption, replay refusal and failed-standby return to the coordinator. These component fixtures have no database or ordinary services and therefore establish no global drain or backup guarantee.

Agent/account/deploy work now has checked admission and cleanup. An admitted deploy job owns an opaque Ctx token through its final SQL and storage cleanup; transports borrow the same live token after admission closes. Failed finalization retains the actual Job and error on Runner, and failed Ctx drain retains its owners without retry or destruction. The serving lifetime must close HTTP admission, join all producers, call the checked Runner drain and aggregate these failures before closing any borrowed App/Home/environment resources or reporting QUIESCED. SMTP, WebSocket, usage, recovery and other service joins remain separate requirements.

Private Darwin coordinator/standby dispatch and serving-lifetime integration are implemented and have bounded live qualification. The remaining fault and release gates are separate; full update capability remains unadvertised, and none of these component proofs removes the legacy installation gate.

## Verification

Use the pinned compiler described in [PORTING.md](PORTING.md). From `zig/`:

```sh
zig fmt --check src build.zig
zig build test -Doptimize=ReleaseSafe
zig build -Doptimize=ReleaseSafe
```

From `code/`, run the same HTTP cases on both backends:

```sh
bun test conformance/scenarios/c2-selfupdate-*.test.ts --timeout 60000
HARNESS_TARGET=zig bun test conformance/scenarios/c2-selfupdate-*.test.ts --timeout 60000
```

Fixtures cover approval before branch commands, moved pins, current authority, dirty checkouts, candidate metadata, copied-state isolation, cancellation, retained owners, helper acknowledgement, wrong health, transactional restore failures and boot recovery. The [current checkpoint](../tasks/current.md) records which full build, installed-artifact and actual HTTP lifecycle gates have completed. Trusted signing, target-OS installation and embedded or managed lifecycle proof remain separate requirements.
