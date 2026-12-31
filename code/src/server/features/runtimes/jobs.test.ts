import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { openDb } from "../../db/db";
import { createUser } from "../auth/api";
import {
  cancelOwnedToolJob,
  claimToolJob,
  createDurableToolJob,
  getOwnedToolJob,
  listToolJobEvents,
  postDurableToolJobCallback,
  yieldToolJob,
} from "./jobs";
import { cleanup, fixture } from "./manager-kit";

afterAll(cleanup);

function finishJob(f: ReturnType<typeof makeJob>) {
  const result = postDurableToolJobCallback(f.db, {
    id: f.job.id,
    callbackToken: f.callbackToken,
    sequence: 2,
    leaseGeneration: 3,
    idempotencyKey: "evt-2",
    kind: "result",
    payload: { exitCode: 0 },
    now: 1_014,
  });
  expect(result).toBe("accepted");
  expect(
    postDurableToolJobCallback(f.db, {
      id: f.job.id,
      callbackToken: f.callbackToken,
      sequence: 2,
      leaseGeneration: 3,
      idempotencyKey: "evt-2",
      kind: "result",
      payload: { exitCode: 0 },
      now: 1_015,
    }),
  ).toBe("replay");
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)).toMatchObject({
    status: "completed",
    lastSequence: 2,
    result: { exitCode: 0 },
    leaseOwner: null,
  });
  expect(listToolJobEvents(f.db, f.job.id)).toHaveLength(2);
  expect(cancelOwnedToolJob(f.db, f.job.id, f.actorId)).toBe(false);
}

function makeJob(now = 1000) {
  const f = fixture();
  const actorId = createUser(f.db, {
    email: "job@example.test",
    name: "Job owner",
    instanceAdmin: true,
  });
  const runId = Bun.randomUUIDv7();
  f.db
    .query(
      "INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES (?, 'claude', ?, 'build', 'running', ?)",
    )
    .run(runId, f.repo, now);
  const created = createDurableToolJob(f.db, {
    id: Bun.randomUUIDv7(),
    runId,
    actorId,
    orgId: null,
    tool: "build",
    input: { command: "bun test" },
    now,
    expiresAt: now + 60_000,
  });
  return { ...f, actorId, runId, ...created };
}

test("tool job state survives reopen and callback tokens are stored only as hashes", () => {
  const f = makeJob();
  const tokenHash = f.db
    .query<{ callback_hash: string }, [string]>("SELECT callback_hash FROM tool_jobs WHERE id = ?")
    .get(f.job.id)?.callback_hash;
  expect(tokenHash).toBeString();
  expect(tokenHash).not.toContain(f.callbackToken);

  const dbPath = join(f.home, "..", "harness.db");
  f.db.close();
  const reopened = openDb(dbPath);
  try {
    expect(getOwnedToolJob(reopened, f.job.id, f.actorId)?.input).toEqual({ command: "bun test" });
    expect(getOwnedToolJob(reopened, f.job.id, "another-user")).toBeNull();
  } finally {
    reopened.close();
  }
});

test("claims are exclusive, expired leases fence stale workers, callbacks are ordered and replayable", () => {
  const f = makeJob(1_000);
  const first = claimToolJob(f.db, f.job.id, "worker-a", 10, 1_000);
  expect(first?.leaseGeneration).toBe(1);
  expect(claimToolJob(f.db, f.job.id, "worker-b", 10, 1_009)).toBeNull();

  const second = claimToolJob(f.db, f.job.id, "worker-b", 10, 1_010);
  expect(second?.leaseGeneration).toBe(2);
  expect(yieldToolJob(f.db, f.job.id, "worker-a", 1, 1_011)).toBe(false);
  expect(yieldToolJob(f.db, f.job.id, "worker-b", 2, 1_011)).toBe(true);

  const callback = (over: Partial<Parameters<typeof postDurableToolJobCallback>[1]>) =>
    postDurableToolJobCallback(f.db, {
      id: f.job.id,
      callbackToken: f.callbackToken,
      sequence: 1,
      leaseGeneration: 2,
      idempotencyKey: "evt-1",
      kind: "progress",
      payload: { text: "running" },
      now: 1_012,
      ...over,
    });
  expect(callback({ callbackToken: "htjob_invalid" })).toBe("unauthorized");
  expect(callback({ leaseGeneration: 1 })).toBe("stale");
  expect(callback({ sequence: 2 })).toBe("sequence_conflict");
  expect(callback({})).toBe("accepted");
  expect(callback({})).toBe("replay");
  expect(callback({ payload: { text: "different" } })).toBe("sequence_conflict");
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)?.status).toBe("queued");
  const third = claimToolJob(f.db, f.job.id, "worker-c", 10, 1_013);
  expect(third?.leaseGeneration).toBe(3);
  expect(callback({ sequence: 2, idempotencyKey: "evt-2", leaseGeneration: 2 })).toBe("stale");
  finishJob(f);
});

test("expired worker cannot yield a job before a replacement claim", () => {
  const f = makeJob(1_000);
  const first = claimToolJob(f.db, f.job.id, "worker-a", 10, 1_000);
  expect(first?.leaseGeneration).toBe(1);
  expect(yieldToolJob(f.db, f.job.id, "worker-a", 1, 1_010)).toBe(false);
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)).toMatchObject({
    status: "running",
    leaseOwner: "worker-a",
    leaseGeneration: 1,
  });
  const replacement = claimToolJob(f.db, f.job.id, "worker-b", 10, 1_010);
  expect(replacement).toMatchObject({
    status: "running",
    leaseOwner: "worker-b",
    leaseGeneration: 2,
  });
});

test("expired callbacks and cancellation stop further callbacks", () => {
  const f = makeJob(2_000);
  const claim = claimToolJob(f.db, f.job.id, "worker", 10, 2_000);
  expect(claim?.leaseGeneration).toBe(1);
  expect(cancelOwnedToolJob(f.db, f.job.id, "another-user", 2_001)).toBe(false);
  expect(cancelOwnedToolJob(f.db, f.job.id, f.actorId, 2_001)).toBe(true);
  expect(
    postDurableToolJobCallback(f.db, {
      id: f.job.id,
      callbackToken: f.callbackToken,
      sequence: 1,
      leaseGeneration: 1,
      idempotencyKey: "late",
      kind: "result",
      payload: { exitCode: 0 },
      now: 2_002,
    }),
  ).toBe("terminal");

  const expired = makeJob(3_000);
  expect(
    postDurableToolJobCallback(expired.db, {
      id: expired.job.id,
      callbackToken: expired.callbackToken,
      sequence: 1,
      leaseGeneration: 0,
      idempotencyKey: "expired",
      kind: "result",
      payload: { exitCode: 0 },
      now: 64_000,
    }),
  ).toBe("expired");
});
