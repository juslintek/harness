import type { Database } from "bun:sqlite";
import { afterEach, beforeEach, expect, test } from "bun:test";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { createApp } from "../../http";
import { createUser } from "../auth/api";
import { claimToolJob, createDurableToolJob, yieldToolJob } from "./jobs";

const PORT = 4100;
const ORIGIN = `http://localhost:${PORT}`;
let db: Database;
let app: ReturnType<typeof createApp>;

beforeEach(() => {
  db = openDb(":memory:");
  migrate(db, migrations);
  app = createApp({
    db,
    home: "/unused",
    port: PORT,
    rp: { id: "localhost", name: "Harness", origin: ORIGIN },
    instanceId: "abc",
    version: "1.2.3",
  });
});

afterEach(() => db.close());

function toolJobCallbackFixture() {
  const actorId = createUser(db, {
    email: "job@example.test",
    name: "Job owner",
    instanceAdmin: true,
  });
  const runId = Bun.randomUUIDv7();
  db.query(
    "INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES (?, 'claude', '/tmp', 'build', 'running', ?)",
  ).run(runId, Date.now());
  const created = createDurableToolJob(db, {
    id: Bun.randomUUIDv7(),
    runId,
    actorId,
    orgId: null,
    tool: "build",
    input: { command: "bun test" },
  });
  const claim = claimToolJob(db, created.job.id, "worker-1", 30_000);
  if (!claim || !yieldToolJob(db, created.job.id, "worker-1", claim.leaseGeneration)) {
    throw new Error("could not prepare callback fixture");
  }
  return {
    ...created,
    body: {
      sequence: 1,
      leaseGeneration: claim.leaseGeneration,
      idempotencyKey: "result-1",
      kind: "result",
      payload: { exitCode: 0 },
    },
  };
}

const post = (body: unknown): RequestInit => ({ method: "POST", body: JSON.stringify(body) });
const JSON_HEADER = { "content-type": "application/json" };

const send = (
  path: string,
  init: RequestInit = {},
  headers: Record<string, string> = {},
): Response | Promise<Response> =>
  app.request(path, { ...init, headers: { host: `localhost:${PORT}`, ...headers } });

test("tool job callbacks authenticate with a capability outside API session auth", async () => {
  const { job, callbackToken, body } = toolJobCallbackFixture();
  const path = `/tool-jobs/${job.id}/callback`;
  expect((await send(path, post(body), JSON_HEADER)).status).toBe(401);
  expect(
    (
      await send(`/tool-jobs/${Bun.randomUUIDv7()}/callback`, post(body), {
        ...JSON_HEADER,
        authorization: `Bearer ${callbackToken}`,
      })
    ).status,
  ).toBe(401);
  expect(
    (
      await send(path, post(body), {
        ...JSON_HEADER,
        authorization: "Bearer htjob_wrong",
      })
    ).status,
  ).toBe(401);
  expect(
    (
      await send(path, post(body), {
        ...JSON_HEADER,
        host: "evil.example",
        authorization: `Bearer ${callbackToken}`,
      })
    ).status,
  ).toBe(403);
});

test("tool job callbacks reject invalid capabilities before reading the body", async () => {
  const { job } = toolJobCallbackFixture();
  for (const authorization of [undefined, "Bearer htjob_wrong"]) {
    let pulls = 0;
    const body = new ReadableStream<Uint8Array>(
      {
        pull(controller) {
          pulls++;
          controller.enqueue(new Uint8Array([0x78]));
          controller.close();
        },
      },
      { highWaterMark: 0 },
    );
    const headers = new Headers({
      host: `localhost:${PORT}`,
      "content-type": "application/json",
    });
    if (authorization) headers.set("authorization", authorization);
    const request = new Request(`${ORIGIN}/tool-jobs/${job.id}/callback`, {
      method: "POST",
      headers,
      body,
    });
    expect(pulls).toBe(0);
    expect((await app.request(request)).status).toBe(401);
    expect(pulls).toBe(0);
  }
});

test("tool job callbacks replay safely without opening API paths", async () => {
  const { job, callbackToken, body } = toolJobCallbackFixture();
  const path = `/tool-jobs/${job.id}/callback`;
  const headers = { ...JSON_HEADER, authorization: `Bearer ${callbackToken}` };
  const accepted = await send(path, post(body), headers);
  expect(accepted.status).toBe(200);
  expect(await accepted.json()).toEqual({ accepted: true, replay: false });
  const replay = await send(path, post(body), headers);
  expect(replay.status).toBe(200);
  expect(await replay.json()).toEqual({ accepted: false, replay: true });
  expect((await send(`/api/tool-jobs/${job.id}/callback`, post(body), headers)).status).toBe(403);
});

test("tool job callback body is bounded before parsing", async () => {
  const { job, callbackToken } = toolJobCallbackFixture();
  const res = await send(
    `/tool-jobs/${job.id}/callback`,
    { method: "POST", body: "x".repeat(64 * 1024 + 1) },
    { authorization: `Bearer ${callbackToken}` },
  );
  expect(res.status).toBe(413);
});

test("tool job callback body cap rejects chunked input without Content-Length", async () => {
  const { job, callbackToken } = toolJobCallbackFixture();
  let emitted = 0;
  const body = new ReadableStream<Uint8Array>({
    pull(controller) {
      controller.enqueue(emitted < 8 ? new Uint8Array(8 * 1024) : new Uint8Array([0x78]));
      emitted++;
      if (emitted === 9) controller.close();
    },
  });
  const request = new Request(`${ORIGIN}/tool-jobs/${job.id}/callback`, {
    method: "POST",
    headers: {
      host: `localhost:${PORT}`,
      authorization: `Bearer ${callbackToken}`,
      "content-type": "application/json",
    },
    body,
  });
  expect(request.headers.has("content-length")).toBe(false);
  expect((await app.request(request)).status).toBe(413);
  expect(emitted).toBe(9);
});
