import { afterAll, expect, test } from "bun:test";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { createApp } from "../../http";
import { fakeCliSpec } from "../../test-support/agents-kit";
import { sessionHeaders } from "../../test-support/app-kit";
import { getRun, waitForRun } from "./api";
import { addAccount, cleanup, fixture } from "./manager-kit";

afterAll(cleanup);

async function startedAdminRun() {
  const f = fixture();
  const port = 4200;
  const origin = `http://localhost:${port}`;
  const app = createApp({
    db: f.db,
    home: f.home,
    port,
    rp: { id: "localhost", name: "Harness", origin },
    instanceId: "i",
    version: "1",
    runDeps: {
      home: f.home,
      port,
      resolveSpec: (id) => (id === "claude" ? fakeCliSpec("claude") : null),
      lane: async () => ({
        stopReason: "end_turn",
        text: "",
        usage: [],
        error: null,
        sessionId: null,
      }),
    },
  });
  const { headers, userId } = await sessionHeaders(f.db, { admin: true, stepUp: true, origin });
  const run = await app.request("/api/runs", {
    method: "POST",
    headers,
    body: JSON.stringify({ agentId: "claude", repo: f.repo, prompt: "start" }),
  });
  if (!run.ok) throw new Error("could not start fixture run");
  const { id: runId } = (await run.json()) as { id: string };
  await waitForRun(runId);
  return { f, app, headers, userId, runId, origin };
}

test("POST /api/runs accepts accountId and returns 404/409 for unknown or unavailable account", async () => {
  const f = fixture();
  const acctHome = join(f.home, "accounts", "b");
  mkdirSync(acctHome, { recursive: true });
  const active = addAccount(f.db, "claude", acctHome, "active");
  const disabled = addAccount(f.db, "claude", acctHome, "disabled");
  const codexAcct = addAccount(f.db, "codex", acctHome, "active");

  const port = 4199;
  const origin = `http://localhost:${port}`;
  const app = createApp({
    db: f.db,
    home: f.home,
    port,
    rp: { id: "localhost", name: "Harness", origin },
    instanceId: "i",
    version: "1",
    runDeps: {
      home: f.home,
      port,
      resolveSpec: (id) => (id === "claude" ? fakeCliSpec("claude") : null),
      lane: async () => ({
        stopReason: "end_turn",
        text: "",
        usage: [],
        error: null,
        sessionId: null,
      }),
    },
  });
  const { headers } = await sessionHeaders(f.db, { admin: true, stepUp: true, origin });
  const post = (body: object) =>
    app.request("/api/runs", { method: "POST", headers, body: JSON.stringify(body) });

  const base = { agentId: "claude", repo: f.repo, prompt: "go" };

  const ok = await post({ ...base, accountId: active });
  expect(ok.status).toBe(201);
  const { id } = (await ok.json()) as { id: string };
  await waitForRun(id);
  expect(getRun(f.db, id)?.accountId).toBe(active);

  const unknown = await post({ ...base, accountId: "does-not-exist" });
  expect(unknown.status).toBe(404);
  expect(await unknown.json()).toEqual({ error: "account unavailable: unknown" });

  const off = await post({ ...base, accountId: disabled });
  expect(off.status).toBe(409);
  expect(await off.json()).toEqual({ error: "account unavailable: disabled" });

  const wrongRuntime = await post({ ...base, accountId: codexAcct });
  expect(wrongRuntime.status).toBe(409);
  expect(await wrongRuntime.json()).toEqual({
    error: "account unavailable: belongs to another runtime",
  });
});

test("runs expose queued tool jobs only to their step-up instance admin creator", async () => {
  const { f, app, headers, userId, runId, origin } = await startedAdminRun();

  const create = await app.request(`/api/runs/${runId}/jobs`, {
    method: "POST",
    headers,
    body: JSON.stringify({ tool: "build", input: { command: "bun test" } }),
  });
  expect(create.status).toBe(201);
  const created = (await create.json()) as {
    job: { id: string; actorId: string; runId: string; status: string };
    callbackToken: string;
  };
  expect(created.job).toMatchObject({ actorId: userId, runId, status: "queued" });
  expect(created.callbackToken).toStartWith("htjob_");
  const hash = f.db
    .query<{ callback_hash: string }, [string]>("SELECT callback_hash FROM tool_jobs WHERE id = ?")
    .get(created.job.id)?.callback_hash;
  expect(hash).not.toContain(created.callbackToken);

  const listed = await app.request(`/api/runs/${runId}/jobs`, { headers });
  expect(listed.status).toBe(200);
  expect(await listed.json()).toMatchObject([{ id: created.job.id, actorId: userId }]);
  const details = await app.request(`/api/runs/${runId}/jobs/${created.job.id}`, { headers });
  expect(details.status).toBe(200);
  expect(await details.json()).toMatchObject({ id: created.job.id, runId });

  const { headers: otherAdmin } = await sessionHeaders(f.db, { admin: true, stepUp: true, origin });
  const hidden = await app.request(`/api/runs/${runId}/jobs/${created.job.id}`, {
    headers: otherAdmin,
  });
  expect(hidden.status).toBe(404);

  const { headers: noStepUp } = await sessionHeaders(f.db, { admin: true, origin });
  const denied = await app.request(`/api/runs/${runId}/jobs`, {
    method: "POST",
    headers: noStepUp,
    body: JSON.stringify({ tool: "build", input: {} }),
  });
  expect(denied.status).toBe(403);
});

test("tool job creation caps chunked input after authorization", async () => {
  const { app, f, runId, origin } = await startedAdminRun();
  const oversizedBody = () => {
    let emitted = 0;
    const body = new ReadableStream<Uint8Array>({
      pull(controller) {
        controller.enqueue(emitted < 8 ? new Uint8Array(8 * 1024) : new Uint8Array([0x78]));
        emitted++;
        if (emitted === 9) controller.close();
      },
    });
    return { body, emitted: () => emitted };
  };

  const { headers } = await sessionHeaders(f.db, { admin: true, stepUp: true, origin });
  const acceptedBody = oversizedBody();
  const request = new Request(`${origin}/api/runs/${runId}/jobs`, {
    method: "POST",
    headers: { ...headers, "content-type": "application/json" },
    body: acceptedBody.body,
  });
  expect(request.headers.has("content-length")).toBe(false);
  expect((await app.request(request)).status).toBe(413);
  expect(acceptedBody.emitted()).toBe(9);
});
