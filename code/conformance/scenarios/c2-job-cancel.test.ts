import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const jobs = "/api/runs/run-cancel/jobs";
const running = `${jobs}/job-running/cancel`;

function seed(db: Database) {
  const owner = seedSession(db, { admin: true, stepUp: true });
  const otherAdmin = seedSession(db, { admin: true, stepUp: true });
  const adminWithoutStepUp = seedSession(db, { admin: true });
  const staleAdmin = seedSession(db, { admin: true, stepUp: true });
  const member = seedSession(db, { stepUp: true });
  db.run("UPDATE sessions SET step_up_at = ? WHERE id = ?", [1, staleAdmin.sessionId]);
  db.run(`
    INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, ended_at) VALUES
      ('run-cancel', 'fake', '/tmp', 'Job cancellation', 'done', 1, 2),
      ('run-other', 'fake', '/tmp', 'Different run', 'done', 1, 2)
  `);
  const insert = db.query(`
    INSERT INTO tool_jobs
      (id, run_id, actor_id, tool, input_json, callback_hash, status, expires_at,
       lease_owner, lease_until, lease_generation, last_sequence, created_at, updated_at)
    VALUES (?, 'run-cancel', ?, 'fixture', 'null', 'fixture-callback-hash', ?, 3, ?, ?, 2, 1, 1, 2)
  `);
  insert.run("job-running", owner.userId, "running", "fixture-worker", 3);
  insert.run("job-queued", owner.userId, "queued", null, null);
  insert.run("job-waiting", owner.userId, "waiting", null, null);
  insert.run("job-completed", owner.userId, "completed", null, null);
  insert.run("job-failed", owner.userId, "failed", null, null);
  insert.run("job-member", member.userId, "queued", null, null);
  db.run(`
    INSERT INTO tool_job_events (job_id, sequence, idempotency_key, kind, payload_json, created_at)
    SELECT id, 1, 'fixture-progress', 'progress', '"started"', 2 FROM tool_jobs
  `);
  return { owner, otherAdmin, adminWithoutStepUp, staleAdmin, member };
}

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

async function expectCancellationRefused(
  server: Booted,
  sessions: ReturnType<typeof seed>,
): Promise<void> {
  const owner = api(server, sessions.owner);
  await expectError(await api(server).call("POST", running), 401, "unauthorized");
  await expectError(
    await api(server, sessions.member).call("POST", `${jobs}/job-member/cancel`),
    403,
    "forbidden",
  );
  for (const session of [sessions.adminWithoutStepUp, sessions.staleAdmin]) {
    await expectError(await api(server, session).call("POST", running), 403, "step_up_required");
  }
  for (const origin of [null, "https://wrong.example.test"]) {
    await expectError(
      await owner.call("POST", running, { headers: { origin } }),
      403,
      "forbidden origin",
    );
  }
  await expectError(
    await api(server, sessions.otherAdmin).call("POST", running),
    404,
    "unknown or terminal job",
  );
  for (const path of [
    "/api/runs/run-other/jobs/job-running/cancel",
    "/api/runs/missing/jobs/job-running/cancel",
    `${jobs}/missing/cancel`,
    `${jobs}/job-completed/cancel`,
    `${jobs}/job-failed/cancel`,
  ]) {
    await expectError(await owner.call("POST", path), 404, "unknown or terminal job");
  }
}

test("C2-job-cancel [phase:2][slice:runs] authorizes and scopes one atomic cancellation per active job", async () => {
  let sessions!: ReturnType<typeof seed>;
  const server = await boot({
    seed: (db) => {
      sessions = seed(db);
    },
  });
  try {
    const owner = api(server, sessions.owner);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const jobRows = db.query<{ id: string; updated_at: number }, []>(
      "SELECT * FROM tool_jobs ORDER BY id",
    );
    const eventRows = db.query("SELECT * FROM tool_job_events ORDER BY job_id, sequence");
    const jobsBefore = jobRows.all();
    const eventsBefore = eventRows.all();
    await expectCancellationRefused(server, sessions);
    expect(jobRows.all()).toEqual(jobsBefore);
    expect(eventRows.all()).toEqual(eventsBefore);

    const started = Date.now();
    const encoded = "/api/runs/run%2Dcancel/jobs/job%2Drunning/cancel";
    const [first, second] = await Promise.all([
      owner.call("POST", encoded),
      owner.call("POST", running),
    ]);
    const [success, retry] = first.status === 200 ? [first, second] : [second, first];
    expect(success.status).toBe(200);
    expect(await success.json()).toEqual({ cancelled: true });
    await expectError(retry, 404, "unknown or terminal job");
    for (const state of ["queued", "waiting"]) {
      const path = `/api/runs/run%2Dcancel/jobs/job%2D${state}/cancel`;
      expect(await owner.json("POST", path)).toEqual({ cancelled: true });
      await expectError(await owner.call("POST", path), 404, "unknown or terminal job");
    }

    const jobsAfter = jobRows.all();
    const ended = Date.now();
    expect(jobsAfter).toEqual(
      jobsBefore.map((row, i) => {
        if (!["job-running", "job-queued", "job-waiting"].includes(row.id)) return row;
        const updated_at = jobsAfter[i]?.updated_at ?? 0;
        expect(updated_at).toBeGreaterThanOrEqual(started);
        expect(updated_at).toBeLessThanOrEqual(ended);
        return { ...row, status: "cancelled", lease_owner: null, lease_until: null, updated_at };
      }),
    );
    expect(eventRows.all()).toEqual(eventsBefore);
    await expectError(await owner.call("POST", running), 404, "unknown or terminal job");
    expect(jobRows.all()).toEqual(jobsAfter);
    expect(eventRows.all()).toEqual(eventsBefore);
  } finally {
    await server.stop();
  }
});
