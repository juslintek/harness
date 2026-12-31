import type { Database } from "bun:sqlite";
import { timingSafeEqual } from "node:crypto";
import {
  cancelOwnedToolJob as cancelJob,
  listToolJobEvents as readJobEvents,
  type ToolJobEvent,
  type ToolJobEventKind,
} from "./jobs-events-repo";
import {
  claimToolJob,
  createToolJob,
  getOwnedToolJob,
  type getToolJob,
  listOwnedToolJobs,
  recordToolJobCallback,
  yieldToolJob,
} from "./jobs-repo";

const TOKEN_PREFIX = "htjob_";
const CALLBACK_TTL_MS = 24 * 60 * 60 * 1000;

function tokenHash(token: string): string {
  return new Bun.CryptoHasher("sha256").update(token).digest("hex");
}

function getToolJobCallbackHash(
  db: Database,
  id: string,
): { hash: string; expiresAt: number } | null {
  const row = db
    .query<{ callback_hash: string; expires_at: number }, [string]>(
      "SELECT callback_hash, expires_at FROM tool_jobs WHERE id = ?",
    )
    .get(id);
  return row ? { hash: row.callback_hash, expiresAt: row.expires_at } : null;
}

export function createDurableToolJob(
  db: Database,
  input: {
    id: string;
    runId: string;
    actorId: string;
    orgId: string | null;
    tool: string;
    input: unknown;
    now?: number;
    expiresAt?: number;
  },
): { job: NonNullable<ReturnType<typeof getToolJob>>; callbackToken: string } {
  const now = input.now ?? Date.now();
  const callbackToken = `${TOKEN_PREFIX}${Buffer.from(
    crypto.getRandomValues(new Uint8Array(32)),
  ).toString("base64url")}`;
  const job = createToolJob(db, {
    ...input,
    now,
    expiresAt: input.expiresAt ?? now + CALLBACK_TTL_MS,
    callbackHash: tokenHash(callbackToken),
  });
  return { job, callbackToken };
}

export function verifyDurableToolJobCallback(
  db: Database,
  input: { id: string; callbackToken: string; now?: number },
): "unauthorized" | "expired" | null {
  if (!input.callbackToken.startsWith(TOKEN_PREFIX)) return "unauthorized";
  const stored = getToolJobCallbackHash(db, input.id);
  if (!stored) return "unauthorized";
  const expected = Buffer.from(stored.hash, "hex");
  const presented = Buffer.from(tokenHash(input.callbackToken), "hex");
  if (expected.length !== presented.length || !timingSafeEqual(expected, presented)) {
    return "unauthorized";
  }
  return stored.expiresAt <= (input.now ?? Date.now()) ? "expired" : null;
}

export function postDurableToolJobCallback(
  db: Database,
  input: {
    id: string;
    callbackToken: string;
    sequence: number;
    idempotencyKey: string;
    leaseGeneration: number;
    kind: ToolJobEventKind;
    payload: unknown;
    now?: number;
  },
): ReturnType<typeof recordToolJobCallback> {
  const verification = verifyDurableToolJobCallback(db, input);
  if (verification) return verification;
  return recordToolJobCallback(db, { ...input, callbackHash: tokenHash(input.callbackToken) });
}

export function cancelOwnedToolJob(
  db: Database,
  id: string,
  actorId: string,
  now?: number,
  runId?: string,
): boolean {
  return cancelJob(db, id, actorId, now, runId);
}

export function listToolJobEvents(db: Database, id: string, after?: number): ToolJobEvent[] {
  return readJobEvents(db, id, after);
}

export function renewToolJobLease(
  db: Database,
  id: string,
  worker: string,
  generation: number,
  leaseMs: number,
  now?: number,
): boolean {
  if (!worker || leaseMs <= 0) throw new Error("invalid lease");
  const timestamp = now ?? Date.now();
  return (
    db
      .query(
        `UPDATE tool_jobs SET lease_until = ?, updated_at = ?
        WHERE id = ? AND status = 'running' AND lease_owner = ? AND lease_generation = ?
          AND lease_until > ? AND expires_at > ?`,
      )
      .run(timestamp + leaseMs, timestamp, id, worker, generation, timestamp, timestamp).changes ===
    1
  );
}

export function recordDurableToolJobOutcome(
  db: Database,
  input: {
    id: string;
    leaseGeneration: number;
    idempotencyKey: string;
    kind: "result" | "error";
    payload: unknown;
    now?: number;
  },
): ReturnType<typeof recordToolJobCallback> {
  const callback = getToolJobCallbackHash(db, input.id);
  return callback
    ? recordToolJobCallback(db, { ...input, callbackHash: callback.hash, allocateSequence: true })
    : "unauthorized";
}

export { claimToolJob, getOwnedToolJob, listOwnedToolJobs, yieldToolJob };
