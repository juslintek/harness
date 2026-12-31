import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const jobsPath = "/api/runs/run-jobs/jobs";
const detailPath = `${jobsPath}/job-special`;
const eventsPath = `${detailPath}/events`;
const input = { target: ["🌱", "\ud800"], enabled: false };
const result = [null, 1.5, { done: true }];
const events = [
  { sequence: 1, idempotencyKey: "start", kind: "progress", payload: "started", createdAt: 11 },
  { sequence: 2, idempotencyKey: "tick", kind: "progress", payload: null, createdAt: 12 },
  { sequence: 3, idempotencyKey: "finish", kind: "result", payload: result, createdAt: 13 },
];

let owner: SeededSession;
let otherAdmin: SeededSession;
let member: SeededSession;
const lazy = lazyBoot({ seed });
afterAll(() => lazy.stop());

function seed(db: Database): void {
  owner = seedSession(db, { admin: true });
  otherAdmin = seedSession(db, { admin: true });
  member = seedSession(db);
  db.run(`
    INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, ended_at) VALUES
      ('run-jobs', 'fake', '/tmp', 'Job reads', 'done', 1, 2),
      ('run-other', 'fake', '/tmp', 'Different run', 'done', 1, 2),
      ('run-empty', 'fake', '/tmp', 'Empty', 'done', 1, 2)
  `);
  const insertJob = db.query(`
    INSERT INTO tool_jobs
      (id, run_id, actor_id, tool, input_json, callback_hash, status, expires_at, created_at, updated_at)
    VALUES (?, ?, ?, 'fixture', ?, 'fixture-private-callback-hash', 'completed', 3000, ?, ?)
  `);
  insertJob.run("job-special", "run-jobs", owner.userId, JSON.stringify(input), 1000, 1000);
  insertJob.run("job-foreign", "run-jobs", otherAdmin.userId, "null", 2000, 2000);
  insertJob.run("job-other", "run-other", owner.userId, "null", 2000, 2000);
  insertJob.run("job-member", "run-empty", member.userId, "null", 2000, 2000);
  for (let i = 0; i < 52; i++) {
    insertJob.run(`job-${String(i).padStart(2, "0")}`, "run-jobs", owner.userId, "null", 1, 1);
  }
  db.run(
    "UPDATE tool_jobs SET result_json = ?, last_sequence = 3, lease_generation = 2, updated_at = 1100 WHERE id = 'job-special'",
    [JSON.stringify(result)],
  );
  const insertEvent = db.query(`
    INSERT INTO tool_job_events (job_id, sequence, idempotency_key, kind, payload_json, created_at)
    VALUES (?, ?, ?, ?, ?, ?)
  `);
  for (const event of events.toReversed()) {
    insertEvent.run(
      "job-special",
      event.sequence,
      event.idempotencyKey,
      event.kind,
      JSON.stringify(event.payload),
      event.createdAt,
    );
  }
  insertEvent.run("job-foreign", 1, "foreign", "result", "null", 10);
  insertEvent.run("job-other", 1, "other", "result", "null", 10);
}

async function expectError(
  client: Api,
  path: string,
  status: number,
  error: string,
): Promise<void> {
  const response = await client.call("GET", path);
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-job-reads [phase:2][slice:runs] requires an admin session and limits the owned list", async () => {
  const server = await lazy.get();
  for (const path of [jobsPath, detailPath, eventsPath]) {
    await expectError(api(server), path, 401, "unauthorized");
    await expectError(api(server, member), path, 403, "forbidden");
  }
  await expectError(api(server, member), "/api/runs/run-empty/jobs/job-member", 403, "forbidden");
  const client = api(server, owner);
  const listed = await client.json<{ id: string }[]>("GET", `${jobsPath}?limit=1`);
  expect(listed.map((job) => job.id)).toEqual([
    "job-special",
    ...Array.from({ length: 49 }, (_, index) => `job-${String(51 - index).padStart(2, "0")}`),
  ]);
  expect(await client.json("GET", "/api/runs/run-empty/jobs")).toEqual([]);
  await expectError(client, "/api/runs/missing/jobs", 404, "unknown run");
  const detail = await client.json("GET", "/api/runs/run%2Djobs/jobs/job%2Dspecial");
  expect(detail).toEqual({
    id: "job-special",
    runId: "run-jobs",
    actorId: owner.userId,
    orgId: null,
    tool: "fixture",
    input,
    status: "completed",
    expiresAt: 3000,
    leaseOwner: null,
    leaseUntil: null,
    leaseGeneration: 2,
    lastSequence: 3,
    result,
    error: null,
    createdAt: 1000,
    updatedAt: 1100,
  });
  expect(detail).toEqual(listed[0]);
});

test("C2-job-reads [phase:2][slice:runs] scopes details and events to the actor and run", async () => {
  const server = await lazy.get();
  const client = api(server, owner);
  const other = api(server, otherAdmin);
  for (const suffix of ["", "/events", "/events?after=invalid"]) {
    await expectError(other, `${detailPath}${suffix}`, 404, "unknown job");
    await expectError(client, `${jobsPath}/job-foreign${suffix}`, 404, "unknown job");
    await expectError(client, `${jobsPath}/job-other${suffix}`, 404, "unknown job");
    await expectError(client, `/api/runs/missing/jobs/job-special${suffix}`, 404, "unknown job");
    await expectError(client, `${jobsPath}/missing${suffix}`, 404, "unknown job");
  }
  expect(await client.json("GET", `${jobsPath}/job-51/events`)).toEqual([]);
});

test("C2-job-reads [phase:2][slice:runs] returns ascending events after a coerced safe integer", async () => {
  const client = api(await lazy.get(), owner);
  for (const query of ["", "?after", "?after=%20", "?after=-0"]) {
    expect(await client.json("GET", `${eventsPath}${query}`)).toEqual(events);
  }
  for (const after of ["1", "1.0", "1e0", "0x1", "%2B1", "1&after=invalid"]) {
    expect(await client.json("GET", `${eventsPath}?after=${after}`)).toEqual(events.slice(1));
  }
  for (const after of ["3", "9007199254740991"]) {
    expect(await client.json("GET", `${eventsPath}?after=${after}`)).toEqual([]);
  }
  for (const after of ["-1", "1.1", "invalid", "Infinity", "9007199254740992"]) {
    await expectError(client, `${eventsPath}?after=${after}`, 400, "invalid after");
  }
});
