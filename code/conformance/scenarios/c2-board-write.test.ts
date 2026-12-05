import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { api, headersFor, openWs, until } from "../kit/client";
import type { SeededSession } from "../kit/seed";
import { seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const actors = ["owner", "writer", "viewer", "reader", "grantee", "admin", "stranger"] as const;
type Actor = (typeof actors)[number];
type Detail = {
  editHash: string;
  task: Record<string, unknown>;
  comments: Record<string, unknown>[];
};
const orgIds = {
  main: "00000000-0000-7000-8000-000000000001",
  read: "00000000-0000-7000-8000-000000000002",
  write: "00000000-0000-7000-8000-000000000003",
  other: "00000000-0000-7000-8000-000000000004",
};
const projectId = "00000000-0000-7000-8000-000000000011";
const otherProjectId = "00000000-0000-7000-8000-000000000012";
const tasksPath = `/api/projects/${projectId}/tasks`;
const taskViewFields = [
  "assignee",
  "assigneeId",
  "checkedOutAt",
  "createdAt",
  "createdBy",
  "description",
  "estimateMinutes",
  "holder",
  "holderId",
  "id",
  "number",
  "orgId",
  "parentId",
  "projectId",
  "rank",
  "status",
  "title",
  "updatedAt",
];
const sessions = {} as Record<Actor, SeededSession>;
const lazy = lazyBoot({ seed: seedBoard });

function seedBoard(db: Database): void {
  for (const actor of actors) sessions[actor] = seedSession(db, { admin: actor === "admin" });
  for (const [slug, id] of Object.entries(orgIds))
    db.query("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, ?, ?, 1)").run(
      id,
      slug,
      slug,
    );
  const memberships = [
    ["m_owner", orgIds.main, "owner", "owner"],
    ["m_writer", orgIds.main, "writer", "member"],
    ["m_viewer", orgIds.main, "viewer", "viewer"],
    ["m_reader", orgIds.read, "reader", "member"],
    ["m_grantee", orgIds.write, "grantee", "member"],
    ["m_stranger", orgIds.other, "stranger", "member"],
  ] as const;
  for (const [id, orgIndex, actor, role] of memberships)
    db.query(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    ).run(id, orgIndex, sessions[actor].userId, id, id, role);
  db.query(
    "INSERT INTO projects (id, org_id, key, name, created_at) VALUES (?, ?, 'MAIN', 'Main', 1), (?, ?, 'OTHER', 'Other', 1)",
  ).run(projectId, orgIds.main, otherProjectId, orgIds.other);
  db.query(
    "INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES ('read', ?, ?, 'read', 'm_owner', 1), ('write', ?, ?, 'write', 'm_owner', 1)",
  ).run(projectId, orgIds.read, projectId, orgIds.write);
  db.query(
    "INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, assignee_id, estimate_minutes, created_by, created_at, updated_at) VALUES ('task_seed', ?, ?, 8, 'Seed 🧪', 'café', 'todo', 3.5, 'm_writer', 20, 'm_owner', 10, 11), ('task_foreign', ?, ?, 1, 'Foreign', '', 'todo', 1, NULL, NULL, 'm_owner', 10, 11), ('task_wide_estimate', ?, ?, 2, 'Wide estimate', 'legacy', 'todo', 4.5, NULL, 9007199254740993, 'm_owner', 10, 11)",
  ).run(orgIds.main, projectId, orgIds.other, otherProjectId, orgIds.main, projectId);
}

afterAll(() => lazy.stop());

async function request<T = unknown>(
  as: Actor | undefined,
  method: string,
  path: string,
  body?: unknown,
) {
  const server = await lazy.get();
  const response = await api(server, as ? sessions[as] : undefined).call(method, path, { body });
  const text = await response.text();
  return { status: response.status, body: text ? (JSON.parse(text) as T) : undefined };
}

async function expectPost(as: Actor | undefined, path: string, body: unknown, status: number) {
  expect((await request(as, "POST", path, body)).status).toBe(status);
}

async function expectPatch(as: Actor | undefined, path: string, body: unknown, status: number) {
  expect((await request(as, "PATCH", path, body)).status).toBe(status);
}

function expectTaskShape(task: Record<string, unknown> | undefined) {
  expect(Object.keys(task ?? {}).sort()).toEqual(taskViewFields);
}

async function expectRawStatus(as: Actor | undefined, path: string, body: string, status: number) {
  const server = await lazy.get();
  const response = await fetch(`${server.base}${path}`, {
    method: "POST",
    headers: headersFor(server, as ? sessions[as] : undefined, {
      "content-type": "application/json",
    }),
    body,
  });
  expect(response.status).toBe(status);
}

test("C2-board-write: creates a complete TaskView with scoped numbering and defaults [phase:2] [slice:board-write]", async () => {
  const created = await request<Record<string, unknown>>("grantee", "POST", tasksPath, {
    title: "  New 🧪  ",
    description: "detail",
    parentId: "task_seed",
    assigneeId: "m_grantee",
    estimateMinutes: 45,
    status: "in_progress",
  });
  expect(created.status).toBe(201);
  expect(created.body).toMatchObject({
    id: expect.any(String),
    orgId: orgIds.main,
    projectId,
    number: 9,
    parentId: "task_seed",
    title: "New 🧪",
    description: "detail",
    status: "in_progress",
    rank: 1,
    assigneeId: "m_grantee",
    holderId: null,
    assignee: { handle: "m_grantee", displayName: "m_grantee", kind: "human" },
    holder: null,
    checkedOutAt: null,
    estimateMinutes: 45,
    createdBy: "m_grantee",
    createdAt: expect.any(Number),
    updatedAt: expect.any(Number),
  });
  expectTaskShape(created.body);
  const stored = await request<Record<string, unknown>[]>("owner", "GET", tasksPath);
  const saved = stored.body?.find((task) => task.title === "New 🧪");
  expect(saved?.title).toBe("New 🧪");
  expect(saved?.number).toBe(9);
});

test("C2-board-write: accepts exact maximum task lengths and estimate [phase:2] [slice:board-write]", async () => {
  const created = await request<Record<string, unknown>>("owner", "POST", tasksPath, {
    title: "🧪".repeat(200),
    description: "x".repeat(20000),
    estimateMinutes: 525600,
  });
  expect(created.status).toBe(201);
  expect(created.body).toMatchObject({
    title: "🧪".repeat(200),
    description: "x".repeat(20000),
    estimateMinutes: 525600,
    status: "backlog",
    rank: 1,
  });
});

test("C2-board-write: creation checks scope before body and refuses invalid fields [phase:2] [slice:board-write]", async () => {
  await expectPost(undefined, tasksPath, { title: "No session" }, 401);
  await expectRawStatus(undefined, tasksPath, "{", 401);
  await expectPost("admin", tasksPath, { title: "Admin" }, 404);
  await expectPost("stranger", tasksPath, { title: "Stranger" }, 404);
  await expectPost("viewer", tasksPath, { title: "Viewer" }, 403);
  await expectPost("reader", tasksPath, { title: "Reader" }, 403);
  await expectPost("owner", tasksPath, { title: "bad", unknown: true }, 400);
  await expectPost("owner", tasksPath, { title: " \t " }, 400);
  await expectPost("owner", tasksPath, { title: "🧪".repeat(201) }, 400);
  await expectPost("owner", tasksPath, { title: "ok", description: "x".repeat(20001) }, 400);
  await expectPost("owner", tasksPath, { title: "ok", parentId: "task_foreign" }, 400);
  await expectPost("owner", tasksPath, { title: "ok", parentId: "x".repeat(65) }, 400);
  await expectPost("owner", tasksPath, { title: "ok", assigneeId: "m_viewer" }, 400);
  await expectPost("owner", tasksPath, { title: "ok", assigneeId: "x".repeat(65) }, 400);
  await expectPost("owner", tasksPath, { title: "ok", estimateMinutes: 525601 }, 400);
  await expectPost("owner", tasksPath, { title: "ok", status: null }, 400);
  await expectPost("owner", tasksPath, { title: "ok", assigneeId: null }, 400);
  await expectRawStatus("owner", tasksPath, "{", 400);
});

test("C2-board-write: conditional edits hash persisted UTF-8 JSON fields and preserve old clients [phase:2] [slice:board-write]", async () => {
  const first = await request<Detail>("owner", "GET", "/api/tasks/task_seed");
  const expected = createHash("sha256")
    .update(JSON.stringify(["task_seed", "Seed 🧪", "café", 20, "m_writer"]), "utf8")
    .digest("hex");
  expect(first.body?.editHash).toBe(expected);
  await expectPatch(
    "owner",
    "/api/tasks/task_seed",
    { baseHash: "F".repeat(64), title: "bad" },
    400,
  );
  await expectPatch(
    "viewer",
    "/api/tasks/task_seed",
    { baseHash: "0".repeat(64), title: "bad" },
    403,
  );
  await expectPatch(
    "stranger",
    "/api/tasks/task_seed",
    { baseHash: first.body?.editHash, title: "bad" },
    404,
  );
  const changed = await request<Record<string, unknown>>("owner", "PATCH", "/api/tasks/task_seed", {
    baseHash: first.body?.editHash,
    title: "renamed",
    estimateMinutes: null,
    assigneeId: null,
  });
  expect(changed.status).toBe(200);
  expect(changed.body).toMatchObject({
    title: "renamed",
    description: "café",
    estimateMinutes: null,
    assigneeId: null,
  });
  const cleared = await request<Detail>("owner", "GET", "/api/tasks/task_seed");
  expect(cleared.body?.editHash).toBe(
    createHash("sha256")
      .update(JSON.stringify(["task_seed", "renamed", "café", null, null]), "utf8")
      .digest("hex"),
  );
  expect(
    (
      await request("writer", "PATCH", "/api/tasks/task_seed", {
        baseHash: first.body?.editHash,
        title: "stale",
      })
    ).body,
  ).toEqual({ error: "stale_edit" });
  expect(
    (await request("writer", "PATCH", "/api/tasks/task_seed", { title: "legacy" })).status,
  ).toBe(200);
});

test("C2-board-write: editHash follows JavaScript rounding for legacy SQLite integers [phase:2] [slice:board-write]", async () => {
  const first = await request<Detail>("owner", "GET", "/api/tasks/task_wide_estimate");
  const expected = createHash("sha256")
    .update(
      JSON.stringify([
        "task_wide_estimate",
        "Wide estimate",
        "legacy",
        Number("9007199254740993"),
        null,
      ]),
      "utf8",
    )
    .digest("hex");
  expect(first.body?.task.estimateMinutes).toBe(9007199254740992);
  expect(first.body?.editHash).toBe(expected);
  const updated = await request("owner", "PATCH", "/api/tasks/task_wide_estimate", {
    baseHash: first.body?.editHash,
    description: "changed",
  });
  expect(updated.status).toBe(200);
  const stale = await request("owner", "PATCH", "/api/tasks/task_wide_estimate", {
    baseHash: first.body?.editHash,
    description: "stale",
  });
  expect(stale.status).toBe(409);
});

test("C2-board-write: JSON surrogate escapes persist and hash like SQLite text [phase:2] [slice:board-write]", async () => {
  const titles = ["lone-high \uD800", "lone-low \uDC00", "pair \uD83E\uDDEA", "literal \\ud800"];
  const expectedTitles = ["lone-high \uFFFD", "lone-low \uFFFD", "pair 🧪", "literal \\ud800"];
  for (let index = 0; index < titles.length; index += 1) {
    const created = await request<Record<string, unknown>>("owner", "POST", tasksPath, {
      title: titles[index],
      estimateMinutes: 20,
    });
    expect(created.status).toBe(201);
    expect(created.body?.title).toBe(expectedTitles[index]);
    const detail = (await request<Detail>("owner", "GET", `/api/tasks/${created.body?.id}`)).body;
    expect(detail?.task.title).toBe(expectedTitles[index]);
    expect(detail?.task.estimateMinutes).toBe(20);
    expect(detail?.editHash).toBe(
      createHash("sha256")
        .update(JSON.stringify([created.body?.id, expectedTitles[index], "", 20, null]), "utf8")
        .digest("hex"),
    );
  }
});

test("C2-board-write: patch accepts only editable fields and rejects null strings [phase:2] [slice:board-write]", async () => {
  await expectPatch("owner", "/api/tasks/task_seed", { title: "bad", unknown: 1 }, 400);
  await expectPatch("owner", "/api/tasks/task_seed", { title: "bad", status: "done" }, 400);
  await expectPatch("owner", "/api/tasks/task_seed", { title: null }, 400);
  await expectPatch("owner", "/api/tasks/task_seed", { description: null }, 400);
});

test("C2-board-write: concurrent edits with one base hash have one winner [phase:2] [slice:board-write]", async () => {
  const base = (await request<Detail>("owner", "GET", "/api/tasks/task_seed")).body?.editHash;
  const writes = await Promise.all([
    request<Record<string, unknown>>("owner", "PATCH", "/api/tasks/task_seed", {
      baseHash: base,
      title: "first",
    }),
    request<Record<string, unknown>>("writer", "PATCH", "/api/tasks/task_seed", {
      baseHash: base,
      title: "second",
    }),
  ]);
  expect(writes.map((response) => response.status).sort()).toEqual([200, 409]);
  const stored = (await request<Detail>("owner", "GET", "/api/tasks/task_seed")).body;
  expect(stored?.task.title).toBe(writes.find((response) => response.status === 200)?.body?.title);
});

test("C2-board-write: editHash preserves JSON escaping for UTF-8 control text [phase:2] [slice:board-write]", async () => {
  const title = 'Quote " slash \\ line\n nul\u0000 🧪';
  const description = "line\r\n\u0000\u2028 café";
  const current = (await request<Detail>("owner", "GET", "/api/tasks/task_seed")).body;
  const updated = await request("owner", "PATCH", "/api/tasks/task_seed", {
    baseHash: current?.editHash,
    title,
    description,
  });
  expect(updated.status).toBe(200);
  const detail = (await request<Detail>("owner", "GET", "/api/tasks/task_seed")).body;
  expect(detail?.task.title).toBe(title);
  expect(detail?.editHash).toBe(
    createHash("sha256")
      .update(
        JSON.stringify([
          "task_seed",
          title,
          description,
          detail?.task.estimateMinutes,
          detail?.task.assigneeId,
        ]),
        "utf8",
      )
      .digest("hex"),
  );
});

test("C2-board-write: comments persist untrimmed with the author and leave editHash stable [phase:2] [slice:board-write]", async () => {
  await expectPost("reader", "/api/tasks/task_seed/comments", { body: "denied" }, 403);
  await expectPost("stranger", "/api/tasks/task_seed/comments", { body: "denied" }, 404);
  await expectPost("owner", "/api/tasks/task_seed/comments", { body: "" }, 400);
  await expectPost("owner", "/api/tasks/task_seed/comments", { body: "x".repeat(8001) }, 400);
  const before = (await request<Detail>("owner", "GET", "/api/tasks/task_seed")).body;
  const added = await request<Record<string, unknown>>(
    "writer",
    "POST",
    "/api/tasks/task_seed/comments",
    { body: "  hello 🧪  " },
  );
  expect(added.status).toBe(201);
  expect(added.body).toMatchObject({
    taskId: "task_seed",
    authorId: "m_writer",
    body: "  hello 🧪  ",
    author: { handle: "m_writer", displayName: "m_writer", kind: "human" },
  });
  const after = (await request<Detail>("owner", "GET", "/api/tasks/task_seed")).body;
  expect(after?.comments).toContainEqual(added.body);
  expect(after?.editHash).toBe(before?.editHash);
});

async function expectNudge(
  sockets: Awaited<ReturnType<typeof openWs>>[],
  message: Record<string, unknown>,
  label: string,
) {
  for (const socket of sockets)
    expect(
      await until(
        () => socket.frames.find((frame) => JSON.stringify(frame) === JSON.stringify(message)),
        label,
      ),
    ).toEqual(message);
}

test("C2-board-write: task nudges reach granted orgs and avoid unrelated orgs [phase:2] [slice:board-write]", async () => {
  const server = await lazy.get();
  const sockets = await Promise.all([
    openWs(server, `org:${orgIds.main}`, sessions.owner),
    openWs(server, `org:${orgIds.read}`, sessions.reader),
    openWs(server, `org:${orgIds.write}`, sessions.grantee),
    openWs(server, `org:${orgIds.other}`, sessions.stranger),
  ]);
  try {
    const [owner, reader, grantee, unrelated] = sockets;
    const created = await request<Record<string, unknown>>("owner", "POST", tasksPath, {
      title: "Realtime",
    });
    expect(created.status).toBe(201);
    const nudge = { type: "task", projectId, taskId: created.body?.id };
    await expectNudge([owner, reader, grantee], { ...nudge, kind: "created" }, "create task nudge");
    expect(
      (await request("writer", "PATCH", `/api/tasks/${created.body?.id}`, { title: "Updated" }))
        .status,
    ).toBe(200);
    await expectNudge([owner, reader, grantee], { ...nudge, kind: "updated" }, "update task nudge");
    expect(
      (await request("writer", "POST", `/api/tasks/${created.body?.id}/comments`, { body: "note" }))
        .status,
    ).toBe(201);
    await expectNudge(
      [owner, reader, grantee],
      { ...nudge, kind: "commented" },
      "comment task nudge",
    );
    await Bun.sleep(100);
    expect(unrelated.frames).toEqual([]);
  } finally {
    for (const socket of sockets) socket.close();
  }
});
