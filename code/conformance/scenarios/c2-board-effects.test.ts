import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

let owner: SeededSession;
let viewer: SeededSession;
let writer: SeededSession;
let secondOwner: SeededSession;
let faultOwner: SeededSession;
let clockOwner: SeededSession;

function seedEffects(db: Database): [SeededSession, SeededSession, SeededSession] {
  const createdOwner = seedSession(db, { admin: true, stepUp: true });
  const createdViewer = seedSession(db);
  const createdWriter = seedSession(db);
  db.query(
    "INSERT INTO orgs (id, slug, name, created_at) VALUES ('org_effects', 'effects', 'Effects', 1)",
  ).run();
  db.query(
    "INSERT INTO orgs (id, slug, name, created_at) VALUES ('org_foreign', 'foreign', 'Foreign', 1)",
  ).run();
  db.query(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('human_owner', 'org_effects', 'human', ?, 'owner', 'Owner', 'owner', 1), ('human_viewer', 'org_effects', 'human', ?, 'viewer', 'Viewer', 'viewer', 2), ('human_writer', 'org_effects', 'human', ?, 'writer', 'Writer', 'member', 3)",
  ).run(createdOwner.userId, createdViewer.userId, createdWriter.userId);
  db.query(
    "INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES ('agent_a', 'org_effects', 'agent', 'fixture-a', 'agent-a', 'Agent A', 'member', 1), ('agent_b', 'org_effects', 'agent', 'fixture-b', 'agent-b', 'Agent B', 'member', 1), ('agent_c', 'org_effects', 'agent', 'fixture-c', 'agent-c', 'Agent C', 'member', 1)",
  ).run();
  db.query(
    "INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, paused, created_at) VALUES ('agent_paused', 'org_effects', 'agent', 'fixture-paused', 'paused', 'Paused', 'member', 1, 1), ('agent_viewer', 'org_effects', 'agent', 'fixture-viewer', 'viewer-agent', 'Viewer', 'viewer', 0, 1), ('agent_foreign', 'org_foreign', 'agent', 'fixture-foreign', 'foreign-agent', 'Foreign', 'member', 0, 1)",
  ).run();
  db.query(
    "INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project_effects', 'org_effects', 'FX', 'Effects', 1)",
  ).run();
  db.query(
    "INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES ('foreign-write', 'project_effects', 'org_foreign', 'write', 'human_owner', 1)",
  ).run();
  db.query(
    "INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, assignee_id, holder_id, created_by, created_at, updated_at) VALUES ('task_effects', 'org_effects', 'project_effects', 1, 'Effects', '', 'todo', 1, 'agent_a', 'agent_b', 'human_owner', 1, 1), ('task_same', 'org_effects', 'project_effects', 2, 'Same target', '', 'todo', 2, 'agent_a', 'agent_a', 'human_owner', 1, 1), ('task_foreign', 'org_effects', 'project_effects', 3, 'Foreign target', '', 'todo', 3, NULL, 'agent_foreign', 'human_owner', 1, 1)",
  ).run();
  db.query(
    "INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES ('agent-cap', 'agent', 'agent_c', 'heartbeat.maxRunsPerHour', '1', 'human_owner', 1)",
  ).run();
  const seedNow = Date.now();
  db.query(
    "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('prior-run', 'agent_c', 'assignment', 'done', 'run-prior', 1, ?), ('prior-run-duplicate', 'agent_c', 'assignment', 'failed', 'run-prior', 1, ?), ('prior-run-old', 'agent_c', 'assignment', 'started', 'run-old', 1, ?), ('prior-run-new', 'agent_c', 'assignment', 'failed', 'run-new', 1, ?)",
  ).run(seedNow, seedNow - 100, seedNow - 3_600_001, seedNow - 100);
  return [createdOwner, createdViewer, createdWriter];
}

const lazy = lazyBoot({
  seed(db) {
    [owner, viewer, writer] = seedEffects(db);
  },
});
const second = lazyBoot({
  seed(db) {
    [secondOwner] = seedEffects(db);
  },
});
const fault = lazyBoot({
  seed(db) {
    [faultOwner] = seedEffects(db);
  },
});
const clock = lazyBoot({
  seed(db) {
    [clockOwner] = seedEffects(db);
  },
});

afterAll(async () => {
  await Promise.all([lazy.stop(), second.stop(), fault.stop(), clock.stop()]);
});

function countRows(db: Database, sql: string): number {
  return db.query<{ n: number }, []>(sql).get()?.n ?? 0;
}

async function postComment(control: ReturnType<typeof api>, body: string): Promise<void> {
  expect(
    (await control.call("POST", "/api/tasks/task_effects/comments", { body: { body } })).status,
  ).toBe(201);
}

async function applyBoardChanges(
  control: ReturnType<typeof api>,
  viewerApi: ReturnType<typeof api>,
): Promise<string> {
  expect(
    (
      await control.call("POST", "/api/tasks/task_effects/comments", {
        body: { body: "  hello 🧪  " },
      })
    ).status,
  ).toBe(201);
  expect(
    (await control.call("PATCH", "/api/tasks/task_effects", { body: { assigneeId: "agent_b" } }))
      .status,
  ).toBe(200);
  expect(
    (await control.call("PATCH", "/api/tasks/task_effects", { body: { title: "Renamed" } })).status,
  ).toBe(200);
  expect(
    (await control.call("PATCH", "/api/tasks/task_effects", { body: { assigneeId: "agent_b" } }))
      .status,
  ).toBe(200);
  expect(
    (await viewerApi.call("PATCH", "/api/tasks/task_effects", { body: { title: "Denied" } }))
      .status,
  ).toBe(403);
  expect(
    (
      await control.call("PATCH", "/api/tasks/task_effects", {
        body: { baseHash: "0".repeat(64), title: "Stale" },
      })
    ).status,
  ).toBe(409);
  expect(
    (await control.call("PATCH", "/api/tasks/unknown", { body: { title: "Missing" } })).status,
  ).toBe(404);
  expect(
    (
      await control.call("POST", "/api/tasks/task_effects/comments", {
        body: { body: `${"x".repeat(499)}🧪tail` },
      })
    ).status,
  ).toBe(201);
  expect(
    (
      await control.call("POST", "/api/tasks/task_effects/comments", {
        body: { body: "\u0000  " },
      })
    ).status,
  ).toBe(201);
  expect(
    (await control.call("POST", "/api/tasks/task_same/comments", { body: { body: "same" } }))
      .status,
  ).toBe(201);
  const created = await control.call("POST", "/api/projects/project_effects/tasks", {
    body: { title: "Create assignment", assigneeId: "agent_a" },
  });
  expect(created.status).toBe(201);
  return ((await created.json()) as { id: string }).id;
}

async function applyRecipientCases(
  control: ReturnType<typeof api>,
  writerApi: ReturnType<typeof api>,
  server: Awaited<ReturnType<typeof lazy.get>>,
) {
  const capped = await control.call("POST", "/api/projects/project_effects/tasks", {
    body: { title: "Over cap", assigneeId: "agent_c" },
  });
  expect(capped.status).toBe(201);
  const cappedId = ((await capped.json()) as { id: string }).id;
  expect(
    (
      await control.call("POST", `/api/tasks/${cappedId}/comments`, {
        body: { body: "also capped" },
      })
    ).status,
  ).toBe(201);
  const human = await control.call("POST", "/api/projects/project_effects/tasks", {
    body: { title: "Human target", assigneeId: "human_writer" },
  });
  expect(human.status).toBe(201);
  const paused = await control.call("POST", "/api/projects/project_effects/tasks", {
    body: { title: "Paused target", assigneeId: "agent_paused" },
  });
  expect(paused.status).toBe(201);
  expect(
    (
      await control.call("POST", "/api/projects/project_effects/tasks", {
        body: { title: "Viewer target", assigneeId: "agent_viewer" },
      })
    ).status,
  ).toBe(400);
  const db = new Database(`${server.home}/harness.db`);
  try {
    db.query("DELETE FROM grants WHERE id = 'foreign-write'").run();
  } finally {
    db.close();
  }
  expect(
    (
      await control.call("POST", "/api/tasks/task_foreign/comments", {
        body: { body: "revoked individual grant" },
      })
    ).status,
  ).toBe(201);
  expect(
    (
      await writerApi.call("POST", "/api/tasks/task_effects/comments", {
        body: { body: "allowed writer" },
      })
    ).status,
  ).toBe(201);
  return {
    humanTaskId: ((await human.json()) as { id: string }).id,
    pausedTaskId: ((await paused.json()) as { id: string }).id,
  };
}

function readBoardWakes(db: Database, createdTaskId: string) {
  return db
    .query<
      {
        member_id: string;
        reason: string;
        task_id: string;
        caused_by: string;
        detail: string | null;
        status: string;
      },
      [string]
    >(
      "SELECT member_id, reason, task_id, caused_by, detail, status FROM wakeups WHERE task_id IN ('task_effects', 'task_same', 'task_foreign', ?) ORDER BY created_at, id",
    )
    .all(createdTaskId)
    .map(({ member_id, reason, task_id, caused_by, detail, status }) => [
      member_id,
      reason,
      task_id,
      caused_by,
      detail,
      status,
    ]);
}

const boardWake = (
  member: string,
  reason: string,
  task: string,
  causedBy: string,
  excerpt: string | null,
) => [
  member,
  reason,
  task,
  causedBy,
  excerpt === null ? null : JSON.stringify({ excerpt }),
  "pending",
];

function expectedBoardWakes(createdTaskId: string) {
  return [
    boardWake("agent_a", "comment", "task_effects", "human_owner", "  hello 🧪  "),
    boardWake("agent_b", "comment", "task_effects", "human_owner", "  hello 🧪  "),
    boardWake("agent_b", "assignment", "task_effects", "human_owner", null),
    boardWake("agent_b", "comment", "task_effects", "human_owner", `${"x".repeat(499)}\ud83e`),
    boardWake("agent_b", "comment", "task_effects", "human_owner", "\u0000  "),
    boardWake("agent_a", "comment", "task_same", "human_owner", "same"),
    boardWake("agent_a", "assignment", createdTaskId, "human_owner", null),
    boardWake("agent_b", "comment", "task_effects", "human_writer", "allowed writer"),
  ];
}

function expectRecipients(db: Database, humanTaskId: string, pausedTaskId: string) {
  for (const id of [humanTaskId, pausedTaskId]) {
    expect(
      db
        .query<{ n: number }, [string]>("SELECT COUNT(*) AS n FROM wakeups WHERE task_id = ?")
        .get(id)?.n,
    ).toBe(0);
  }
  expect(
    db
      .query<{ n: number }, []>(
        "SELECT COUNT(*) AS n FROM wakeups WHERE member_id = 'agent_foreign'",
      )
      .get()?.n,
  ).toBe(0);
}

function expectCapEffects(db: Database) {
  expect(
    db
      .query<
        {
          status: string;
          detail: string | null;
          started_at: number | null;
          ended_at: number | null;
        },
        []
      >(
        "SELECT status, detail, started_at, ended_at FROM wakeups WHERE member_id = 'agent_c' AND task_id IS NOT NULL ORDER BY created_at, id",
      )
      .all()
      .map(({ status, detail, started_at, ended_at }) => [status, detail, started_at, ended_at]),
  ).toEqual([
    ["skipped", JSON.stringify({ cap: "hourly" }), null, null],
    ["skipped", JSON.stringify({ excerpt: "also capped", cap: "hourly" }), null, null],
  ]);
  expect(
    db
      .query<{ n: number }, []>(
        "SELECT COUNT(*) AS n FROM events WHERE kind = 'error' AND source = 'heartbeat'",
      )
      .get()?.n,
  ).toBe(1);
  expect(
    db
      .query<{ body: string }, []>(
        "SELECT p.body FROM pending_payloads p JOIN events e ON e.rowid = p.event_rowid WHERE e.kind = 'error' AND e.source = 'heartbeat'",
      )
      .get()?.body,
  ).toBe("wake cap reached: @agent-c already had 1 runs in the last hour");
}

function assertRecordedEffects(
  server: Awaited<ReturnType<typeof lazy.get>>,
  createdTaskId: string,
  humanTaskId: string,
  pausedTaskId: string,
) {
  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    expect(readBoardWakes(db, createdTaskId)).toEqual(expectedBoardWakes(createdTaskId));
    expectRecipients(db, humanTaskId, pausedTaskId);
    expectCapEffects(db);
  } finally {
    db.close();
  }
}

test("C2-board-effects: committed changes record agent wakes while dispatch is halted [phase:2] [slice:board-effects]", async () => {
  const server = await lazy.get();
  const control = api(server, owner);
  expect((await control.call("POST", "/api/halt", { body: { halted: true } })).status).toBe(200);
  const createdTaskId = await applyBoardChanges(control, api(server, viewer));
  const recipientIds = await applyRecipientCases(control, api(server, writer), server);
  assertRecordedEffects(server, createdTaskId, recipientIds.humanTaskId, recipientIds.pausedTaskId);
});

test("C2-board-effects: cap-log state belongs to each overlapping home [phase:2] [slice:board-effects]", async () => {
  const server = await second.get();
  const control = api(server, secondOwner);
  expect((await control.call("POST", "/api/halt", { body: { halted: true } })).status).toBe(200);
  expect(
    (await control.call("PATCH", "/api/tasks/task_effects", { body: { assigneeId: "agent_c" } }))
      .status,
  ).toBe(200);
  expect(
    (
      await control.call("POST", "/api/tasks/task_effects/comments", {
        body: { body: "separate home" },
      })
    ).status,
  ).toBe(201);

  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    expect(
      db
        .query<{ n: number }, []>(
          "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects' AND member_id = 'agent_c' AND status = 'skipped'",
        )
        .get()?.n,
    ).toBe(2);
    expect(
      db
        .query<{ n: number }, []>(
          "SELECT COUNT(*) AS n FROM events WHERE kind = 'error' AND source = 'heartbeat'",
        )
        .get()?.n,
    ).toBe(1);
  } finally {
    db.close();
  }
});

async function testCapEventAndWakeBoundaries(
  control: ReturnType<typeof api>,
  db: Database,
): Promise<void> {
  db.query(
    "UPDATE tasks SET assignee_id = 'agent_c', holder_id = 'agent_b' WHERE id = 'task_effects'",
  ).run();
  db.query(
    "CREATE TRIGGER reject_cap_event BEFORE INSERT ON events WHEN NEW.source = 'heartbeat' BEGIN SELECT RAISE(ABORT, 'reject cap event'); END",
  ).run();
  await postComment(control, "failed log");
  expect(countRows(db, "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects'")).toBe(0);
  expect(
    countRows(db, "SELECT COUNT(*) AS n FROM events WHERE kind = 'error' AND source = 'heartbeat'"),
  ).toBe(0);
  db.query("DROP TRIGGER reject_cap_event").run();

  db.query(
    "CREATE TRIGGER reject_assignee_wake BEFORE INSERT ON wakeups WHEN NEW.member_id = 'agent_c' AND NEW.task_id = 'task_effects' BEGIN SELECT RAISE(ABORT, 'reject assignee wake'); END",
  ).run();
  await postComment(control, "log then fail wake");
  expect(countRows(db, "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects'")).toBe(0);
  expect(
    countRows(db, "SELECT COUNT(*) AS n FROM events WHERE kind = 'error' AND source = 'heartbeat'"),
  ).toBe(1);
  db.query("DROP TRIGGER reject_assignee_wake").run();

  await postComment(control, "retry assignee");
  expect(countRows(db, "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects'")).toBe(2);
  expect(
    countRows(db, "SELECT COUNT(*) AS n FROM events WHERE kind = 'error' AND source = 'heartbeat'"),
  ).toBe(1);
}

async function testLaterRecipientFailure(
  control: ReturnType<typeof api>,
  db: Database,
): Promise<void> {
  db.query(
    "CREATE TRIGGER reject_holder_wake BEFORE INSERT ON wakeups WHEN NEW.member_id = 'agent_b' AND NEW.task_id = 'task_effects' BEGIN SELECT RAISE(ABORT, 'reject holder wake'); END",
  ).run();
  await postComment(control, "holder fails");
  expect(countRows(db, "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects'")).toBe(3);
  db.query("DROP TRIGGER reject_holder_wake").run();

  await postComment(control, "holder retry");
  expect(countRows(db, "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects'")).toBe(5);
  expect(
    countRows(
      db,
      "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects' AND member_id = 'agent_c' AND status = 'skipped'",
    ),
  ).toBe(3);
  expect(
    countRows(
      db,
      "SELECT COUNT(*) AS n FROM wakeups WHERE task_id = 'task_effects' AND member_id = 'agent_b'",
    ),
  ).toBe(2);
  expect(
    countRows(db, "SELECT COUNT(*) AS n FROM events WHERE kind = 'error' AND source = 'heartbeat'"),
  ).toBe(1);
}

test("C2-board-effects: recipient commits and cap memo follow SQLite commits [phase:2] [slice:board-effects]", async () => {
  const server = await fault.get();
  const control = api(server, faultOwner);
  expect((await control.call("POST", "/api/halt", { body: { halted: true } })).status).toBe(200);
  const db = new Database(`${server.home}/harness.db`);
  try {
    await testCapEventAndWakeBoundaries(control, db);
    await testLaterRecipientFailure(control, db);
  } finally {
    db.close();
  }
});

test("C2-board-effects: hourly cap uses the time after a SQLite writer releases [phase:2] [slice:board-effects]", async () => {
  const server = await clock.get();
  const control = api(server, clockOwner);
  expect((await control.call("POST", "/api/halt", { body: { halted: true } })).status).toBe(200);
  const db = new Database(`${server.home}/harness.db`);
  try {
    db.query(
      "UPDATE tasks SET assignee_id = 'agent_c', holder_id = NULL WHERE id = 'task_effects'",
    ).run();
    db.query("DELETE FROM wakeups WHERE member_id = 'agent_c'").run();
    const expiresAt = Date.now() + 500;
    db.query(
      "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('aging-run', 'agent_c', 'assignment', 'done', 'aging-run', 1, ?)",
    ).run(expiresAt - 3_600_000);

    db.run("BEGIN IMMEDIATE");
    let response: ReturnType<typeof control.call> | undefined;
    try {
      response = control.call("POST", "/api/tasks/task_effects/comments", {
        body: { body: "clock boundary" },
      });
      await Bun.sleep(1000);
    } finally {
      db.run("COMMIT");
    }
    const releasedAt = Date.now();
    if (response === undefined) throw new Error("comment request did not start");
    const reply = await response;
    expect(reply.status).toBe(201);
    const wake = db
      .query<{ status: string; created_at: number }, []>(
        "SELECT status, created_at FROM wakeups WHERE member_id = 'agent_c' AND task_id = 'task_effects'",
      )
      .get();
    expect(wake?.status).toBe("pending");
    expect(wake?.created_at).toBeGreaterThanOrEqual(releasedAt);
  } finally {
    db.close();
  }
});
