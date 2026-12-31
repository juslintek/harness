import type { Database } from "bun:sqlite";
import type { ToolJobEventKind } from "./jobs-events-repo";

type ToolJobStatus = "queued" | "running" | "waiting" | "completed" | "failed" | "cancelled";

export interface ToolJob {
  id: string;
  runId: string;
  actorId: string;
  orgId: string | null;
  tool: string;
  input: unknown;
  status: ToolJobStatus;
  expiresAt: number;
  leaseOwner: string | null;
  leaseUntil: number | null;
  leaseGeneration: number;
  lastSequence: number;
  result: unknown | null;
  error: string | null;
  createdAt: number;
  updatedAt: number;
}

interface JobRow {
  id: string;
  run_id: string;
  actor_id: string;
  org_id: string | null;
  tool: string;
  input_json: string;
  callback_hash: string;
  status: ToolJobStatus;
  expires_at: number;
  lease_owner: string | null;
  lease_until: number | null;
  lease_generation: number;
  last_sequence: number;
  result_json: string | null;
  error: string | null;
  created_at: number;
  updated_at: number;
}

function fromRow(row: JobRow): ToolJob {
  return {
    id: row.id,
    runId: row.run_id,
    actorId: row.actor_id,
    orgId: row.org_id,
    tool: row.tool,
    input: JSON.parse(row.input_json) as unknown,
    status: row.status,
    expiresAt: row.expires_at,
    leaseOwner: row.lease_owner,
    leaseUntil: row.lease_until,
    leaseGeneration: row.lease_generation,
    lastSequence: row.last_sequence,
    result: row.result_json === null ? null : (JSON.parse(row.result_json) as unknown),
    error: row.error,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

function selectJob(db: Database, id: string): JobRow | null {
  return db.query<JobRow, [string]>("SELECT * FROM tool_jobs WHERE id = ?").get(id) ?? null;
}

export function createToolJob(
  db: Database,
  job: {
    id: string;
    runId: string;
    actorId: string;
    orgId: string | null;
    tool: string;
    input: unknown;
    callbackHash: string;
    expiresAt: number;
    now?: number;
  },
): ToolJob {
  const now = job.now ?? Date.now();
  db.query(
    `INSERT INTO tool_jobs
       (id, run_id, actor_id, org_id, tool, input_json, callback_hash, status, expires_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?, ?)`,
  ).run(
    job.id,
    job.runId,
    job.actorId,
    job.orgId,
    job.tool,
    JSON.stringify(job.input),
    job.callbackHash,
    job.expiresAt,
    now,
    now,
  );
  const row = selectJob(db, job.id);
  if (!row) throw new Error("tool job insert failed");
  return fromRow(row);
}

export function getToolJob(db: Database, id: string): ToolJob | null {
  const row = selectJob(db, id);
  return row ? fromRow(row) : null;
}

export function getOwnedToolJob(db: Database, id: string, actorId: string): ToolJob | null {
  const row = db
    .query<JobRow, [string, string]>("SELECT * FROM tool_jobs WHERE id = ? AND actor_id = ?")
    .get(id, actorId);
  return row ? fromRow(row) : null;
}

export function listOwnedToolJobs(
  db: Database,
  actorId: string,
  runId: string,
  limit = 50,
): ToolJob[] {
  return db
    .query<JobRow, [string, string, number]>(
      "SELECT * FROM tool_jobs WHERE actor_id = ? AND run_id = ? ORDER BY created_at DESC, id DESC LIMIT ?",
    )
    .all(actorId, runId, limit)
    .map(fromRow);
}

export function claimToolJob(
  db: Database,
  id: string,
  worker: string,
  leaseMs: number,
  now: number = Date.now(),
): ToolJob | null {
  if (!worker || leaseMs <= 0) throw new Error("invalid lease");
  const changed = db
    .query(
      `UPDATE tool_jobs
        SET status = 'running', lease_owner = ?, lease_until = ?,
            lease_generation = lease_generation + 1, updated_at = ?
      WHERE id = ? AND expires_at > ? AND (status = 'queued' OR (status = 'running' AND lease_until <= ?))`,
    )
    .run(worker, now + leaseMs, now, id, now, now).changes;
  if (changed !== 1) return null;
  return getToolJob(db, id);
}

export function yieldToolJob(
  db: Database,
  id: string,
  worker: string,
  generation: number,
  now: number = Date.now(),
): boolean {
  return (
    db
      .query(
        `UPDATE tool_jobs SET status = 'waiting', lease_owner = NULL, lease_until = NULL, updated_at = ?
        WHERE id = ? AND status = 'running' AND lease_owner = ? AND lease_generation = ? AND lease_until > ?`,
      )
      .run(now, id, worker, generation, now).changes === 1
  );
}

function callbackReplay(
  db: Database,
  input: { id: string; sequence?: number; idempotencyKey: string; kind: ToolJobEventKind },
  payloadJson: string,
): "replay" | "sequence_conflict" | null {
  const existing = db
    .query<{ sequence: number; kind: ToolJobEventKind; payload_json: string }, [string, string]>(
      "SELECT sequence, kind, payload_json FROM tool_job_events WHERE job_id = ? AND idempotency_key = ?",
    )
    .get(input.id, input.idempotencyKey);
  if (!existing) return null;
  return (input.sequence === undefined || existing.sequence === input.sequence) &&
    existing.kind === input.kind &&
    existing.payload_json === payloadJson
    ? "replay"
    : "sequence_conflict";
}

function writeCallback(
  db: Database,
  input: {
    id: string;
    sequence: number;
    idempotencyKey: string;
    kind: ToolJobEventKind;
    payload: unknown;
  },
  row: JobRow,
  payloadJson: string,
  now: number,
): void {
  db.query(
    `INSERT INTO tool_job_events (job_id, sequence, idempotency_key, kind, payload_json, created_at)
     VALUES (?, ?, ?, ?, ?, ?)`,
  ).run(input.id, input.sequence, input.idempotencyKey, input.kind, payloadJson, now);
  const status =
    input.kind === "result"
      ? "completed"
      : input.kind === "error"
        ? "failed"
        : row.status === "waiting"
          ? "queued"
          : row.status;
  const result = input.kind === "result" ? payloadJson : row.result_json;
  const error =
    input.kind === "error"
      ? String((input.payload as { message?: unknown })?.message ?? "tool failed")
      : row.error;
  db.query(
    `UPDATE tool_jobs SET status = ?, last_sequence = ?, result_json = ?, error = ?, lease_owner = CASE WHEN ? IN ('completed', 'failed') THEN NULL ELSE lease_owner END, lease_until = CASE WHEN ? IN ('completed', 'failed') THEN NULL ELSE lease_until END, updated_at = ? WHERE id = ?`,
  ).run(status, input.sequence, result, error, status, status, now, input.id);
}

type ToolJobCallbackInput = {
  id: string;
  callbackHash: string;
  leaseGeneration: number;
  sequence?: number;
  allocateSequence?: boolean;
  idempotencyKey: string;
  kind: ToolJobEventKind;
  payload: unknown;
  now?: number;
};

type CallbackResult =
  | "accepted"
  | "replay"
  | "unauthorized"
  | "sequence_conflict"
  | "stale"
  | "terminal"
  | "expired";

function staleCallback(row: JobRow, input: ToolJobCallbackInput, now: number): boolean {
  return (
    input.leaseGeneration < 1 ||
    input.leaseGeneration !== row.lease_generation ||
    (input.allocateSequence && row.status !== "running") ||
    (row.status === "running" && (row.lease_until ?? 0) <= now)
  );
}

function applyCallbackEvent(
  db: Database,
  row: JobRow,
  input: ToolJobCallbackInput,
  payloadJson: string,
  now: number,
): CallbackResult {
  if (input.allocateSequence) {
    const replay = callbackReplay(db, input, payloadJson);
    if (replay) return replay;
  }
  if (staleCallback(row, input, now)) return "stale";
  if (!input.allocateSequence && input.sequence === undefined) return "sequence_conflict";
  const sequence = input.sequence ?? row.last_sequence + 1;
  const callbackInput = { ...input, sequence };
  if (!input.allocateSequence) {
    const replay = callbackReplay(db, callbackInput, payloadJson);
    if (replay) return replay;
  }
  if (["completed", "failed", "cancelled"].includes(row.status)) return "terminal";
  if (sequence !== row.last_sequence + 1) return "sequence_conflict";
  writeCallback(db, callbackInput, row, payloadJson, now);
  return "accepted";
}

export function recordToolJobCallback(db: Database, input: ToolJobCallbackInput): CallbackResult {
  const now = input.now ?? Date.now();
  const payloadJson = JSON.stringify(input.payload);
  if (payloadJson === undefined) throw new Error("callback payload is not JSON serializable");
  return db
    .transaction(() => {
      const row = db
        .query<JobRow, [string, string]>(
          "SELECT * FROM tool_jobs WHERE id = ? AND callback_hash = ?",
        )
        .get(input.id, input.callbackHash);
      if (!row) return "unauthorized";
      if (row.expires_at <= now) return "expired";
      return applyCallbackEvent(db, row, input, payloadJson, now);
    })
    .immediate();
}
