import type { Database } from "bun:sqlite";

export type ToolJobEventKind = "progress" | "result" | "error";

export interface ToolJobEvent {
  sequence: number;
  idempotencyKey: string;
  kind: ToolJobEventKind;
  payload: unknown;
  createdAt: number;
}

export function listToolJobEvents(db: Database, id: string, after = 0): ToolJobEvent[] {
  return db
    .query<
      {
        sequence: number;
        idempotency_key: string;
        kind: ToolJobEventKind;
        payload_json: string;
        created_at: number;
      },
      [string, number]
    >(
      `SELECT sequence, idempotency_key, kind, payload_json, created_at
         FROM tool_job_events WHERE job_id = ? AND sequence > ? ORDER BY sequence`,
    )
    .all(id, after)
    .map((row) => ({
      sequence: row.sequence,
      idempotencyKey: row.idempotency_key,
      kind: row.kind,
      payload: JSON.parse(row.payload_json) as unknown,
      createdAt: row.created_at,
    }));
}

export function cancelOwnedToolJob(
  db: Database,
  id: string,
  actorId: string,
  now: number = Date.now(),
  runId: string | null = null,
): boolean {
  return (
    db
      .query(
        `UPDATE tool_jobs SET status = 'cancelled', lease_owner = NULL, lease_until = NULL, updated_at = ?
        WHERE id = ? AND actor_id = ? AND (? IS NULL OR run_id = ?)
          AND status IN ('queued', 'running', 'waiting')`,
      )
      .run(now, id, actorId, runId, runId).changes === 1
  );
}
