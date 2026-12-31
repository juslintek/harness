import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { lazyBoot } from "../kit/server";

const bearer = crypto.randomUUID();

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id,slug,name,created_at) VALUES ('home','home','Home',1);
    INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at) VALUES
      ('lead','home','agent','unlinked','lead','Lead','member',1),
      ('dev','home','agent','unlinked','dev','Developer','member',1),
      ('peer','home','agent','unlinked','peer','Peer','member',1);
    INSERT INTO positions (id,org_id,title,member_id,is_manager,created_at)
      VALUES ('lead-position','home','Lead','lead',0,1);
    INSERT INTO positions (id,org_id,title,member_id,reports_to,created_at)
      VALUES ('dev-position','home','Developer','dev','lead-position',1);
    INSERT INTO projects (id,org_id,key,name,created_at)
      VALUES ('project','home','HOME','Project',1);
    INSERT INTO tasks
      (id,org_id,project_id,number,title,status,rank,holder_id,created_by,created_at,updated_at)
      VALUES
        ('normal','home','project',1,'Normal','backlog',1,NULL,'lead',1,1),
        ('held','home','project',2,'Held','todo',2,'peer','lead',1,1),
        ('rollback','home','project',3,'Rollback','backlog',3,NULL,'lead',1,1),
        ('retry','home','project',4,'Retry','backlog',4,NULL,'lead',1,1);
    CREATE TRIGGER reject_fixture_move BEFORE UPDATE ON tasks
      WHEN OLD.id = 'rollback'
      BEGIN SELECT RAISE(ABORT, 'fixture parent move failed'); END;
  `);
  db.run(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,'fixture','[\"board\"]',1,'lead','home')",
    [new Bun.CryptoHasher("sha256").update(bearer).digest("hex")],
  );
}

const server = lazyBoot({ seed });
afterAll(() => server.stop());

async function delegate(args: {
  task: number;
  to: string;
  title: string;
  estimateMinutes?: number;
}) {
  const { port } = await server.get();
  const response = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${bearer}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "task_delegate", arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

test("C2-mcp-task-delegate: an unflagged manager can delegate only to a report [phase:2] [slice:mcp]", async () => {
  const args = { task: 1, title: "Write the endpoint", estimateMinutes: 90 };
  expect(await delegate({ ...args, to: "peer" })).toEqual({
    isError: true,
    content: [{ type: "text", text: "@peer is not one of your reports" }],
  });
  const result = await delegate({ ...args, to: "@dev" });
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  const children = db
    .query(
      `SELECT t.number, t.assignee_id, t.title, t.status, t.estimate_minutes,
              e.kind, e.minutes, e.source, e.by_member
       FROM tasks t LEFT JOIN task_estimates e ON e.task_id = t.id
       WHERE t.parent_id = 'normal'`,
    )
    .all();
  expect(children).toEqual([
    {
      number: expect.any(Number),
      assignee_id: "dev",
      title: args.title,
      status: "backlog",
      estimate_minutes: 90,
      kind: "planner",
      minutes: 90,
      source: "agent",
      by_member: "lead",
    },
  ]);
  const number = (children[0] as { number: number } | undefined)?.number;
  expect(result).toEqual({ content: [{ type: "text", text: `#${number}` }] });
  expect(db.query("SELECT status, holder_id FROM tasks WHERE id = 'normal'").get()).toEqual({
    status: "in_progress",
    holder_id: "lead",
  });
  expect(
    db
      .query(
        `SELECT m.author_id FROM messages m JOIN channels c ON c.id = m.channel_id
         WHERE c.project_id = 'project' AND m.body = ?`,
      )
      .all(`@dev: #${number} ${args.title}`),
  ).toEqual([{ author_id: "lead" }]);
});

test("C2-mcp-task-delegate: a held parent retains the delegated child [phase:2] [slice:mcp]", async () => {
  const result = await delegate({ task: 2, to: "dev", title: "Build the fixture" });
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  const child = db
    .query<{ number: number; assignee_id: string }, []>(
      "SELECT number, assignee_id FROM tasks WHERE parent_id = 'held'",
    )
    .get();
  expect(child).toEqual({ number: expect.any(Number), assignee_id: "dev" });
  expect(result).toEqual({
    content: [{ type: "text", text: `#${child?.number} (the parent stays todo: held)` }],
  });
  expect(db.query("SELECT status, holder_id FROM tasks WHERE id = 'held'").get()).toEqual({
    status: "todo",
    holder_id: "peer",
  });
});

test("C2-mcp-task-delegate: a thrown parent move rolls back task, estimate and announcement [phase:2] [slice:mcp]", async () => {
  const title = "This write must roll back";
  expect(await delegate({ task: 3, to: "dev", title, estimateMinutes: 30 })).toMatchObject({
    isError: true,
  });
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  expect(db.query("SELECT status, holder_id FROM tasks WHERE id = 'rollback'").get()).toEqual({
    status: "backlog",
    holder_id: null,
  });
  expect(db.query("SELECT id FROM tasks WHERE parent_id = 'rollback'").all()).toEqual([]);
  expect(db.query("SELECT id FROM task_estimates WHERE minutes = 30").all()).toEqual([]);
  expect(db.query("SELECT id FROM messages WHERE body LIKE ?").all(`%${title}%`)).toEqual([]);
});

test("C2-mcp-task-delegate: a failed announcement allows a clean retry [phase:2] [slice:mcp]", async () => {
  const title = "Publish just once";
  const args = { task: 4, to: "dev", title, estimateMinutes: 45 };
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"));
  db.exec(`
    CREATE TRIGGER reject_fixture_announcement BEFORE INSERT ON messages
      WHEN NEW.body LIKE '%Publish just once'
      BEGIN SELECT RAISE(ABORT, 'fixture announcement failed'); END;
  `);
  try {
    expect(await delegate(args)).toMatchObject({ isError: true });
    expect(db.query("SELECT status, holder_id FROM tasks WHERE id = 'retry'").get()).toEqual({
      status: "backlog",
      holder_id: null,
    });
    expect(db.query("SELECT id FROM tasks WHERE parent_id = 'retry'").all()).toEqual([]);
    expect(db.query("SELECT id FROM task_estimates WHERE minutes = 45").all()).toEqual([]);
  } finally {
    db.exec("DROP TRIGGER reject_fixture_announcement");
  }

  expect(await delegate(args)).not.toHaveProperty("isError");
  expect(db.query("SELECT id FROM tasks WHERE parent_id = 'retry'").all()).toHaveLength(1);
  expect(db.query("SELECT id FROM task_estimates WHERE minutes = 45").all()).toHaveLength(1);
  expect(db.query("SELECT id FROM messages WHERE body LIKE ?").all(`%${title}%`)).toHaveLength(1);
});
