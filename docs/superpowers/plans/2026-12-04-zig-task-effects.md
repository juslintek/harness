# Zig task effects and wake pipeline

## Goal and boundary

Port task-triggered triage and heartbeat effects to the Zig server while preserving the TypeScript behavior and safety gates. Full wake parity depends on safe admission, routing, dispatch and settlement. Completing one phase is partial native integration, not completion of the wake or routing goal. Keep migration 043 private Git ownership separate; migration 044 remains reserved for browser authentication. No schema migration is expected for the work below.

Implement phases A through C as reviewable native integration. Phase D is a separate safety-critical track. Do not enable unsandboxed launches or call `Manager.startRun` directly from a heartbeat. Until the private Git/runtime ownership and safe-launch contract is integrated, production dispatch stays unavailable. An explicitly owned fake agent may exercise queue and settlement behavior without claiming production launch safety.

## A. Record committed task changes and create wakes

Files: `zig/src/board/routes.zig`, `zig/src/heartbeat/triggers.zig`, new `zig/src/heartbeat/repo.zig`, and new `zig/src/policies/resolve.zig`.

Represent each committed change as a typed value containing its kind, committed task snapshot, actor member ID and optional persisted comment. Record the change and observe/create the corresponding wake while holding the same application database lock used by the board writer. This preserves writer ordering. Keep the consumer transaction short and run it only after the board commit. Consumer failure must be reported without rolling back or changing the successful HTTP response. Release the database lock before publishing to the Hub or kicking background work.

Initial repository APIs:

```zig
recordTaskChangeLocked(db, arena, state, change, now) !void
maxRunsPerHour(db, arena, memberId) !i64
insertWake(db, input) !void
```

Creation and assignment wakes target the new assignee, excluding the actor. A comment wake targets the distinct assignee and holder. Only agent members can receive wakes; skip paused members and the actor, and require an individual write grant. Do not infer write permission from task assignment or expose the task through a member-only lookup.

Resolve the effective hourly cap using the existing policy order: harness, organization, team, agent, then task, with the last present row winning and default 20 when none is set. Cap validation accepts integers from 1 through 200. The member lookup uses their organization, the member ID for the agent layer, and no task layer. A team is selected from the first non-null position team ordered by `(created_at, id)`, falling back to the first `team_members.team_id` ordered by `team_id`; broader rows do not prevent narrower overrides. Count distinct non-null `run_id` values whose `started_at` is newer than `now - 3_600_000`.

At the cap, insert a `SKIPPED` wake with merged detail containing `cap: "hourly"`, and write at most one cap log per member per rolling 3,600,000 ms using application state. Otherwise insert `PENDING`. Keep TypeScript's `insertWake` timestamp behavior distinct from `setStatus` timestamp behavior.

Bound any comment excerpt to 500 UTF-16 code units using the existing `logs/text.zig` UTF-16 conversion and `writeJsonString` path. If the limit splits a surrogate pair, do not emit malformed UTF-8/JSON or silently widen the limit.

## B. Triage asynchronously, then apply tracking estimates

Files: new `zig/src/laya/task.zig`, `zig/src/router/triage.zig`, and `zig/src/tracking/estimates.zig`.

Use the existing Laya client and preserve its four ordered choice questions, configured choices, 2,000 ms deadline and circuit breaker. Port TypeScript's question and choice wording, keyword precedence, length buckets and `p >= 0.5` confidence threshold exactly. A valid provider response remains sourced as Laya even when low-confidence fields fall back; an unknown confident specialty is stored as null. Provider failure uses the real text-based fallback classifier, not a constant fallback. Treat allocation failure separately from provider failure.

Build the triage input from `title + "\n" + description`, trim it as TypeScript does, and limit it to 1,500 UTF-16 units. Preserve a split surrogate pair correctly in outgoing JSON. Store the triage result and seed a prior estimate in the same locked write where possible. If triage storage succeeds but the prior write fails, retain the valid triage row. A deleted task must not leave an orphan triage row.

When there is no planner estimate and `task.estimate_minutes` is null, select a single prior by the existing size buckets: 15, 60, 240, 960 or 2,880 minutes. Persist it as source `laya_prior` with its bucket rationale, then update the task estimate atomically under the database lock. Explicit zero and any concurrent planner estimate win; never overwrite either.

Proposed operations: `triageTask(client, arena, text) !TaskTriage`, `storeLocked(...)`, and `seedPriorLocked(...)`.

## C. Give each served home an owned service lifetime

Files: `zig/src/http/boot.zig`, `zig/src/http/server.zig`, `zig/src/http/routes.zig`, and new `zig/src/heartbeat/service.zig`.

Each `serveHome` owns its service, Laya client and workers. Pass the service pointer through route options. The API should support `submitCreated(id, title, description) !void`, copying inputs it retains, `kick()`, and `stopAndDrain()`.

The request path must return the task's 201 without waiting for a slow provider and must continue serving unrelated requests. Do not hold the App, queue or event Hub lock during network calls or worker joins. Shutdown stops new admissions and timers, then drains owned work before closing the manager or database. Keep the manager callback target valid through shutdown; callbacks occur outside the manager lock. Two homes must have independent clients, cap logs, queues and shutdowns, with no global database mixing.

## D. Implement executor and safe launch as separate dependency tracks

Files: new `zig/src/heartbeat/{executor,settle,run_input}.zig` plus the heartbeat repository. Coordinate with `code/src/server/features/budgets/{repo,spend}.ts`, `code/src/server/router/{candidates,decisions,failover,accounts,registry}.ts`, `zig/src/runtimes/{launch,manager,routes}.zig`, and private Git/runtime integration.

On boot, fail interrupted `STARTED` wakes. Kick the serial sweep on boot, run events and a 60-second timer. Each sweep settles ended runs before starting pending work. Preserve `NOT_BEFORE`, live and mid-launch deduplication, ordered member/project/lane batches, parked origin, viewer/revoked/stale-assignment/paused checks, missing-task checks, budget and cap checks, and halt rechecks. Preserve timestamps, `run_id`, error details, and restore `PENDING` on the halt race.

Use the TypeScript budget source of truth: covering budget, UTC month, reported spend and registry-priced usage. Keep routing behavior aligned with candidate selection, decision, failover, account and registry modules; retain engine-failure handling, pool parking, retry/failover linkage and settlement. The safe launcher owns runtime admission and private-checkout integration. Its current gate is HTTP-only: require `HARNESS_TEST=1` and a non-empty `HARNESS_TEST_AGENTS`, otherwise return 503 `sandbox_unavailable`.

Calling `Manager.startRun` from heartbeat would bypass safety. Production launch depends on private Git/runtime ownership, legacy adoption, SRT, scoped tokens, read-only guard, halt and cleanup integration. Do not enable the minimal unsandboxed launch path. Before that integration, an explicitly owned fake agent may prove queue, run and settlement behavior; production work remains recoverable if dispatch is unavailable.

## Acceptance evidence

Use the real shared HTTP server and SQLite database with a controlled loopback Laya server. Hold the provider response and prove task creation returns 201 first. Edit the task while triage is waiting, release the provider, then verify the original triage text, classification, confidence, triage row, seeded prior and the task's new GET/edit hash. Separately test provider 503 and text-based fallback, explicit estimate zero, and a concurrent planner estimate winning. Keep a distinct null-to-prior transition test that checks the new hash.

Exercise halted dispatch, pending wake state, assignment and comment deduplication, exact UTF-16 excerpt boundaries, member permission, cap hierarchy and one cap log per member/hour. Restart with pending and interrupted-start work and prove recovery. With an owned fake agent, trigger the queue twice and prove one eligible batch run, block launch after grant revocation, and link run completion to a terminal wake. Shut down with an active provider request and overlap two homes with different task IDs to prove ownership isolation.

Run the same shared TypeScript/native expectation set after changes. Acceptance for this plan means the tests prove the cases above and existing gates pass; a passing isolated test alone does not establish full wake parity or production-safe dispatch.

## Source references

Use the current TypeScript implementations as behavioral authorities: `code/src/main.ts` (server wiring), `code/src/server/features/board/repo.ts`, `code/src/server/features/heartbeat/{api,triggers,repo,executor,settle,run-input}.ts`, `code/src/server/features/router/triage.ts`, `code/src/server/features/policies/{resolve,repo}.ts`, `code/src/server/features/laya/task.ts`, and `code/src/server/features/tracking/{api,estimates}.ts`. Preserve the existing shared HTTP/native conformance setup when adding equivalent cases.
