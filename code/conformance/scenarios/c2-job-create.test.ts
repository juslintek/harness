import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { api, type Endpoint, headersFor } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const path = "/api/runs/run-create/jobs";
const unknown = "/api/runs/missing/jobs";
const day = 24 * 60 * 60 * 1000;
const cap = 64 * 1024;
const request = { tool: "fixture", input: null };

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('create-org', 'create-org', 'Fixture', 1);
    INSERT INTO runs (id, org_id, agent_id, repo, prompt, state, created_at, ended_at) VALUES
      ('run-create', 'create-org', 'fake', '/tmp', 'Job creation', 'done', 1, 2),
      ('run-local', NULL, 'fake', '/tmp', 'Local job creation', 'done', 1, 2);
  `);
  return {
    owner: seedSession(db, { admin: true, stepUp: true }),
    otherAdmin: seedSession(db, { admin: true, stepUp: true }),
    noStepUp: seedSession(db, { admin: true }),
    member: seedSession(db, { stepUp: true }),
  };
}

let sessions!: ReturnType<typeof seed>;
const lazy = lazyBoot({
  seed: (db) => {
    sessions = seed(db);
  },
});
afterAll(() => lazy.stop());

function rawPost(server: Endpoint, session: SeededSession, route: string, body: string) {
  return fetch(`${server.base}${route}`, {
    method: "POST",
    headers: headersFor(server, session, { "content-type": "application/json" }),
    body,
  });
}

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-job-create [phase:2][slice:runs] requires a same-origin instance admin with fresh step-up", async () => {
  const server = await lazy.get();
  const post = (session?: SeededSession) =>
    api(server, session).call("POST", path, { body: request });
  await expectError(await post(), 401, "unauthorized");
  await expectError(await post(sessions.member), 403, "forbidden");
  await expectError(await post(sessions.noStepUp), 403, "step_up_required");
  for (const origin of [null, "https://wrong.example.test"]) {
    const response = await api(server, sessions.owner).call("POST", path, {
      body: request,
      headers: { origin },
    });
    await expectError(response, 403, "forbidden origin");
  }
});

test("C2-job-create [phase:2][slice:runs] validates JSON size and run existence before shape", async () => {
  const server = await lazy.get();
  const owner = api(server, sessions.owner);
  await expectError(await owner.call("POST", path), 400, "invalid body");
  for (const body of [
    null,
    [],
    {},
    { tool: "fixture" },
    { tool: 4, input: {} },
    { ...request, tool: "" },
    { ...request, tool: "🧪".repeat(129) },
  ]) {
    const response = await owner.call("POST", path, { body });
    await expectError(response, 400, "invalid body");
  }
  await expectError(await rawPost(server, sessions.owner, unknown, "{"), 400, "invalid body");
  await expectError(await owner.call("POST", unknown, { body: {} }), 404, "unknown run");
  await expectError(await owner.call("POST", unknown, { body: request }), 404, "unknown run");
  const oversized = " ".repeat(cap + 1);
  await expectError(
    await rawPost(server, sessions.owner, unknown, oversized),
    413,
    "job input too large",
  );
  expect(await owner.json("GET", path)).toEqual([]);
});

type Created = {
  job: {
    id: string;
    runId: string;
    createdAt: number;
    expiresAt: number;
    orgId: string | null;
    input: unknown;
  };
  callbackToken: string;
};

function expectPersisted(db: Database, created: Created, expectedInput: unknown): void {
  const hash = new Bun.CryptoHasher("sha256").update(created.callbackToken).digest("hex");
  expect(db.query("SELECT * FROM tool_jobs WHERE id = ?").get(created.job.id)).toEqual({
    id: created.job.id,
    run_id: "run-create",
    actor_id: sessions.owner.userId,
    org_id: "create-org",
    tool: "🧪".repeat(128),
    input_json: JSON.stringify(expectedInput),
    callback_hash: hash,
    status: "queued",
    expires_at: created.job.expiresAt,
    lease_owner: null,
    lease_until: null,
    lease_generation: 0,
    last_sequence: 0,
    result_json: null,
    error: null,
    created_at: created.job.createdAt,
    updated_at: created.job.createdAt,
  });
  expect(db.query("SELECT * FROM tool_job_events WHERE job_id = ?").all(created.job.id)).toEqual(
    [],
  );
}

test("C2-job-create [phase:2][slice:runs] saves scoped metadata and reveals the bearer only at creation", async () => {
  const server = await lazy.get();
  const owner = api(server, sessions.owner);
  const tool = "🧪".repeat(128);
  const input = { "2": "two", "10": "ten", nested: [true, null, 0, 0.0000001] };
  const raw = `{"tool":"ignored","tool":"${tool}","input":{"10":"ten","2":"two","nested":[true,null,-0,1e-7]},"actorId":"ignored","orgId":"ignored"}`;
  const started = Date.now();
  const response = await rawPost(server, sessions.owner, "/api/runs/run%2Dcreate/jobs", raw);
  expect(response.status).toBe(201);
  const created = (await response.json()) as Created;
  const { job, callbackToken } = created;
  expect(callbackToken).toMatch(/^htjob_[A-Za-z0-9_-]{43}$/);
  expect(job.id).toMatch(/^[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/);
  expect(job.createdAt).toBeGreaterThanOrEqual(started);
  expect(job.createdAt).toBeLessThanOrEqual(Date.now());
  expect<unknown>(job).toEqual({
    id: job.id,
    runId: "run-create",
    actorId: sessions.owner.userId,
    orgId: "create-org",
    tool,
    input,
    status: "queued",
    expiresAt: job.createdAt + day,
    leaseOwner: null,
    leaseUntil: null,
    leaseGeneration: 0,
    lastSequence: 0,
    result: null,
    error: null,
    createdAt: job.createdAt,
    updatedAt: job.createdAt,
  });

  using db = new Database(join(server.home, "harness.db"), { readonly: true });
  expectPersisted(db, created, input);
  const detail = `${path}/${job.id}`;
  expect(await owner.json("GET", path)).toEqual([job]);
  expect(await owner.json("GET", detail)).toEqual(job);
  expect(await owner.json("GET", `${detail}/events`)).toEqual([]);
  const other = api(server, sessions.otherAdmin);
  expect(await other.json("GET", path)).toEqual([]);
  await expectError(await other.call("GET", detail), 404, "unknown job");
});

test("C2-job-create [phase:2][slice:runs] accepts a null input and an exact-size request", async () => {
  const server = await lazy.get();
  const raw = JSON.stringify(request).padEnd(cap, " ");
  const response = await rawPost(server, sessions.owner, "/api/runs/run-local/jobs", raw);
  expect(response.status).toBe(201);
  const created = (await response.json()) as Created;
  expect(created.job).toMatchObject({ runId: "run-local", orgId: null, input: null });
});
