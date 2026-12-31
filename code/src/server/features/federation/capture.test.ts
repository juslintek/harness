import { expect, test } from "bun:test";
import { flush, loadHlcState } from "./capture";
import { createHlcState } from "./hlc";
import { addTask, freshDb, seedProject } from "./test-kit";

const NOW = 5_000_000_000_000;
const dirtyCount = (db: ReturnType<typeof freshDb>): number =>
  (db.query<{ n: number }, []>("SELECT COUNT(*) AS n FROM fed_dirty").get() as { n: number }).n;

test("a task edit in a shared project is captured and stamped", () => {
  const db = freshDb();
  seedProject(db, { shared: true });
  addTask(db, "t1");
  db.run("UPDATE tasks SET title = 'edited' WHERE id = 't1'");
  const state = createHlcState("inst-a");
  flush(db, state, undefined, NOW);
  const changes = db
    .query<{ table_name: string; op: string; data: string; hlc: string }, []>(
      "SELECT * FROM fed_changes WHERE table_name = 'tasks'",
    )
    .all();
  expect(changes).toHaveLength(1);
  expect(JSON.parse(changes[0]?.data ?? "{}").title).toBe("edited");
  const row = db
    .query<{ hlc: string; origin_instance: string }, []>("SELECT hlc, origin_instance FROM tasks")
    .get();
  expect(row).toEqual({ hlc: changes[0]?.hlc as string, origin_instance: "inst-a" });
  expect(dirtyCount(db)).toBe(0);
  expect(
    db.query<{ value: string }, []>("SELECT value FROM fed_state WHERE key = 'applying'").get()
      ?.value,
  ).toBe("0");
  expect(loadHlcState(db, "inst-a").ms).toBe(NOW);
  db.close();
});

test("the same edit in an unshared project is ignored", () => {
  const db = freshDb();
  seedProject(db, { shared: false });
  addTask(db, "t1");
  db.run("UPDATE tasks SET title = 'edited' WHERE id = 't1'");
  expect(dirtyCount(db)).toBe(0);
  expect(flush(db, createHlcState("inst-a"), undefined, NOW)).toBe(0);
  db.close();
});

test("payload only has allowlisted columns and names the home instance", () => {
  const db = freshDb();
  seedProject(db, { shared: true });
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('m1', 'o1', 'human', 'secret-user', 'bob', 'Bob', 'member', 1)",
  );
  db.run("UPDATE projects SET name = 'Eng2' WHERE id = 'p1'");
  flush(db, createHlcState("inst-a"), undefined, NOW);
  const rows = db
    .query<{ table_name: string; data: string }, []>("SELECT table_name, data FROM fed_changes")
    .all();
  const member = rows.find((r) => r.table_name === "members");
  expect(Object.keys(JSON.parse(member?.data ?? "{}")).sort()).toEqual([
    "display_name",
    "handle",
    "id",
    "kind",
    "org_id",
    "role",
  ]);
  const project = rows.find((r) => r.table_name === "projects");
  expect(JSON.parse(project?.data ?? "{}").home_instance).toBe("inst-a");
  expect(rows.some((r) => r.data?.includes("secret-user"))).toBe(false);
  db.close();
});

test("a delete becomes a del change plus a tombstone", () => {
  const db = freshDb();
  seedProject(db, { shared: true });
  addTask(db, "t1");
  flush(db, createHlcState("inst-a"), undefined, NOW);
  db.run("DELETE FROM tasks WHERE id = 't1'");
  flush(db, createHlcState("inst-a", NOW, 5), undefined, NOW);
  const last = db
    .query<{ op: string; project_id: string }, []>(
      "SELECT op, project_id FROM fed_changes ORDER BY seq DESC LIMIT 1",
    )
    .get();
  expect(last).toEqual({ op: "del", project_id: "p1" });
  expect(db.query("SELECT 1 FROM fed_tombstones WHERE row_id = 't1'").get()).not.toBeNull();
  db.close();
});

test("home tasks introduce only their locally owned member dependencies under the task project", () => {
  using db = freshDb();
  seedProject(db, { shared: false });
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES
      ('peer', 'peer', 'Peer', 1, 'inst-b'), ('outside', 'outside', 'Outside', 1, NULL);
    INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at, origin_instance)
    VALUES
      ('local-holder', 'o1', 'human', 'local-holder-user', 'holder', 'Holder', 'member', 1, NULL),
      ('local-assignee', 'o1', 'human', 'local-assignee-user', 'assignee', 'Assignee', 'member', 1, NULL),
      ('outside-seat', 'outside', 'human', 'outside-user', 'outside', 'Outside', 'member', 1, NULL),
      ('remote-seat', 'peer', 'human', 'remote:remote-seat', 'remote', 'Remote', 'member', 1, 'inst-b');
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('p2', 'o1', 'OTHER', 'Other', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('g1', 'p1', 'peer', 'write', 'u', 1), ('g2', 'p2', 'peer', 'write', 'u', 1);
  `);
  addTask(db, "work");
  addTask(db, "other");
  db.exec(`
    UPDATE tasks SET holder_id = 'local-holder', assignee_id = 'local-assignee' WHERE id = 'work';
    UPDATE tasks SET holder_id = 'remote-seat', assignee_id = 'outside-seat' WHERE id = 'other';
  `);
  const changes = db.query(
    "SELECT project_id, table_name, row_id, op FROM fed_changes WHERE table_name IN ('members', 'tasks') ORDER BY seq",
  );
  const state = createHlcState("inst-a");
  flush(db, state, undefined, NOW);
  expect(changes.all()).toEqual([
    { project_id: "p1", table_name: "members", row_id: "local-assignee", op: "put" },
    { project_id: "p1", table_name: "members", row_id: "local-holder", op: "put" },
    { project_id: "p1", table_name: "tasks", row_id: "work", op: "put" },
    { project_id: "p1", table_name: "tasks", row_id: "other", op: "put" },
  ]);
  expect(db.query("SELECT origin_instance FROM members WHERE id = 'remote-seat'").get()).toEqual({
    origin_instance: "inst-b",
  });

  db.run("UPDATE tasks SET title = 'still held' WHERE id = 'work'");
  expect(flush(db, state, undefined, NOW)).toBe(1);

  db.run(`
    INSERT INTO fed_changes (project_id, table_name, row_id, op, hlc, origin_instance)
    VALUES ('p1', 'members', 'local-holder', 'del', '5000000000000-0000-inst-a', 'inst-a')
  `);
  db.run("UPDATE tasks SET title = 'same holder after feed deletion' WHERE id = 'work'");
  expect(flush(db, state, undefined, NOW)).toBe(2);
  expect(changes.all().slice(-3)).toEqual([
    { project_id: "p1", table_name: "members", row_id: "local-holder", op: "del" },
    { project_id: "p1", table_name: "members", row_id: "local-holder", op: "put" },
    { project_id: "p1", table_name: "tasks", row_id: "work", op: "put" },
  ]);
});

test("the first post by a home member publishes the author before the message only in that project", () => {
  using db = freshDb();
  seedProject(db, { shared: false });
  db.exec(`
    INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
    VALUES ('author', 'o1', 'human', 'local-user', 'author', 'Author', 'member', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('p2', 'o1', 'OTHER', 'Other', 1);
    INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES ('peer', 'peer', 'Peer', 1, 'inst-b');
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('g1', 'p1', 'peer', 'write', 'u', 1), ('g2', 'p2', 'peer', 'read', 'u', 1);
    INSERT INTO channels (id, org_id, kind, name, project_id, created_at) VALUES
      ('project-chat', 'o1', 'project', 'Project', 'p1', 1),
      ('org-chat', 'o1', 'org', 'Organization', NULL, 1);
  `);
  const state = createHlcState("inst-a");
  flush(db, state, undefined, NOW);
  const changes = db.query(
    "SELECT project_id, table_name, row_id FROM fed_changes WHERE table_name IN ('members', 'messages') ORDER BY seq",
  );
  expect(changes.all()).toEqual([]);

  db.exec(`
    INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at) VALUES
      ('private', 'org-chat', NULL, 'author', 'Private', 2),
      ('post', 'project-chat', NULL, 'author', 'Project post', 2);
    INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at)
    VALUES ('reply', 'project-chat', 'post', 'author', 'Reply', 3);
  `);
  expect(flush(db, state, undefined, NOW)).toBe(3);
  expect(changes.all()).toEqual([
    { project_id: "p1", table_name: "members", row_id: "author" },
    { project_id: "p1", table_name: "messages", row_id: "post" },
    { project_id: "p1", table_name: "messages", row_id: "reply" },
  ]);
});
