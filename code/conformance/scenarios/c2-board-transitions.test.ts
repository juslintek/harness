import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import type { TaskView } from "../../src/shared/board";
import { type Api, api, openWs, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

let owner: SeededSession;
let writer: SeededSession;
let viewer: SeededSession;
let stranger: SeededSession;

const lazy = lazyBoot({
  seed(db) {
    owner = seedSession(db, { admin: true, stepUp: true });
    writer = seedSession(db);
    viewer = seedSession(db);
    stranger = seedSession(db);
    db.exec(`
      INSERT INTO orgs (id, slug, name, created_at) VALUES
        ('transition_org', 'transitions', 'Transitions', 1),
        ('019aa901-f7a1-7000-8000-000000000001', 'transition-guest', 'Guest', 1);
      INSERT INTO projects (id, org_id, key, name, created_at) VALUES
        ('transition_project', 'transition_org', 'TRANS', 'Transitions', 1),
        ('other_project', 'transition_org', 'OTHER', 'Other project', 1),
        ('mirrored_project', 'transition_org', 'MIRROR', 'Mirrored project', 1);
      UPDATE projects SET home_instance = 'unknown-peer' WHERE id = 'mirrored_project';
    `);
    db.query(`
      INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES
        ('transition_owner', 'transition_org', 'human', ?, 'owner', 'Owner', 'owner', 1),
        ('transition_writer', '019aa901-f7a1-7000-8000-000000000001', 'human', ?, 'writer', 'Writer', 'member', 2),
        ('transition_viewer', 'transition_org', 'human', ?, 'viewer', 'Viewer', 'viewer', 3);
    `).run(owner.userId, writer.userId, viewer.userId);
    db.exec(`
      INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
        ('parent_agent', 'transition_org', 'agent', 'parent-fixture', 'parent', 'Parent', 'member', 1),
        ('retro_agent', 'transition_org', 'agent', 'retro-fixture', 'retro', 'Retro', 'member', 1);
      INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
        ('transition_grant', 'transition_project', '019aa901-f7a1-7000-8000-000000000001', 'write', 'transition_owner', 1);
      INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, assignee_id, created_by, created_at, updated_at) VALUES
        ('work', 'transition_org', 'transition_project', 1, 'Work', '', 'backlog', 9, NULL, 'transition_owner', 1, 1),
        ('dep', 'transition_org', 'transition_project', 2, 'Dependency', '', 'todo', 3, NULL, 'transition_owner', 1, 1),
        ('closed_dep', 'transition_org', 'transition_project', 3, 'Closed', '', 'cancelled', 1, NULL, 'transition_owner', 1, 1),
        ('child', 'transition_org', 'transition_project', 4, 'Child', '', 'backlog', 1, 'retro_agent', 'transition_owner', 1, 1),
        ('parent', 'transition_org', 'transition_project', 5, 'Parent', '', 'backlog', 2, 'parent_agent', 'transition_owner', 1, 1),
        ('race', 'transition_org', 'transition_project', 6, 'Race', '', 'backlog', 3, NULL, 'transition_owner', 1, 1),
        ('ranked', 'transition_org', 'transition_project', 7, 'Ranked', '', 'backlog', 4, NULL, 'transition_owner', 1, 1),
        ('low', 'transition_org', 'transition_project', 8, 'Low', '', 'in_review', 100, NULL, 'transition_owner', 1, 1),
        ('high', 'transition_org', 'transition_project', 9, 'High', '', 'in_review', 100.00000000000001, NULL, 'transition_owner', 1, 1),
        ('other', 'transition_org', 'other_project', 10, 'Other', '', 'in_review', 1000, NULL, 'transition_owner', 1, 1),
        ('fault', 'transition_org', 'transition_project', 11, 'Fault', '', 'backlog', 5, NULL, 'transition_owner', 1, 1),
        ('mirrored', 'transition_org', 'mirrored_project', 12, 'Mirrored', '', 'todo', 1, NULL, 'transition_owner', 1, 1);
      INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, holder_id, checked_out_at, created_by, created_at, updated_at)
      VALUES ('mirrored_held', 'transition_org', 'mirrored_project', 13, 'Mirrored held', 'in_progress', 1, 'transition_owner', 1, 'transition_owner', 1, 1);
      UPDATE tasks SET parent_id = 'parent' WHERE id = 'child';
      INSERT INTO task_deps (task_id, depends_on) VALUES ('work', 'dep'), ('work', 'closed_dep');
    `);
  },
});

afterAll(() => lazy.stop());

function move(control: Api, id: string, to: string, beforeId?: string): Promise<TaskView> {
  const body = beforeId === undefined ? { to } : { to, beforeId };
  return control.json("POST", `/api/tasks/${id}/move`, { body });
}

async function refusal(response: Response, status: number, body: unknown) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual(body);
}

async function checkConcurrentCheckout(control: Api, guest: Api) {
  const contenders = await Promise.all(
    [control, guest].map((actor) => actor.call("POST", "/api/tasks/race/checkout")),
  );
  expect(contenders.map((r) => r.status).sort()).toEqual([200, 409]);
  const winner = contenders.find((r) => r.ok);
  const loser = contenders.find((r) => r.status === 409);
  if (!winner || !loser) throw new Error("expected a checkout winner and refusal");
  expect(await loser.json()).toEqual({
    ok: false,
    reason: "held",
    holderId: ((await winner.json()) as TaskView).holderId,
  });
}

async function checkDependencyAndReleaseRefusals(control: Api) {
  await refusal(await control.call("POST", "/api/tasks/work/checkout"), 409, {
    ok: false,
    reason: "deps_open",
    open: [2],
  });
  await refusal(
    await control.call("POST", "/api/tasks/work/move", { body: { to: "in_progress" } }),
    409,
    {
      ok: false,
      reason: "deps_open",
      open: [2],
    },
  );
  await refusal(await control.call("POST", "/api/tasks/work/release"), 409, {
    ok: false,
    reason: "held",
    holderId: "",
  });
}

test("C2-board-transitions: scoped hold, dependency refusals and exclusive checkout [phase:2] [slice:board-transitions]", async () => {
  const server = await lazy.get();
  const control = api(server, owner);
  const guest = api(server, writer);
  await refusal(await api(server, stranger).call("POST", "/api/tasks/work/move"), 404, {
    error: "not_found",
  });
  await refusal(await api(server, viewer).call("POST", "/api/tasks/work/move"), 403, {
    error: "forbidden",
  });
  await refusal(
    await control.call("POST", "/api/tasks/work/move", { body: { to: "invalid" } }),
    400,
    {
      error: "invalid body",
    },
  );
  await checkDependencyAndReleaseRefusals(control);

  await move(control, "dep", "done");
  await refusal(await control.call("POST", "/api/tasks/dep/checkout"), 404, {
    ok: false,
    reason: "not_found",
  });
  const held = await guest.json<TaskView>("POST", "/api/tasks/work/checkout");
  expect(held).toMatchObject({ status: "in_progress", holderId: "transition_writer", rank: 9 });
  expect(typeof held.checkedOutAt).toBe("number");
  expect((await guest.json<TaskView>("POST", "/api/tasks/work/checkout")).checkedOutAt).toBe(
    held.checkedOutAt,
  );
  for (const action of ["move", "release", "checkout"]) {
    await refusal(
      await control.call("POST", `/api/tasks/work/${action}`, { body: { to: "todo" } }),
      409,
      { ok: false, reason: "held", holderId: "transition_writer" },
    );
  }
  for (const lane of ["in_review", "blocked"]) {
    expect(await move(guest, "work", lane)).toMatchObject({
      holderId: "transition_writer",
      checkedOutAt: held.checkedOutAt,
    });
  }
  expect(await guest.json("POST", "/api/tasks/work/release")).toMatchObject({
    status: "blocked",
    holderId: null,
    checkedOutAt: null,
  });
  await checkConcurrentCheckout(control, guest);
});

test("C2-board-transitions: precision renumbering and atomic checkout with lane write [phase:2] [slice:board-transitions]", async () => {
  const server = await lazy.get();
  const control = api(server, owner);
  const db = new Database(`${server.home}/harness.db`);
  try {
    expect((await move(control, "ranked", "in_review", "high")).rank).toBe(1.5);
    expect((await move(control, "ranked", "in_review", "other")).rank).toBe(3);

    db.exec(`
      CREATE TRIGGER reject_transition_rank BEFORE UPDATE OF rank ON tasks WHEN NEW.id = 'fault'
      BEGIN SELECT RAISE(ABORT, 'reject rank write'); END;
    `);
    const rejected = await control.call("POST", "/api/tasks/fault/move", {
      body: { to: "in_progress" },
    });
    await refusal(rejected, 400, { error: "invalid" });
    expect((await control.json<{ task: TaskView }>("GET", "/api/tasks/fault")).task).toMatchObject({
      status: "backlog",
      holderId: null,
      checkedOutAt: null,
      rank: 5,
      updatedAt: 1,
    });
    db.exec("DROP TRIGGER reject_transition_rank");
    expect(await move(control, "fault", "in_progress")).toMatchObject({
      status: "in_progress",
      holderId: "transition_owner",
    });
    expect(await move(control, "fault", "todo")).toMatchObject({
      holderId: null,
      checkedOutAt: null,
    });
  } finally {
    db.close();
  }
});

function assertTransitionWakes(db: Database) {
  const rows = db
    .query<
      {
        caused_by: string | null;
        detail: string;
        member_id: string;
        reason: string;
        status: string;
        task_id: string;
      },
      []
    >(
      "SELECT caused_by, detail, member_id, reason, status, task_id FROM wakeups WHERE task_id IN ('child', 'parent') ORDER BY created_at, id",
    )
    .all();
  const subtask = (status: string) => ({
    caused_by: "transition_owner",
    detail: JSON.stringify({ excerpt: `#4 Child moved to ${status}` }),
    member_id: "parent_agent",
    reason: "subtask",
    status: "pending",
    task_id: "parent",
  });
  expect(rows.filter((wake) => wake.reason === "subtask")).toHaveLength(3);
  expect(rows.filter((wake) => wake.detail === subtask("done").detail)).toEqual([
    subtask("done"),
    subtask("done"),
  ]);
  expect(rows.filter((wake) => wake.detail === subtask("in_review").detail)).toEqual([
    subtask("in_review"),
  ]);
  expect(rows.filter((wake) => wake.reason === "retro")).toEqual([
    {
      caused_by: null,
      detail: JSON.stringify({ taskId: "child", number: 4, title: "Child" }),
      member_id: "retro_agent",
      reason: "retro",
      status: "pending",
      task_id: "child",
    },
  ]);
}

test("C2-board-transitions: committed task events and agent wakes [phase:2] [slice:board-transitions]", async () => {
  const server = await lazy.get();
  const control = api(server, owner);
  await control.json("POST", "/api/halt", { body: { halted: true } });
  const socket = await openWs(server, "org:019aa901-f7a1-7000-8000-000000000001", writer);
  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    await refusal(
      await control.call("POST", "/api/tasks/parent/move", { body: { to: "done" } }),
      409,
      {
        ok: false,
        reason: "children_open",
        open: [4],
      },
    );
    await control.json("POST", "/api/tasks/child/checkout");
    await control.json("POST", "/api/tasks/child/release");
    await move(control, "child", "in_review");
    await move(control, "child", "in_review");
    await move(control, "child", "done");
    await move(control, "child", "todo");
    await move(control, "child", "done");
    const kinds = ["checked_out", "released", "moved", "moved", "moved", "moved", "moved"];
    const frames = () =>
      socket.frames.filter((frame) => (frame as { type?: string }).type === "task");
    await until(() => frames().length >= kinds.length, "board transition websocket messages");
    expect(frames()).toEqual(
      kinds.map((kind) => ({
        type: "task",
        projectId: "transition_project",
        taskId: "child",
        kind,
      })),
    );

    assertTransitionWakes(db);
  } finally {
    db.close();
    socket.close();
  }
});

test("C2-board-transitions: a missing lease authority leaves the mirrored task unchanged [phase:2] [slice:board-transitions]", async () => {
  const control = api(await lazy.get(), owner);
  const unavailable = { error: "home instance is unavailable, nothing was changed" };
  for (const action of ["checkout", "release"]) {
    await refusal(await control.call("POST", `/api/tasks/mirrored/${action}`), 400, unavailable);
  }
  await refusal(
    await control.call("POST", "/api/tasks/mirrored/move", { body: { to: "in_progress" } }),
    400,
    unavailable,
  );
  await refusal(
    await control.call("POST", "/api/tasks/mirrored_held/move", { body: { to: "done" } }),
    400,
    unavailable,
  );
  expect((await control.json<{ task: TaskView }>("GET", "/api/tasks/mirrored")).task).toMatchObject(
    {
      status: "todo",
      holderId: null,
      checkedOutAt: null,
      updatedAt: 1,
    },
  );
  const held = await control.json<{ task: TaskView }>("GET", "/api/tasks/mirrored_held");
  expect(held.task).toMatchObject({
    status: "in_progress",
    holderId: "transition_owner",
    checkedOutAt: 1,
    updatedAt: 1,
  });
});
