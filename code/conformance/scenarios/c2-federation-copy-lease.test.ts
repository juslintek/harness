import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import type { TaskDetail, TaskView } from "../../src/shared/board";
import { type Api, api, openWs, type Socket, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot, type Target } from "../kit/server";

const writeProject = "lease-write";
const readProject = "lease-read";
const writeTask = "lease-work";
const readTask = "lease-read-task";
const homeHolder = "lease-home-owner";
const ownerOrg = "01903d40-0000-7000-8000-000000000004";

function seedBoard(db: Database, userId: string) {
  db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, 'lease-org', 'Lease', 1)", [
    ownerOrg,
  ]);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES (?, ?, 'human', ?, 'owner', 'Owner', 'owner', 1)`,
    [homeHolder, ownerOrg, userId],
  );
  for (const [projectId, taskId, key, number] of [
    [writeProject, writeTask, "WRITE", 1],
    [readProject, readTask, "READ", 2],
    ["unshared-project", "unshared-task", "HIDDEN", 3],
  ] as const) {
    db.run("INSERT INTO projects (id, org_id, key, name, created_at) VALUES (?, ?, ?, ?, 1)", [
      projectId,
      ownerOrg,
      key,
      key,
    ]);
    db.run(
      `INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'Work', 'todo', 1, ?, 1, 1)`,
      [taskId, ownerOrg, projectId, number, homeHolder],
    );
  }
}

async function instance(target: Target, seed?: (db: Database, userId: string) => void) {
  let session!: SeededSession;
  const server = await boot({
    target,
    env: { HARNESS_TEST_FEDERATION_PULL: "1" },
    seed(db) {
      session = seedSession(db, { admin: true, stepUp: true });
      seed?.(db, session.userId);
    },
  });
  return { target, server, client: api(server, session), session, userId: session.userId };
}

type Instance = Awaited<ReturnType<typeof instance>>;

function openDb(server: Booted) {
  const db = new Database(join(server.home, "harness.db"));
  db.run("PRAGMA busy_timeout = 1000");
  return db;
}

async function pairAndShare(home: Instance, copy: Instance) {
  const { token } = await home.client.json<{ token: string }>("POST", "/api/federation/invites");
  await copy.client.json("POST", "/api/federation/peers/pair", {
    body: { url: home.server.origin, token },
  });
  const { instanceId } = await copy.client.json<{ instanceId: string }>(
    "GET",
    "/api/federation/identity",
  );
  for (const [projectId, permission] of [
    [writeProject, "write"],
    [readProject, "read"],
  ] as const) {
    await home.client.json("POST", "/api/federation/shares", {
      body: { projectId, peerId: instanceId, permission },
    });
  }
  return instanceId;
}

async function waitForAdoption(homeDb: Database, copyDb: Database, copy: Instance, copyId: string) {
  const seat = copyDb.query<{ id: string; org_id: string }, [string, string]>(
    `SELECT m.id, m.org_id FROM members m JOIN orgs o ON o.id = m.org_id
     WHERE o.home_instance = ? AND m.user_id = ?`,
  );
  const adopted = await until(
    () => {
      const tasks = copyDb
        .query<{ count: number }, [string, string]>(
          "SELECT COUNT(*) AS count FROM tasks WHERE id IN (?, ?)",
        )
        .get(writeTask, readTask);
      return tasks?.count === 2 ? seat.get(copyId, copy.userId) : null;
    },
    "both tasks and the adopted member on the copy",
    15_000,
  );
  const reverse = homeDb.query<{ user_id: string; origin_instance: string }, [string, string]>(
    "SELECT user_id, origin_instance FROM members WHERE id = ? AND org_id = ?",
  );
  expect(
    await until(
      () => reverse.get(adopted.id, adopted.org_id),
      "the adopted member to replicate back to the home",
      15_000,
    ),
  ).toEqual({ user_id: `remote:${adopted.id}`, origin_instance: copyId });
  return adopted;
}

const taskUrl = (taskId: string) => `/api/tasks/${taskId}`;
const view = async (client: Api, taskId: string) =>
  (await client.json<TaskDetail>("GET", taskUrl(taskId))).task;

function storedTask(db: Database, taskId: string) {
  return db
    .query<
      {
        holder_id: string | null;
        status: string;
        checked_out_at: number | null;
        updated_at: number;
      },
      [string]
    >("SELECT holder_id, status, checked_out_at, updated_at FROM tasks WHERE id = ?")
    .get(taskId);
}

function storedLease(db: Database, taskId: string) {
  return db
    .query<{ holder_instance: string; holder_member: string; expires_at: number }, [string]>(
      "SELECT holder_instance, holder_member, expires_at FROM fed_leases WHERE task_id = ?",
    )
    .get(taskId);
}

function putInRenewalWindow(db: Database) {
  const nearExpiry = Date.now() + 60_000;
  expect(
    db.run("UPDATE fed_leases SET expires_at = ? WHERE task_id = ?", [nearExpiry, writeTask])
      .changes,
  ).toBe(1);
}

async function checkHolder(
  home: Instance,
  copy: Instance,
  homeDb: Database,
  copyDb: Database,
  holder: string | null,
) {
  for (const [node, db] of [
    [home, homeDb],
    [copy, copyDb],
  ] as const) {
    expect(storedTask(db, writeTask)).toMatchObject({
      holder_id: holder,
      checked_out_at: holder === null ? null : expect.any(Number),
      status: "in_progress",
    });
    expect(await view(node.client, writeTask)).toMatchObject({
      holderId: holder,
      checkedOutAt: holder === null ? null : expect.any(Number),
      status: "in_progress",
    });
  }
}

async function releaseThroughMcp(
  copy: Instance,
  db: Database,
  member: { id: string; org_id: string },
) {
  const token = crypto.randomUUID();
  const hash = new Bun.CryptoHasher("sha256").update(token).digest("hex");
  db.run(
    `INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id)
     VALUES (?, ?, '["board"]', ?, ?, ?)`,
    [hash, token, Date.now(), member.id, member.org_id],
  );
  const result = await api(copy.server).json<{
    result: { isError?: boolean; content?: { text: string }[] };
  }>("POST", "/mcp", {
    headers: {
      origin: null,
      authorization: `Bearer ${token}`,
      accept: "application/json, text/event-stream",
    },
    body: {
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "task_release", arguments: { task: writeTask } },
    },
  });
  expect(result.result.isError, JSON.stringify(result)).not.toBe(true);
  expect(JSON.parse(result.result.content?.[0]?.text ?? "null")).toMatchObject({
    id: writeTask,
    holder: null,
  });
}

async function checkRenewal(homeDb: Database, copyDb: Database) {
  const initial = storedLease(homeDb, writeTask);
  if (!initial) throw new Error("home lease missing after checkout");
  putInRenewalWindow(copyDb);
  const extended = await until(
    () => {
      const home = storedLease(homeDb, writeTask);
      const copy = storedLease(copyDb, writeTask);
      return home &&
        copy &&
        home.expires_at > initial.expires_at &&
        copy.expires_at === home.expires_at
        ? home
        : null;
    },
    "home and copy to record the extended lease",
    10_000,
  );
  expect(extended).toEqual({ ...initial, expires_at: expect.any(Number) });
}

async function checkReassignment(
  home: Instance,
  copy: Instance,
  homeDb: Database,
  copyDb: Database,
) {
  await copy.client.json("POST", `${taskUrl(writeTask)}/checkout`);
  expect(copyDb.query("SELECT id FROM members WHERE id = ?").get(homeHolder)).toBeNull();
  const priorLease = storedLease(homeDb, writeTask);
  expect(priorLease).not.toBeNull();
  expect(
    homeDb.run("UPDATE tasks SET holder_id = NULL, checked_out_at = NULL WHERE id = ?", [writeTask])
      .changes,
  ).toBe(1);
  expect(await home.client.json<TaskView>("POST", `${taskUrl(writeTask)}/checkout`)).toMatchObject({
    id: writeTask,
    holderId: homeHolder,
    status: "in_progress",
  });
  const reassigned = storedTask(homeDb, writeTask);
  putInRenewalWindow(copyDb);
  await until(
    () => storedLease(copyDb, writeTask) === null,
    "the copy to discard its lease after the home refuses renewal",
    10_000,
  );
  await until(
    () => storedTask(copyDb, writeTask)?.holder_id === homeHolder,
    "the copy to show the home reassignment",
    5_000,
  );
  expect(storedLease(homeDb, writeTask)).toEqual(priorLease);
  expect(storedTask(homeDb, writeTask)).toEqual(reassigned);
  await checkHolder(home, copy, homeDb, copyDb, homeHolder);
  expect(
    homeDb
      .query("SELECT project_id FROM fed_changes WHERE table_name = 'members' AND row_id = ?")
      .all(homeHolder),
  ).toEqual([{ project_id: writeProject }]);

  const refusal = await copy.client.call("POST", `${taskUrl(writeTask)}/release`);
  const body = await refusal.text();
  expect(refusal.status, body).toBe(409);
  expect(JSON.parse(body)).toEqual({ ok: false, reason: "held", holderId: homeHolder });
  expect(storedTask(homeDb, writeTask)).toEqual(reassigned);
  expect(storedLease(homeDb, writeTask)).toEqual(priorLease);
}

async function checkReadGrant(homeDb: Database, copyDb: Database, copy: Api) {
  expect(await view(copy, readTask)).toMatchObject({ holderId: null, status: "todo" });
  const before = storedTask(homeDb, readTask);
  const refused = await copy.call("POST", `${taskUrl(readTask)}/checkout`);
  const body = await refused.text();
  expect(refused.status, body).toBe(403);
  expect(JSON.parse(body)).toEqual({ error: "forbidden" });
  expect(storedTask(homeDb, readTask)).toEqual(before);
  expect(storedLease(homeDb, readTask)).toBeNull();
  expect(storedLease(copyDb, readTask)).toBeNull();
}

const tasksUrl = (project: string) => `/api/projects/${project}/tasks`;
const commentsUrl = (task: string) => `${taskUrl(task)}/comments`;

async function checkBoardReadGrant(copy: Api) {
  expect((await copy.call("PATCH", taskUrl(readTask), { body: { title: "Refused" } })).status).toBe(
    403,
  );
  expect(
    (await copy.call("POST", tasksUrl(readProject), { body: { title: "Refused" } })).status,
  ).toBe(403);
  expect(
    (await copy.call("POST", commentsUrl(readTask), { body: { body: "Refused" } })).status,
  ).toBe(403);
}

async function checkBoardPatch(
  home: Instance,
  copy: Instance,
  homeDb: Database,
  copyDb: Database,
  memberId: string,
) {
  await copy.client.json("POST", `${taskUrl(writeTask)}/checkout`);
  await checkHolder(home, copy, homeDb, copyDb, memberId);
  const before = storedTask(homeDb, writeTask);
  const lease = storedLease(homeDb, writeTask);
  expect(lease?.holder_member).toBe(memberId);
  copyDb
    .transaction(() => {
      copyDb.run("UPDATE fed_state SET value = '1' WHERE key = 'applying'");
      copyDb.run("UPDATE tasks SET holder_id = NULL, checked_out_at = NULL WHERE id = ?", [
        writeTask,
      ]);
      copyDb.run("UPDATE fed_state SET value = '0' WHERE key = 'applying'");
    })
    .immediate();
  const patch = await copy.client.json<TaskView>("PATCH", taskUrl(writeTask), {
    body: { title: "Edited from copy", description: "before\0after", assigneeId: memberId },
  });
  expect(patch).toMatchObject({ title: "Edited from copy", holderId: null, checkedOutAt: null });
  await until(async () => {
    const task = await view(home.client, writeTask);
    return (
      task.title === patch.title &&
      task.description === "before\0after" &&
      task.assigneeId === memberId
    );
  }, "the home to commit the replica task edit");
  expect(storedTask(homeDb, writeTask)).toMatchObject({
    holder_id: before?.holder_id,
    checked_out_at: before?.checked_out_at,
    status: before?.status,
  });
  expect(storedLease(homeDb, writeTask)).toEqual(lease);
}

async function observeBoardTask(socket: Socket, taskId: string, kind: string) {
  await until(
    () =>
      socket.frames.some((value) => {
        const frame = value as {
          type?: string;
          projectId?: string;
          taskId?: string;
          kind?: string;
        };
        return (
          frame.type === "task" &&
          frame.projectId === writeProject &&
          frame.taskId === taskId &&
          frame.kind === kind
        );
      }),
    `committed board ${kind} notification`,
  );
}

async function checkBoardChild(
  home: Instance,
  copy: Instance,
  homeDb: Database,
  memberId: string,
  socket: Socket | null,
) {
  const child = await copy.client.json<TaskView>("POST", tasksUrl(writeProject), {
    body: { title: "Child from copy", parentId: writeTask },
  });
  expect(child.number).toBe(3);
  const childStored = () => homeDb.query("SELECT id FROM tasks WHERE id = ?").get(child.id);
  if (socket) {
    await observeBoardTask(socket, child.id, "created");
    expect(childStored()).not.toBeNull();
  } else {
    await until(childStored, "the replica child to appear on the home");
  }
  expect(await view(home.client, child.id)).toMatchObject({
    id: child.id,
    number: 4,
    createdBy: memberId,
    parentId: writeTask,
    holderId: null,
    checkedOutAt: null,
  });
  const comment = await copy.client.json<{ id: string }>("POST", commentsUrl(child.id), {
    body: { body: "Comment\0from copy" },
  });
  const commentStored = () => homeDb.query("SELECT id FROM comments WHERE id = ?").get(comment.id);
  if (socket) {
    await observeBoardTask(socket, child.id, "commented");
    expect(commentStored()).not.toBeNull();
  } else {
    await until(commentStored, "the replica comment to appear on the home");
  }
  const detail = await home.client.json<TaskDetail>("GET", taskUrl(child.id));
  expect(detail.comments).toMatchObject([
    { id: comment.id, taskId: child.id, authorId: memberId, body: "Comment\0from copy" },
  ]);
  await home.client.json("PATCH", taskUrl(child.id), { body: { title: "Reviewed at home" } });
  await until(
    async () => (await view(copy.client, child.id)).title === "Reviewed at home",
    "the copy to apply a home edit to its own earlier task",
  );
  expect(
    (
      await copy.client.call("POST", `${taskUrl(child.id)}/deps`, {
        body: { dependsOn: writeTask },
      })
    ).status,
  ).toBe(403);
}

async function checkReverseBoard(home: Instance, copy: Instance) {
  const copyId = await pairAndShare(home, copy);
  using homeDb = openDb(home.server);
  using copyDb = openDb(copy.server);
  const member = await waitForAdoption(homeDb, copyDb, copy, copyId);
  await checkBoardReadGrant(copy.client);
  await checkBoardPatch(home, copy, homeDb, copyDb, member.id);
  const socket =
    home.target === "zig" ? await openWs(home.server, `org:${ownerOrg}`, home.session) : null;
  try {
    await checkBoardChild(home, copy, homeDb, member.id, socket);
  } finally {
    socket?.close();
  }
}

async function checkWireLease(home: Instance, copy: Instance) {
  const copyId = await pairAndShare(home, copy);
  using homeDb = openDb(home.server);
  using copyDb = openDb(copy.server);
  const member = await waitForAdoption(homeDb, copyDb, copy, copyId);
  await checkReadGrant(homeDb, copyDb, copy.client);
  expect(await copy.client.json<TaskView>("POST", `${taskUrl(writeTask)}/checkout`)).toMatchObject({
    id: writeTask,
    holderId: member.id,
    status: "in_progress",
  });
  await checkHolder(home, copy, homeDb, copyDb, member.id);
  const homeLease = storedLease(homeDb, writeTask);
  if (!homeLease) throw new Error("home lease missing after checkout");
  expect(homeLease).toEqual({
    holder_instance: copyId,
    holder_member: member.id,
    expires_at: expect.any(Number),
  });
  const { instanceId: homeId } = await home.client.json<{ instanceId: string }>(
    "GET",
    "/api/federation/identity",
  );
  expect(storedLease(copyDb, writeTask)).toEqual({ ...homeLease, holder_instance: homeId });
  await checkRenewal(homeDb, copyDb);
  await checkHolder(home, copy, homeDb, copyDb, member.id);
  await releaseThroughMcp(copy, copyDb, member);
  await checkHolder(home, copy, homeDb, copyDb, null);
  expect(storedLease(homeDb, writeTask)).toBeNull();
  expect(storedLease(copyDb, writeTask)).toBeNull();
  await checkReassignment(home, copy, homeDb, copyDb);
}

for (const homeTarget of ["ts", "zig"] as const) {
  const selectedHome = process.env.HARNESS_COPY_SOURCE;
  test.skipIf(
    process.env.HARNESS_TARGET !== "zig" ||
      (selectedHome !== undefined && selectedHome !== homeTarget),
  )(
    `C2-federation-copy-lease [phase:2] [slice:federation] leases from a ${homeTarget} home over the signed wire`,
    async () => {
      const home = await instance(homeTarget, seedBoard);
      try {
        const copy = await instance("zig");
        try {
          await checkWireLease(home, copy);
        } finally {
          await copy.server.stop();
        }
      } finally {
        await home.server.stop();
      }
    },
    60_000,
  );
  test.skipIf(
    process.env.HARNESS_TARGET !== "zig" ||
      (selectedHome !== undefined && selectedHome !== homeTarget),
  )(
    `C2-federation-copy-board-write [phase:2] [slice:federation] sends board edits to a ${homeTarget} home`,
    async () => {
      const home = await instance(homeTarget, seedBoard);
      try {
        const copy = await instance("zig");
        try {
          await checkReverseBoard(home, copy);
        } finally {
          await copy.server.stop();
        }
      } finally {
        await home.server.stop();
      }
    },
    60_000,
  );
}
