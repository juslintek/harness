import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { WakeupView } from "../../src/shared/heartbeat";
import { type Api, api, headersFor } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

function seed(db: Database, sessions: Record<string, SeededSession>): void {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('shared', 'shared', 'Shared', 1),
      ('private', 'private', 'Private', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, paused, created_at)
    VALUES ('worker', 'home', 'agent', 'codex', 'worker', 'Worker', 'member', 0, 1),
      ('paused', 'home', 'agent', 'codex', 'paused', 'Paused', 'member', 1, 1),
      ('viewer', 'home', 'agent', 'codex', 'viewer', 'Viewer', 'viewer', 0, 1),
      ('capped', 'home', 'agent', 'codex', 'capped', 'Capped', 'member', 0, 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('own-project', 'home', 'HW', 'Home work', 1),
      ('read-project', 'shared', 'SH', 'Shared read', 1),
      ('hidden-project', 'private', 'PR', 'Private work', 1);
    INSERT INTO tasks
       (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at)
    VALUES ('own-task', 'home', 'own-project', 7, 'Own Task', '', 'todo', 1, 'worker', 1, 1),
      ('read-task', 'shared', 'read-project', 8, 'Read Task', '', 'todo', 1, 'worker', 1, 1),
      ('hidden-task', 'private', 'hidden-project', 9, 'Hidden Task', '', 'todo', 1, 'worker', 1, 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
    VALUES ('read-grant', 'read-project', 'home', 'read', 'worker', 1);
    INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
    VALUES ('cap', 'agent', 'capped', 'heartbeat.maxRunsPerHour', '1', 'worker', 1);
  `);
  db.run(
    "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('old', 'capped', 'run_now', 'done', 'past', 1, ?)",
    [Date.now()],
  );
  for (const [member, org, role, stepUp] of [
    ["operator", "home", "admin", true],
    ["stale", "home", "admin", false],
    ["member", "home", "member", true],
    ["outsider", "shared", "owner", true],
  ] as const) {
    const session = seedSession(db, { admin: true, stepUp });
    sessions[member] = session;
    db.run(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
      [member, org, session.userId, member, member, role],
    );
  }
}

async function expectWakeError(
  client: Api,
  target: string,
  status: number,
  error: string,
  body: unknown = {},
): Promise<void> {
  const response = await client.call("POST", `/api/members/${target}/wake`, { body });
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-manual-wake: step-up and project gates precede durable enqueue [phase:2] [slice:heartbeat]", async () => {
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({ seed: (db) => seed(db, sessions) });
  const admin = api(server, sessions.operator);
  try {
    await admin.json("POST", "/api/halt", { body: { halted: true } });
    await expectWakeError(api(server), "worker", 401, "unauthorized");
    await expectWakeError(api(server, sessions.outsider), "worker", 404, "not_found");
    await expectWakeError(api(server, sessions.member), "worker", 403, "forbidden");
    await expectWakeError(api(server, sessions.stale), "worker", 403, "step_up_required", null);
    await expectWakeError(admin, "worker", 400, "invalid body", { taskId: null });
    const malformed = await fetch(`${server.base}/api/members/worker/wake`, {
      method: "POST",
      headers: headersFor(server, sessions.operator, { "content-type": "application/json" }),
      body: '{"taskId":',
    });
    expect(malformed.status).toBe(400);
    expect(await malformed.json()).toEqual({ error: "invalid body" });
    await expectWakeError(admin, "worker", 400, "invalid task", { taskId: "hidden-task" });
    await expectWakeError(admin, "worker", 403, "forbidden", { taskId: "read-task" });
    await expectWakeError(admin, "operator", 400, "not an agent member");
    await expectWakeError(admin, "paused", 400, "member is paused");
    await expectWakeError(admin, "viewer", 409, "viewer");
    await expectWakeError(admin, "capped", 429, "wake_cap");

    const response = await admin.call("POST", "/api/members/%77orker/wake", {
      body: { taskId: "own-task", ignored: true },
    });
    expect(response.status).toBe(202);
    const { id } = (await response.json()) as { id: string };
    expect(id).toHaveLength(36);
    const bodyless = await admin.call("POST", "/api/members/worker/wake");
    expect(bodyless.status).toBe(202);
    const { id: withoutTask } = (await bodyless.json()) as { id: string };
    const wakes = await admin.json<WakeupView[]>("GET", "/api/orgs/home/wakeups");
    expect(wakes.map((wake) => wake.id).sort()).toEqual([id, "old", withoutTask].sort());
    expect(wakes.find((wake) => wake.id === withoutTask)).toMatchObject({
      memberId: "worker",
      reason: "run_now",
      taskId: null,
      status: "pending",
    });
    expect(wakes.find((wake) => wake.id === id)).toMatchObject({
      memberId: "worker",
      reason: "run_now",
      taskId: "own-task",
      taskNumber: 7,
      causedBy: `user:${sessions.operator?.userId}`,
      status: "pending",
      runId: null,
    });
  } finally {
    await server.stop();
  }
});
