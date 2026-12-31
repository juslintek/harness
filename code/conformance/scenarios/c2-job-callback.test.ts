import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { api, headersFor } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const token = "htjob_seeded-callback-only";
const otherToken = "htjob_other-seeded-callback";
const runId = "run-callback";
const seedJobIds = ["waiting", "expired", "expired-lease", "other", "failed", "race", "bounded"];
const event = {
  sequence: 1,
  leaseGeneration: 3,
  idempotencyKey: "step-1",
  kind: "progress",
  payload: null,
};
const lazy = lazyBoot({ seed });
let owner: SeededSession;
afterAll(() => lazy.stop());

function seed(db: Database): void {
  owner = seedSession(db, { admin: true });
  db.run(
    "INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, ended_at) VALUES (?, 'fixture', '/tmp', 'Job callbacks', 'done', 1, 2)",
    [runId],
  );
  const insert = db.query(`
    INSERT INTO tool_jobs
      (id, run_id, actor_id, tool, input_json, callback_hash, status, expires_at,
       lease_owner, lease_until, lease_generation, created_at, updated_at)
    VALUES (?, ?, ?, 'fixture', 'null', ?, ?, ?, ?, ?, 3, 1, 1)
  `);
  const soon = Date.now() + 120_000;
  for (const id of seedJobIds) {
    const running = id === "expired-lease" || id === "failed";
    insert.run(
      id,
      runId,
      owner.userId,
      new Bun.CryptoHasher("sha256").update(id === "other" ? otherToken : token).digest("hex"),
      running ? "running" : "waiting",
      id === "expired" ? 1 : soon,
      running ? "seeded-worker" : null,
      running ? (id === "expired-lease" ? 1 : soon) : null,
    );
  }
}

async function post(
  id: string,
  raw: string | Uint8Array<ArrayBuffer> | ReadableStream<Uint8Array>,
  bearer: string | null = token,
) {
  const server = await lazy.get();
  return fetch(`${server.base}/tool-jobs/${id}/callback`, {
    method: "POST",
    body: raw,
    headers: headersFor(server, undefined, {
      "content-type": "application/json",
      authorization: bearer === null ? null : `Bearer ${bearer}`,
      origin: null,
    }),
  });
}

async function expectReply(res: Response, status: number, body: unknown): Promise<void> {
  const actual = await res.json();
  expect({ status: res.status, body: actual }).toEqual({ status, body });
}

const accepted = { accepted: true, replay: false };
const replay = { accepted: false, replay: true };
const unauthorized = { error: "unauthorized" };
const conflict = { error: "sequence conflict" };
const stale = { error: "stale job lease" };

test("C2-job-callback [phase:2][slice:runs] verifies the scoped bearer and expiry ahead of body parsing", async () => {
  const oversized = "x".repeat(64 * 1024 + 1);
  await expectReply(await post("waiting", oversized, null), 401, unauthorized);
  await expectReply(await post("other", "invalid JSON"), 401, unauthorized);
  await expectReply(await post("missing", oversized), 401, unauthorized);
  await expectReply(await post("expired", oversized), 410, { error: "callback expired" });
  await expectReply(await post("expired-lease", JSON.stringify(event)), 409, stale);
});

test("C2-job-callback [phase:2][slice:runs] bounds fixed and chunked bodies and rejects invalid fields", async () => {
  const eventJson = JSON.stringify(event);
  const exactly = eventJson.padEnd(64 * 1024);
  await expectReply(await post("bounded", `${exactly} `), 413, { error: "callback too large" });
  const chunked = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(exactly));
      controller.enqueue(new Uint8Array([0x20]));
      controller.close();
    },
  });
  await expectReply(await post("bounded", chunked), 413, { error: "callback too large" });
  for (const body of [
    { ...event, sequence: "1" },
    { ...event, sequence: 1.5 },
    { ...event, sequence: Number.MAX_SAFE_INTEGER + 1 },
    { ...event, leaseGeneration: 0 },
    { ...event, kind: 1 },
    { ...event, payload: undefined },
    { ...event, idempotencyKey: "🧪".repeat(201) },
  ]) {
    await expectReply(await post("bounded", JSON.stringify(body)), 400, { error: "invalid body" });
  }
  await expectReply(await post("bounded", exactly), 200, accepted);
});

test("C2-job-callback [phase:2][slice:runs] settles matching leases and makes idempotent terminal replays safe", async () => {
  const client = api(await lazy.get(), owner);
  const detail = `/api/runs/${runId}/jobs/waiting`;
  await expectReply(
    await post("waiting", JSON.stringify({ ...event, leaseGeneration: 2 })),
    409,
    stale,
  );
  await expectReply(
    await post("waiting", JSON.stringify({ ...event, sequence: 2 })),
    409,
    conflict,
  );
  await expectReply(await post("wait%69ng", JSON.stringify(event)), 200, accepted);
  expect(await client.json("GET", detail)).toMatchObject({ status: "queued", lastSequence: 1 });
  await expectReply(
    await post("waiting", JSON.stringify({ ...event, payload: false })),
    409,
    conflict,
  );
  const result = {
    ...event,
    sequence: 2,
    idempotencyKey: "finish",
    kind: "result",
    payload: { 2: "two", 10: "ten", nested: [null, 1, true] },
  };
  await expectReply(await post("waiting", JSON.stringify(result)), 200, accepted);
  await expectReply(
    await post(
      "waiting",
      '{"sequence":2e0,"leaseGeneration":3.0,"idempotencyKey":"finish","kind":"result","payload":{"10":"ten","2":"two","nested":[null,1.0,true]}}',
    ),
    200,
    replay,
  );
  await expectReply(await post("waiting", JSON.stringify(event)), 200, replay);
  await expectReply(
    await post("waiting", JSON.stringify({ ...event, sequence: 3, idempotencyKey: "new" })),
    409,
    {
      error: "job is terminal",
    },
  );
  expect(await client.json("GET", detail)).toMatchObject({
    status: "completed",
    lastSequence: 2,
    result: result.payload,
    leaseOwner: null,
    leaseUntil: null,
  });
  const rows = await client.json<unknown[]>("GET", `${detail}/events`);
  expect(rows).toMatchObject([
    { sequence: 1, idempotencyKey: "step-1", kind: "progress", payload: null },
    { sequence: 2, idempotencyKey: "finish", kind: "result", payload: result.payload },
  ]);
});

test("C2-job-callback [phase:2][slice:runs] serializes concurrent duplicate writes and clears failed leases", async () => {
  const raw = JSON.stringify(event);
  const replies = await Promise.all([post("race", raw), post("race", raw)]);
  for (const reply of replies) expect(reply.status).toBe(200);
  expect(await Promise.all(replies.map((reply) => reply.json()))).toEqual(
    expect.arrayContaining([accepted, replay]),
  );

  const failed = { ...event, kind: "error", payload: { message: ["failure", null, 2] } };
  await expectReply(await post("failed", JSON.stringify(failed)), 200, accepted);
  const client = api(await lazy.get(), owner);
  expect(await client.json("GET", `/api/runs/${runId}/jobs/failed`)).toMatchObject({
    status: "failed",
    lastSequence: 1,
    error: "failure,,2",
    leaseOwner: null,
    leaseUntil: null,
  });
});

test("C2-job-callback [phase:2][slice:runs] rejects malformed Unicode and bounds nesting", async () => {
  const prefix = JSON.stringify(event).slice(0, -5);
  const encode = (input: string) => new TextEncoder().encode(input);
  const request = (input: string) => encode(`${prefix}${input}}`);
  const nested = (depth: number) => `${"[".repeat(depth)}null${"]".repeat(depth)}`;
  for (const value of [
    request(String.raw`"\ud800"`),
    request(String.raw`{"\ud800":null}`),
    request(String.raw`"\ud800","payload":null`),
    new Uint8Array([...encode(`${prefix}"`), 0xff, 0x22, 0x7d]),
    request(nested(128)),
  ]) {
    await expectReply(await post("other", value, otherToken), 400, { error: "invalid body" });
  }
  await expectReply(await post("other", request(nested(127)), otherToken), 200, accepted);
});
