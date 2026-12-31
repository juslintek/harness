import { afterAll, expect, test } from "bun:test";
import { createUser } from "../auth/api";
import { dispatchNextToolJob } from "./job-dispatcher";
import {
  cancelOwnedToolJob,
  createDurableToolJob,
  getOwnedToolJob,
  listToolJobEvents,
  postDurableToolJobCallback,
} from "./jobs";
import { cleanup, fixture } from "./manager-kit";

afterAll(cleanup);
function makeJob(now = Date.now()) {
  const f = fixture();
  const actorId = createUser(f.db, {
    email: "dispatch@example.test",
    name: "Dispatch owner",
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
  return { ...f, actorId, ...created };
}

function waitForAbort(
  f: ReturnType<typeof makeJob>,
  worker: string,
  leaseMs: number,
  clock?: () => number,
) {
  let observeAbort!: () => void;
  const aborted = new Promise<void>((resolve) => {
    observeAbort = resolve;
  });
  const running = dispatchNextToolJob(f.db, {
    worker,
    leaseMs,
    ...(clock ? { clock } : {}),
    executeAuthorized: (_job, signal) =>
      new Promise((resolve) => {
        signal.addEventListener(
          "abort",
          () => {
            observeAbort();
            resolve({ kind: "result", payload: null });
          },
          { once: true },
        );
      }),
  });
  return { aborted, running };
}

test("dispatcher is idle for an empty queue and persists an executor result", async () => {
  const empty = fixture();
  expect(
    await dispatchNextToolJob(empty.db, {
      worker: "worker-a",
      leaseMs: 1000,
      executeAuthorized: async () => ({ kind: "result", payload: null }),
    }),
  ).toEqual({ status: "idle" });

  const f = makeJob();
  const outcome = await dispatchNextToolJob(f.db, {
    worker: "worker-a",
    leaseMs: 1000,
    executeAuthorized: async (job) => {
      expect(
        postDurableToolJobCallback(f.db, {
          id: job.id,
          callbackToken: f.callbackToken,
          sequence: 1,
          leaseGeneration: job.leaseGeneration,
          idempotencyKey: "progress-before-result",
          kind: "progress",
          payload: { phase: "running" },
        }),
      ).toBe("accepted");
      return { kind: "result", payload: { jobId: job.id } };
    },
  });
  expect(outcome).toEqual({ status: "completed" });
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)).toMatchObject({
    status: "completed",
    result: { jobId: f.job.id },
    leaseOwner: null,
  });
  expect(listToolJobEvents(f.db, f.job.id).map((event) => event.sequence)).toEqual([1, 2]);
});

test("pre-aborted shutdown does not claim or execute queued work", async () => {
  const f = makeJob();
  const shutdown = new AbortController();
  shutdown.abort();
  let called = false;
  expect(
    await dispatchNextToolJob(f.db, {
      worker: "worker-a",
      leaseMs: 1000,
      signal: shutdown.signal,
      executeAuthorized: async () => {
        called = true;
        return { kind: "result", payload: { unexpected: true } };
      },
    }),
  ).toEqual({ status: "aborted" });
  expect(called).toBe(false);
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)?.status).toBe("queued");
});

test("only one dispatcher executes a queued job at a time", async () => {
  const f = makeJob();
  let release!: () => void;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  let executions = 0;
  const first = dispatchNextToolJob(f.db, {
    worker: "worker-a",
    leaseMs: 1000,
    executeAuthorized: async () => {
      executions += 1;
      await gate;
      return { kind: "result", payload: { ok: true } };
    },
  });
  expect(
    await dispatchNextToolJob(f.db, {
      worker: "worker-b",
      leaseMs: 1000,
      executeAuthorized: async () => {
        executions += 1;
        return { kind: "result", payload: { ok: false } };
      },
    }),
  ).toEqual({ status: "idle" });
  release();
  expect(await first).toEqual({ status: "completed" });
  expect(executions).toBe(1);
});

test("active lease renewal prevents another dispatcher from duplicating a long execution", async () => {
  const start = Date.now();
  let time = start;
  const clock = () => time;
  const f = makeJob(start);
  let release!: () => void;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  let executions = 0;
  const first = dispatchNextToolJob(f.db, {
    worker: "worker-a",
    leaseMs: 60,
    clock,
    executeAuthorized: async () => {
      executions += 1;
      await gate;
      return { kind: "result", payload: { ok: true } };
    },
  });
  await new Promise((resolve) => setTimeout(resolve, 25));
  time += 30;
  await new Promise((resolve) => setTimeout(resolve, 35));
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)?.leaseUntil).toBeGreaterThan(start + 60);
  expect(
    await dispatchNextToolJob(f.db, {
      worker: "worker-b",
      leaseMs: 60,
      clock,
      executeAuthorized: async () => {
        executions += 1;
        return { kind: "result", payload: { duplicate: true } };
      },
    }),
  ).toEqual({ status: "idle" });
  expect(executions).toBe(1);
  release();
  expect(await first).toEqual({ status: "completed" });
});

test("waiting releases the lease and a callback requeues the job", async () => {
  const f = makeJob();
  expect(
    await dispatchNextToolJob(f.db, {
      worker: "worker-a",
      leaseMs: 1000,
      executeAuthorized: async () => ({ kind: "wait" }),
    }),
  ).toEqual({ status: "waiting" });
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)).toMatchObject({
    status: "waiting",
    leaseOwner: null,
  });
  expect(
    postDurableToolJobCallback(f.db, {
      id: f.job.id,
      callbackToken: f.callbackToken,
      sequence: 1,
      leaseGeneration: 1,
      idempotencyKey: "wake",
      kind: "progress",
      payload: { ready: true },
    }),
  ).toBe("accepted");
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)?.status).toBe("queued");
});

test("executor failures are terminal and do not persist exception details", async () => {
  const f = makeJob();
  expect(
    await dispatchNextToolJob(f.db, {
      worker: "worker-a",
      leaseMs: 1000,
      executeAuthorized: async () => {
        throw new Error("secret-bearing provider output");
      },
    }),
  ).toEqual({ status: "failed" });
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)).toMatchObject({
    status: "failed",
    error: "tool execution failed",
  });
  expect(JSON.stringify(listToolJobEvents(f.db, f.job.id))).not.toContain("secret-bearing");
});

test("expired dispatcher is fenced after replacement claim or cancellation", async () => {
  const start = Date.now();
  let time = start;
  const clock = () => time;
  const f = makeJob(start);
  const { aborted: fenceAborted, running: stale } = waitForAbort(f, "worker-a", 30, clock);
  time += 31;
  expect(
    await dispatchNextToolJob(f.db, {
      worker: "worker-b",
      leaseMs: 100,
      clock,
      executeAuthorized: async () => ({ kind: "result", payload: { owner: "replacement" } }),
    }),
  ).toEqual({ status: "completed" });
  await fenceAborted;
  expect(await stale).toEqual({ status: "stale" });
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)?.result).toEqual({ owner: "replacement" });
});

test("cancellation aborts executor and prevents its late result", async () => {
  const f = makeJob();
  const { aborted, running } = waitForAbort(f, "worker-c", 30);
  expect(cancelOwnedToolJob(f.db, f.job.id, f.actorId)).toBe(true);
  await aborted;
  expect(await running).toEqual({ status: "terminal" });
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)?.status).toBe("cancelled");
});

test("shutdown abort reaches executor and yields the job for restart", async () => {
  const f = makeJob();
  const shutdown = new AbortController();
  let observeAbort!: () => void;
  const aborted = new Promise<void>((resolve) => {
    observeAbort = resolve;
  });
  const running = dispatchNextToolJob(f.db, {
    worker: "worker-a",
    leaseMs: 1000,
    signal: shutdown.signal,
    executeAuthorized: (_job, signal) =>
      new Promise((resolve) => {
        signal.addEventListener(
          "abort",
          () => {
            observeAbort();
            resolve({ kind: "wait" });
          },
          { once: true },
        );
      }),
  });
  shutdown.abort();
  await aborted;
  expect(await running).toEqual({ status: "waiting" });
  expect(getOwnedToolJob(f.db, f.job.id, f.actorId)?.status).toBe("waiting");
});
