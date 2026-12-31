import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import type { ProjectMemberView, TaskDetail, TaskView } from "../../src/shared/board";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const actors = [
  "owner",
  "writerOwner",
  "viewer",
  "reader",
  "writer",
  "multi",
  "stranger",
  "admin",
] as const;
type Actor = (typeof actors)[number];
const sessions = {} as Record<Actor, SeededSession>;
const lazy = lazyBoot({ seed: seedBoard });

function seedBoard(db: Database): void {
  for (const actor of actors)
    sessions[actor] = seedSession(db, { admin: actor === "admin", stepUp: true });
  seedMembers(db);
  seedTasks(db);
}

function seedMembers(db: Database): void {
  for (const [id, name] of [
    ["org_owner", "Owner org"],
    ["org_read", "Read org"],
    ["org_write", "Write org"],
    ["org_foreign", "Foreign"],
  ] as const) {
    db.query("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, ?, ?, 1)").run(id, id, name);
  }
  const memberRows = [
    ["m_owner", "org_owner", "owner", "owner", "Owner"],
    ["m_writer", "org_owner", "writerOwner", "member", "Writer"],
    ["m_viewer", "org_owner", "viewer", "viewer", "Viewer"],
    ["m_deleted", "org_owner", "stranger", "member", "Deleted"],
    ["m_reader", "org_read", "reader", "member", "Read writer"],
    ["m_multi_read", "org_read", "multi", "member", "Multi read"],
    ["m_writer_grant", "org_write", "writer", "member", "Granted writer"],
    ["m_multi_write", "org_write", "multi", "member", "Multi writer"],
  ] as const;
  for (const [id, orgId, actor, role, label] of memberRows) {
    db.query(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    ).run(id, orgId, sessions[actor].userId, id, label, role);
  }
  db.query(
    "INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES ('m_agent', 'org_owner', 'agent', 'fixture-agent', 'agent', 'Fixture Agent', 'member', 2)",
  ).run();
  db.query(
    "INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project_main', 'org_owner', 'MAIN', 'Main', 1), ('project_revoke', 'org_owner', 'REVOKE', 'Revoke', 1), ('project_foreign', 'org_foreign', 'OTHER', 'Other', 1), ('project_plus', 'org_owner', 'PLUS', 'Plus', 1)",
  ).run();
  db.query(
    "INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES ('grant_read', 'project_main', 'org_read', 'read', 'm_owner', 1), ('grant_read_revoke', 'project_revoke', 'org_read', 'read', 'm_owner', 2), ('grant_write', 'project_main', 'org_write', 'write', 'm_owner', 3)",
  ).run();
}

type TaskSeed = [
  string,
  string,
  string,
  number | bigint,
  string | null,
  string,
  string,
  string,
  number,
  string | null,
  string | null,
  number | null,
  number | null,
  number,
  number,
];

const taskRows: TaskSeed[] = [
  [
    "task_parent",
    "org_owner",
    "project_main",
    4611686018427387904n,
    null,
    "Parent",
    "café 🧪",
    "todo",
    1,
    "m_writer",
    "m_viewer",
    40,
    35,
    10,
    20,
  ],
  [
    "task_blocker_a",
    "org_owner",
    "project_main",
    4611686018427387901n,
    null,
    "Blocker A",
    "",
    "backlog",
    1,
    null,
    null,
    null,
    null,
    11,
    21,
  ],
  [
    "task_blocker",
    "org_owner",
    "project_main",
    4611686018427387902n,
    null,
    "Blocker",
    "",
    "backlog",
    1,
    null,
    null,
    null,
    null,
    11,
    21,
  ],
  [
    "task_child_b",
    "org_owner",
    "project_main",
    4611686018427387906n,
    "task_parent",
    "Child B",
    "",
    "todo",
    2,
    null,
    null,
    null,
    null,
    12,
    22,
  ],
  [
    "task_child_a",
    "org_owner",
    "project_main",
    4611686018427387905n,
    "task_parent",
    "Child A",
    "",
    "todo",
    2,
    null,
    null,
    null,
    null,
    13,
    23,
  ],
  [
    "foreign_task",
    "org_foreign",
    "project_foreign",
    1,
    null,
    "Foreign",
    "",
    "todo",
    1,
    null,
    null,
    null,
    null,
    14,
    24,
  ],
  [
    "foreign_blocker",
    "org_foreign",
    "project_foreign",
    2,
    null,
    "Foreign blocker",
    "",
    "todo",
    1,
    null,
    null,
    null,
    null,
    14,
    24,
  ],
  [
    "task+plus",
    "org_owner",
    "project_plus",
    1,
    null,
    "Plus ID",
    "",
    "todo",
    1,
    null,
    null,
    null,
    null,
    15,
    25,
  ],
];

function seedTasks(db: Database): void {
  const task = db.query(
    "INSERT INTO tasks (id, org_id, project_id, number, parent_id, title, description, status, rank, assignee_id, holder_id, checked_out_at, estimate_minutes, created_by, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'm_owner', ?, ?)",
  );
  for (const row of taskRows) task.run(...row);
  db.query(
    "INSERT INTO task_deps (task_id, depends_on) VALUES ('task_parent', 'task_blocker'), ('task_parent', 'task_blocker_a'), ('foreign_task', 'foreign_blocker')",
  ).run();
  db.query(
    "INSERT INTO comments (id, task_id, author_id, body, created_at) VALUES ('comment_b', 'task_parent', 'm_owner', '第二', 50), ('comment_a', 'task_parent', 'm_deleted', 'café 🧪', 50)",
  ).run();
  db.query("DELETE FROM members WHERE id = 'm_deleted'").run();
}

afterAll(() => lazy.stop());

async function request<T = unknown>(
  as: Actor | undefined,
  method: string,
  path: string,
  body?: unknown,
): Promise<{ status: number; body: T }> {
  const server = await lazy.get();
  const response = await api(server, as ? sessions[as] : undefined).call(method, path, { body });
  return { status: response.status, body: (await response.json()) as T };
}

test("C2-board-read: project scope and full task views [phase:2] [slice:board]", async () => {
  expect((await request(undefined, "GET", "/api/projects/project_main/tasks")).status).toBe(401);
  expect(
    (await request("stranger", "GET", "/api/projects/project_main/tasks?status=wrong")).status,
  ).toBe(404);
  expect(
    (await request("stranger", "GET", "/api/projects/project_main/tasks?unknown=1")).status,
  ).toBe(404);
  expect((await request("admin", "GET", "/api/projects/project_main/tasks")).status).toBe(404);
  expect((await request("stranger", "GET", "/api/tasks/task_parent")).status).toBe(404);
  expect((await request("owner", "GET", "/api/tasks/missing")).status).toBe(404);
  const all = await request<TaskView[]>("owner", "GET", "/api/projects/project_main/tasks");
  expect(all.status).toBe(200);
  expect(all.body.map((row) => row.id)).toEqual([
    "task_blocker_a",
    "task_blocker",
    "task_parent",
    "task_child_a",
    "task_child_b",
  ]);
  const parent = all.body.find((row) => row.id === "task_parent");
  expect(parent?.number).toBe(Number(4611686018427387904n));
  expect(parent?.orgId).toBe("org_owner");
  expect(parent?.assignee).toEqual({ handle: "m_writer", displayName: "Writer", kind: "human" });
  expect(parent?.holder).toEqual({ handle: "m_viewer", displayName: "Viewer", kind: "human" });
  expect(parent?.description).toBe("café 🧪");
  expect(Object.keys(parent ?? {}).sort()).toEqual([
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
  ]);
});

test("C2-board-read: filters follow scope and reject unknown query fields [phase:2] [slice:board]", async () => {
  const filtered = await request<TaskView[]>(
    "owner",
    "GET",
    "/api/projects/project_main/tasks?status=todo&assigneeId=m_writer",
  );
  expect(filtered.body.map((row) => row.id)).toEqual(["task_parent"]);
  expect(
    (await request("owner", "GET", "/api/projects/project_main/tasks?status=invalid")).status,
  ).toBe(400);
  expect((await request("owner", "GET", "/api/projects/project_main/tasks?unknown=1")).status).toBe(
    400,
  );
  expect(
    (await request("owner", "GET", "/api/projects/project_main/tasks?assigneeId=")).status,
  ).toBe(400);
  expect(
    (await request("viewer", "GET", "/api/projects/project_main/tasks?status=todo")).status,
  ).toBe(200);
  expect((await request("reader", "GET", "/api/projects/project_main/tasks")).status).toBe(200);
  expect((await request("writer", "GET", "/api/projects/project_main/tasks")).status).toBe(200);
});

test("C2-board-read: query decoding and code point limits match Hono [phase:2] [slice:board]", async () => {
  const sixtyFourCodePoints = encodeURIComponent("🧪".repeat(64));
  const sixtyFiveCodePoints = encodeURIComponent("🧪".repeat(65));
  const accepted = await request<TaskView[]>(
    "owner",
    "GET",
    `/api/projects/project_main/tasks?assigneeId=${sixtyFourCodePoints}`,
  );
  expect(accepted.status).toBe(200);
  expect(accepted.body).toEqual([]);
  expect(
    (
      await request(
        "owner",
        "GET",
        `/api/projects/project_main/tasks?assigneeId=${sixtyFiveCodePoints}`,
      )
    ).status,
  ).toBe(400);
  expect(
    (await request<TaskView[]>("owner", "GET", "/api/projects/project_main/tasks?assigneeId=%ZZ"))
      .status,
  ).toBe(200);
  expect(
    (
      await request<TaskView[]>(
        "owner",
        "GET",
        "/api/projects/project_main/tasks?assigneeId=%E0%A4%A2",
      )
    ).status,
  ).toBe(200);
  const decodedDuplicate = await request<TaskView[]>(
    "owner",
    "GET",
    "/api/projects/project_main/tasks?%73tatus=todo&status=invalid",
  );
  expect(decodedDuplicate.status).toBe(200);
  expect(decodedDuplicate.body.every((row) => row.status === "todo")).toBe(true);
});

test("C2-board-read: all query pairs are validated [phase:2] [slice:board]", async () => {
  const lateUnknown = [...Array(32).fill("status=todo"), "unknown=1"].join("&");
  expect(
    (await request("owner", "GET", `/api/projects/project_main/tasks?${lateUnknown}`)).status,
  ).toBe(400);
  const lateInvalidStatus = [...Array(32).fill("assigneeId=x"), "status=invalid"].join("&");
  expect(
    (await request("owner", "GET", `/api/projects/project_main/tasks?${lateInvalidStatus}`)).status,
  ).toBe(400);
});

test("C2-board-read: encoded and literal path IDs decode like Hono [phase:2] [slice:board]", async () => {
  expect((await request("owner", "GET", "/api/projects/%70roject_main/tasks")).status).toBe(200);
  expect((await request("owner", "GET", "/api/tasks/%74ask_parent")).status).toBe(200);
  expect((await request("owner", "GET", "/api/tasks/task+plus")).status).toBe(200);
});

test("C2-board-read: project writers and dependency rows [phase:2] [slice:board]", async () => {
  const members = await request<ProjectMemberView[]>(
    "owner",
    "GET",
    "/api/projects/project_main/members",
  );
  expect(members.status).toBe(200);
  const memberIds = members.body.map((row) => row.id);
  expect(memberIds).toContain("m_owner");
  expect(memberIds).toContain("m_writer");
  expect(memberIds).toContain("m_agent");
  expect(memberIds).toContain("m_writer_grant");
  expect(memberIds).not.toContain("m_viewer");
  expect(memberIds).not.toContain("m_reader");
  expect(memberIds).not.toContain("m_multi_read");
  expect(memberIds).toContain("m_multi_write");
  expect(members.body.find((row) => row.id === "m_writer_grant")).toMatchObject({
    kind: "human",
    orgName: "Write org",
  });
  expect((await request("reader", "GET", "/api/projects/project_main/members")).status).toBe(200);
  expect((await request("owner", "GET", "/api/projects/no-such-project/deps")).status).toBe(404);
  const deps = await request<{ taskId: string; dependsOn: string }[]>(
    "owner",
    "GET",
    "/api/projects/project_main/deps",
  );
  expect(deps.body).toContainEqual({ taskId: "task_parent", dependsOn: "task_blocker" });
  expect(deps.body).toHaveLength(2);
});

test("C2-board-read: detail field shapes and grant revocation [phase:2] [slice:board]", async () => {
  const detail = await request<TaskDetail>("reader", "GET", "/api/tasks/task_parent");
  expect(detail.status).toBe(200);
  expect(detail.body.deps.map((row) => row.id)).toEqual(["task_blocker_a", "task_blocker"]);
  expect(detail.body.subtasks.map((row) => row.id)).toEqual(["task_child_a", "task_child_b"]);
  expect(detail.body.comments.map((row) => row.id)).toEqual(["comment_a", "comment_b"]);
  expect(detail.body.comments[0]).toMatchObject({
    authorId: "m_deleted",
    author: null,
    body: "café 🧪",
  });
  expect(detail.body.comments[1]).toHaveProperty("author", {
    handle: "m_owner",
    displayName: "Owner",
    kind: "human",
  });
  expect(detail.body.subtasks[0]).toMatchObject({
    parentId: "task_parent",
    assigneeId: null,
    assignee: null,
    holderId: null,
    holder: null,
    checkedOutAt: null,
    estimateMinutes: null,
  });

  expect((await request("reader", "GET", "/api/projects/project_revoke/tasks")).status).toBe(200);
  const revoked = await request("owner", "DELETE", "/api/projects/project_revoke/grants", {
    orgId: "org_read",
  });
  expect(revoked.status).toBe(200);
  expect((await request("reader", "GET", "/api/projects/project_revoke/tasks")).status).toBe(404);
});

test("C2-board: dependency writes follow scope and preserve an acyclic graph [phase:2] [slice:board]", async () => {
  const child = "/api/tasks/task_child_a/deps";
  const blocker = { dependsOn: "task_parent" };
  const ok = { status: 200, body: { ok: true } };
  const detail = () => request<TaskDetail>("reader", "GET", "/api/tasks/task_child_a");
  for (const method of ["POST", "DELETE"]) {
    expect((await request(undefined, method, child)).status).toBe(401);
    expect(await request("stranger", method, child)).toEqual({
      status: 404,
      body: { error: "not_found" },
    });
    expect(await request("reader", method, child)).toEqual({
      status: 403,
      body: { error: "forbidden" },
    });
    for (const dependsOn of ["foreign_task", "missing", " task_parent ", "🧪".repeat(64)]) {
      expect(await request("writer", method, child, { dependsOn })).toEqual({
        status: 400,
        body: { error: "invalid dependency" },
      });
    }
    for (const invalid of [{}, { ...blocker, extra: true }, { dependsOn: "🧪".repeat(65) }]) {
      expect(await request("writer", method, child, invalid)).toEqual({
        status: 400,
        body: { error: "invalid body" },
      });
    }
  }

  expect(await request("writer", "POST", child, blocker)).toEqual(ok);
  expect(await request("writer", "POST", child, blocker)).toEqual(ok);
  expect((await detail()).body.deps.map((task) => task.id)).toEqual(["task_parent"]);
  for (const path of [child, "/api/tasks/task_blocker/deps"]) {
    expect(await request("writer", "POST", path, { dependsOn: "task_child_a" })).toEqual({
      status: 400,
      body: { error: "dependency cycle" },
    });
  }
  expect(await request("writer", "DELETE", child, blocker)).toEqual(ok);
  expect(await request("writer", "DELETE", child, blocker)).toEqual(ok);
  expect((await detail()).body.deps).toEqual([]);
});
