import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { LessonView } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/orgs/home/memory/lessons";

function seedMember(db: Database, org: string, role: "member" | "viewer", admin = false) {
  const who = seedSession(db, { admin });
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    [who.userId, org, who.userId, who.userId, org, role],
  );
  return who;
}

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('owned', 'home', 'OWN', 'Owned', 1), ('granted', 'foreign', 'FOR', 'Foreign', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('grant', 'granted', 'home', 'write', 'foreign', 1);
    INSERT INTO tasks
      (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at)
      VALUES ('task-one', 'home', 'owned', 7, 'Fix checkout', '', 'done', 1, 'user', 1, 1),
             ('task-two', 'foreign', 'granted', 8, 'Private checkout', '', 'done', 1, 'user', 1, 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('author', 'home', 'agent', 'fixture', 'writer', 'Writer', 'member', 1),
             ('reviewer', 'home', 'agent', 'fixture', 'reviewer', 'Reviewer', 'member', 1);
    INSERT INTO lessons
      (id, task_id, org_id, project_id, author_id, author_handle, body, scope, type, confidence,
       status, reviewer_id, reason, note_id, created_at, decided_at)
      VALUES
        ('pending-b', 'task-one', 'home', 'owned', NULL, 'former', 'B', 'project', 'lesson', .7,
         'pending', NULL, NULL, NULL, 3, NULL),
        ('pending-a', 'task-one', 'home', NULL, 'author', 'writer', 'A', 'org', 'fact', .2,
         'pending', NULL, NULL, NULL, 3, NULL),
        ('accepted', 'task-one', 'home', 'owned', 'author', 'writer', 'Use the clean checkout.',
         'project', 'lesson', .9, 'accepted', 'reviewer', 'Reviewed', 'note-1', 1, 2),
        ('foreign', 'task-two', 'foreign', 'granted', NULL, 'formerly', 'Secret foreign lesson',
         'project', 'lesson', .8, 'pending', NULL, NULL, NULL, 1, NULL),
        ('granted', 'task-two', 'home', 'granted', NULL, 'formerly', 'Granted project lesson',
         'project', 'lesson', .8, 'pending', NULL, NULL, NULL, 1, NULL),
        ('orphan-project', 'task-one', 'home', 'gone', NULL, 'formerly', 'Deleted project lesson',
         'project', 'lesson', .8, 'rejected', NULL, NULL, NULL, 4, 5);
  `);
  return {
    member: seedMember(db, "home", "member"),
    viewer: seedMember(db, "home", "viewer", true),
    stranger: seedMember(db, "foreign", "member", true),
  };
}

const task = { number: 7, projectId: "owned", title: "Fix checkout" };

const accepted = {
  id: "accepted",
  taskId: "task-one",
  orgId: "home",
  projectId: "owned",
  authorId: "author",
  authorHandle: "writer",
  body: "Use the clean checkout.",
  scope: "project",
  type: "lesson",
  status: "accepted",
  reviewerId: "reviewer",
  reason: "Reviewed",
  noteId: "note-1",
  createdAt: 1,
  decidedAt: 2,
  task,
} as const satisfies LessonView;

async function expectError(client: Api, query: string, status: number, error: string) {
  const response = await client.call("GET", `${path}${query}`);
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-memory-lessons-read [phase:2] [slice:memory] lists own lessons with task metadata and filters", async () => {
  let sessions: ReturnType<typeof seed> | undefined;
  const server = await boot({
    seed(db) {
      sessions = seed(db);
    },
  });
  try {
    if (!sessions) throw new Error("Missing session fixtures");
    const client = api(server, sessions.member);
    await expectError(api(server), "", 401, "unauthorized");
    await expectError(api(server, sessions.stranger), "?status=invalid", 404, "not_found");
    await expectError(api(server, sessions.viewer), "?status=invalid", 403, "forbidden");
    for (const invalid of ["?status=invalid", "?status", "?status=%GG", "?status=pending+"]) {
      await expectError(client, invalid, 400, "invalid query");
    }
    const all = await client.json<LessonView[]>("GET", path);
    expect(all.map((row) => row.id)).toEqual(["accepted", "pending-a", "pending-b"]);
    expect(all[0]).toEqual(accepted);
    expect(all[1]).toEqual({
      ...accepted,
      id: "pending-a",
      projectId: null,
      scope: "org",
      body: "A",
      status: "pending",
      reviewerId: null,
      reason: null,
      noteId: null,
      createdAt: 3,
      decidedAt: null,
    });
    expect(all[2]?.authorId).toBeNull();
    expect(all[2]?.authorHandle).toBe("former");
    expect(await client.json("GET", `${path}?%73tatus=%70ending&status=accepted`)).toEqual(
      all.slice(1),
    );
    expect(await client.json("GET", `${path}?status=accepted`)).toEqual([accepted]);
    expect(await client.json("GET", `${path}?status=rejected`)).toEqual([]);
  } finally {
    await server.stop();
  }
});
