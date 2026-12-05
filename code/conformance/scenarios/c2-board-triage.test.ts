import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

let owner: SeededSession;
let pendingGate: { entered: () => void; promise: Promise<void> } | undefined;
const releases: (() => void)[] = [];
let failNext = false;
let captured: Record<string, unknown> | undefined;

function holdProvider(): { entered: Promise<void>; release: () => void } {
  let markEntered!: () => void;
  let release!: () => void;
  const entered = new Promise<void>((resolve) => (markEntered = resolve));
  const promise = new Promise<void>((resolve) => (release = resolve));
  pendingGate = { entered: markEntered, promise };
  releases.push(release);
  return { entered, release };
}

const provider = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  async fetch(request) {
    captured = (await request.json()) as Record<string, unknown>;
    if (pendingGate) {
      const gate = pendingGate;
      pendingGate = undefined;
      gate.entered();
      await gate.promise;
    }
    if (failNext) {
      failNext = false;
      return new Response("provider unavailable", { status: 503 });
    }
    return Response.json({
      model: "laya:test",
      answers: {
        difficulty: { type: "choice", choice: "hard", probabilities: { hard: 1 } },
        taskType: { type: "choice", choice: "feature", probabilities: { feature: 1 } },
        specialty: { type: "choice", choice: "unknown", probabilities: { unknown: 1 } },
        size: { type: "choice", choice: "s", probabilities: { s: 1 } },
      },
    });
  },
});

const lazy = lazyBoot({
  env: { OLLAYA_URL: `http://127.0.0.1:${provider.port}` },
  seed(db) {
    owner = seedSession(db, { admin: true, stepUp: true });
    db.query(
      "INSERT INTO orgs (id, slug, name, created_at) VALUES ('org_triage', 'triage', 'Triage', 1)",
    ).run();
    db.query(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('member_triage', 'org_triage', 'human', ?, 'owner', 'Owner', 'owner', 1)",
    ).run(owner.userId);
    db.query(
      "INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project_triage', 'org_triage', 'TRI', 'Triage', 1)",
    ).run();
  },
});

afterAll(async () => {
  for (const release of releases) release();
  await lazy.stop();
  provider.stop(true);
});

type Control = ReturnType<typeof api>;

async function waitForTriageCompletion(control: Control, taskId: string): Promise<void> {
  const response = await control.call("GET", `/api/tasks/${taskId}`);
  expect(response.status).toBe(200);
}

async function testSnapshot(control: Control, db: Database): Promise<void> {
  const firstGate = holdProvider();
  const creating = control.call("POST", "/api/projects/project_triage/tasks", {
    body: { title: "Initial task", description: "original description" },
  });
  await firstGate.entered;
  const created = await Promise.race([creating, Bun.sleep(2000).then(() => null)]);
  expect(created?.status).toBe(201);
  if (!created) throw new Error("task creation waited for the held Laya response");
  const createdTask = (await created.json()) as { id: string };
  expect(captured?.state).toEqual({ text: "Initial task\noriginal description" });
  const before = (await (await control.call("GET", `/api/tasks/${createdTask.id}`)).json()) as {
    editHash: string;
  };
  expect(
    (
      await control.call("PATCH", `/api/tasks/${createdTask.id}`, {
        body: { title: "Edited task", description: "edited description" },
      })
    ).status,
  ).toBe(200);
  const edited = (await (await control.call("GET", `/api/tasks/${createdTask.id}`)).json()) as {
    editHash: string;
    task: { estimateMinutes: number | null };
  };
  expect(edited.task.estimateMinutes).toBeNull();
  expect(edited.editHash).not.toBe(before.editHash);
  firstGate.release();
  await until(
    () => db.query("SELECT task_id FROM task_triage WHERE task_id = ?").get(createdTask.id),
    "triage row",
  );
  await waitForTriageCompletion(control, createdTask.id);
  await expectPriorTriage(control, db, createdTask.id, edited.editHash);
}

async function expectPriorTriage(
  control: Control,
  db: Database,
  taskId: string,
  editedHash: string,
): Promise<void> {
  const triage = db
    .query<
      {
        source: string;
        specialty: string | null;
        difficulty: string;
        size: string;
        detail: string;
      },
      [string]
    >("SELECT source, specialty, difficulty, size, detail FROM task_triage WHERE task_id = ?")
    .get(taskId);
  expect(triage).toEqual({
    source: "laya",
    specialty: null,
    difficulty: "hard",
    size: "s",
    detail: JSON.stringify({ difficulty: 1, taskType: 1, size: 1 }),
  });
  expect(
    db
      .query(
        "SELECT minutes, source, rationale FROM task_estimates WHERE task_id = ? AND kind = 'planner'",
      )
      .get(taskId),
  ).toEqual({ minutes: 60, source: "laya_prior", rationale: "size bucket prior" });
  const after = (await (await control.call("GET", `/api/tasks/${taskId}`)).json()) as {
    editHash: string;
    task: { title: string; description: string; estimateMinutes: number | null };
  };
  expect(after.task).toMatchObject({
    title: "Edited task",
    description: "edited description",
    estimateMinutes: 60,
  });
  expect(after.editHash).not.toBe(editedHash);
}

async function testFallback(control: Control, db: Database): Promise<void> {
  failNext = true;
  const failed = await control.call("POST", "/api/projects/project_triage/tasks", {
    body: { title: "Fix SQL crash", description: "provider fallback" },
  });
  expect(failed.status).toBe(201);
  const task = (await failed.json()) as { id: string };
  await until(
    () => db.query("SELECT task_id FROM task_triage WHERE task_id = ?").get(task.id),
    "fallback triage row",
  );
  await waitForTriageCompletion(control, task.id);
  expect(
    db
      .query<{ source: string; task_type: string; specialty: string | null }, [string]>(
        "SELECT source, task_type, specialty FROM task_triage WHERE task_id = ?",
      )
      .get(task.id),
  ).toEqual({ source: "fallback", task_type: "bugfix", specialty: "database" });
}

async function testEstimateGuards(control: Control, db: Database): Promise<void> {
  for (const estimateMinutes of [0, 20]) {
    const response = await control.call("POST", "/api/projects/project_triage/tasks", {
      body: { title: `Explicit estimate ${estimateMinutes}`, estimateMinutes },
    });
    expect(response.status).toBe(201);
    const task = (await response.json()) as { id: string };
    await until(
      () => db.query("SELECT task_id FROM task_triage WHERE task_id = ?").get(task.id),
      `explicit ${estimateMinutes} triage row`,
    );
    await waitForTriageCompletion(control, task.id);
    expect(
      db.query("SELECT COUNT(*) AS n FROM task_estimates WHERE task_id = ?").get(task.id),
    ).toEqual({ n: 0 });
  }
  await testPlannerWinner(control, db);
  await testPriorFailure(control, db);
}

async function testPlannerWinner(control: Control, db: Database): Promise<void> {
  const gate = holdProvider();
  const response = await control.call("POST", "/api/projects/project_triage/tasks", {
    body: { title: "Planner wins" },
  });
  expect(response.status).toBe(201);
  const task = (await response.json()) as { id: string };
  await gate.entered;
  db.query(
    "INSERT INTO task_estimates (id, task_id, kind, minutes, source, by_member, rationale, created_at) VALUES (?, ?, 'planner', 180, 'human', 'member_triage', 'planner edit', 1)",
  ).run(crypto.randomUUID(), task.id);
  db.query("UPDATE tasks SET estimate_minutes = 180 WHERE id = ?").run(task.id);
  gate.release();
  await until(
    () => db.query("SELECT task_id FROM task_triage WHERE task_id = ?").get(task.id),
    "planner triage row",
  );
  await waitForTriageCompletion(control, task.id);
  expect(
    db.query("SELECT COUNT(*) AS n FROM task_estimates WHERE task_id = ?").get(task.id),
  ).toEqual({ n: 1 });
  expect(db.query("SELECT estimate_minutes FROM tasks WHERE id = ?").get(task.id)).toEqual({
    estimate_minutes: 180,
  });
}

async function testPriorFailure(control: Control, db: Database): Promise<void> {
  db.query(
    "CREATE TRIGGER reject_laya_prior BEFORE INSERT ON task_estimates WHEN NEW.source = 'laya_prior' BEGIN SELECT RAISE(ABORT, 'reject prior'); END",
  ).run();
  const response = await control.call("POST", "/api/projects/project_triage/tasks", {
    body: { title: "Triage survives prior failure" },
  });
  expect(response.status).toBe(201);
  const task = (await response.json()) as { id: string };
  await until(
    () => db.query("SELECT task_id FROM task_triage WHERE task_id = ?").get(task.id),
    "triage row after prior failure",
  );
  await waitForTriageCompletion(control, task.id);
  expect(db.query("SELECT estimate_minutes FROM tasks WHERE id = ?").get(task.id)).toEqual({
    estimate_minutes: null,
  });
  expect(
    db.query("SELECT COUNT(*) AS n FROM task_estimates WHERE task_id = ?").get(task.id),
  ).toEqual({ n: 0 });
  db.query("DROP TRIGGER reject_laya_prior").run();
}

test("C2-board-triage: create queues a snapshot and prior estimates [phase:2] [slice:board-triage]", async () => {
  const server = await lazy.get();
  const control = api(server, owner);
  const db = new Database(`${server.home}/harness.db`);
  try {
    await testSnapshot(control, db);
    await testFallback(control, db);
    await testEstimateGuards(control, db);
  } finally {
    db.close();
  }
});
