import type { Database } from "bun:sqlite";
import { claimToolJob, recordDurableToolJobOutcome, renewToolJobLease, yieldToolJob } from "./jobs";
import type { ToolJob } from "./jobs-repo";
import { getToolJob } from "./jobs-repo";

const MAX_RESULT_BYTES = 64 * 1024;

type ExecutionResult = { kind: "result"; payload: unknown } | { kind: "wait" };
type DispatchInput = {
  worker: string;
  leaseMs: number;
  executeAuthorized: (job: ToolJob, signal: AbortSignal) => Promise<ExecutionResult>;
  signal?: AbortSignal;
  clock?: () => number;
};

export type DispatchOutcome =
  | { status: "idle" }
  | { status: "aborted" }
  | { status: "claimed_elsewhere" }
  | { status: "waiting" }
  | { status: "completed" }
  | { status: "failed" }
  | { status: "stale" }
  | { status: "terminal" };

function saveOutcome(
  db: Database,
  job: ToolJob,
  kind: "result" | "error",
  payload: unknown,
  now?: number,
): DispatchOutcome {
  const result = recordDurableToolJobOutcome(db, {
    id: job.id,
    leaseGeneration: job.leaseGeneration,
    idempotencyKey: `dispatch:${job.id}:${job.leaseGeneration}`,
    kind,
    payload,
    ...(now === undefined ? {} : { now }),
  });
  if (result === "stale") return { status: "stale" };
  if (result !== "accepted" && result !== "replay") return { status: "terminal" };
  return { status: kind === "result" ? "completed" : "failed" };
}

function interruptedOutcome(db: Database, id: string): DispatchOutcome {
  return getToolJob(db, id)?.status === "cancelled" ? { status: "terminal" } : { status: "stale" };
}

function yieldOrReportFence(
  db: Database,
  job: ToolJob,
  worker: string,
  now: number,
): DispatchOutcome {
  if (yieldToolJob(db, job.id, worker, job.leaseGeneration, now)) return { status: "waiting" };
  return interruptedOutcome(db, job.id);
}

function abortOutcome(
  db: Database,
  job: ToolJob,
  worker: string,
  input: { signal?: AbortSignal; clock?: () => number },
  fenceLost: boolean,
): DispatchOutcome | null {
  if (fenceLost) return interruptedOutcome(db, job.id);
  if (input.signal?.aborted)
    return yieldOrReportFence(db, job, worker, input.clock?.() ?? Date.now());
  return null;
}

function persistResult(
  db: Database,
  job: ToolJob,
  payload: unknown,
  now?: number,
): DispatchOutcome {
  const json = JSON.stringify(payload);
  if (json === undefined || Buffer.byteLength(json) > MAX_RESULT_BYTES) {
    return saveOutcome(db, job, "error", { message: "tool result too large" }, now);
  }
  return saveOutcome(db, job, "result", JSON.parse(json) as unknown, now);
}

async function executeClaimedJob(
  db: Database,
  job: ToolJob,
  input: DispatchInput,
): Promise<DispatchOutcome> {
  const controller = new AbortController();
  const onShutdown = () => controller.abort(input.signal?.reason);
  if (input.signal?.aborted) onShutdown();
  input.signal?.addEventListener("abort", onShutdown, { once: true });
  let fenceLost = false;
  const heartbeat = setInterval(
    () => {
      const heartbeatNow = input.clock?.() ?? Date.now();
      if (
        !renewToolJobLease(
          db,
          job.id,
          input.worker,
          job.leaseGeneration,
          input.leaseMs,
          heartbeatNow,
        )
      ) {
        fenceLost = true;
        controller.abort();
      }
    },
    Math.max(1, Math.floor(input.leaseMs / 3)),
  );

  try {
    const outcome = await input.executeAuthorized(job, controller.signal);
    const aborted = abortOutcome(db, job, input.worker, input, fenceLost);
    if (aborted) return aborted;
    if (outcome.kind === "wait") {
      return yieldOrReportFence(db, job, input.worker, input.clock?.() ?? Date.now());
    }
    return persistResult(db, job, outcome.payload, input.clock?.() ?? Date.now());
  } catch {
    const aborted = abortOutcome(db, job, input.worker, input, fenceLost);
    if (aborted) return aborted;
    return saveOutcome(
      db,
      job,
      "error",
      { message: "tool execution failed" },
      input.clock?.() ?? Date.now(),
    );
  } finally {
    clearInterval(heartbeat);
    input.signal?.removeEventListener("abort", onShutdown);
  }
}

export async function dispatchNextToolJob(
  db: Database,
  input: DispatchInput,
): Promise<DispatchOutcome> {
  if (input.signal?.aborted) return { status: "aborted" };
  const now = input.clock?.() ?? Date.now();
  const candidate = db
    .query<{ id: string }, [number, number]>(
      `SELECT id FROM tool_jobs WHERE expires_at > ?
         AND (status = 'queued' OR (status = 'running' AND lease_until <= ?))
       ORDER BY created_at, id LIMIT 1`,
    )
    .get(now, now);
  if (!candidate) return { status: "idle" };
  const job = claimToolJob(db, candidate.id, input.worker, input.leaseMs, now);
  if (!job) return { status: "claimed_elsewhere" };
  return executeClaimedJob(db, job, input);
}
