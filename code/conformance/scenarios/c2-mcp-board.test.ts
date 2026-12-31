import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import type { TaskDetail } from "../../src/shared/board";
import { api, openWs, until } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { boot, lazyBoot } from "../kit/server";

const homeOrgId = "00000000-0000-7000-8000-000000000001";
const token = crypto.randomUUID();
const unboundToken = crypto.randomUUID();
const limitedToken = crypto.randomUUID();
function seedBoard(db: Database) {
  db.exec(`
      INSERT INTO orgs (id, slug, name, created_at)
      VALUES ('${homeOrgId}', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 2);
      INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('reader', '${homeOrgId}', 'agent', 'reader-agent', 'reader', 'Reader', 'member', 1),
             ('writer', 'foreign', 'agent', 'writer-agent', 'writer', 'Writer', 'member', 2);
      INSERT INTO projects (id, org_id, key, name, created_at)
      VALUES ('local', '${homeOrgId}', 'WORK', 'Local', 1), ('shared', 'foreign', 'WORK', 'Shared', 2),
             ('private', 'foreign', 'PRIVATE', 'Private', 3),
             ('aliases', '${homeOrgId}', 'shared', 'Aliases', 4);
      INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('shared-read', 'shared', '${homeOrgId}', 'read', 'writer', 1);
      INSERT INTO tasks
        (id, org_id, project_id, number, title, status, rank, assignee_id, holder_id, estimate_minutes, created_by, created_at, updated_at)
      VALUES ('mine', '${homeOrgId}', 'local', 1, 'Mine', 'todo', 2, 'reader', 'reader', 30, 'reader', 1, 1),
             ('first', '${homeOrgId}', 'local', 2, 'First', 'todo', 1, NULL, NULL, NULL, 'reader', 1, 1),
             ('visible', 'foreign', 'shared', 1, 'Shared', 'done', 1, 'writer', NULL, NULL, 'writer', 1, 1),
             ('hidden', 'foreign', 'private', 2, 'Private', 'todo', 1, NULL, NULL, NULL, 'writer', 1, 1);
    `);
  const insertToken = db.query(
    "INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id) VALUES (?, ?, ?, ?, ?, ?)",
  );
  for (const [bearer, scopes, member, org] of [
    [token, '["board"]', "reader", homeOrgId],
    [unboundToken, '["board"]', null, null],
    [limitedToken, '["report"]', "reader", homeOrgId],
  ] as const) {
    insertToken.run(
      new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
      bearer,
      scopes,
      Date.now(),
      member,
      org,
    );
  }
}
const lazy = lazyBoot({ seed: seedBoard });
const subtaskId = Bun.randomUUIDv7();
const taskFixture = lazyBoot({
  seed: (db) => {
    seedBoard(db);
    db.exec(`
      INSERT INTO orgs (id, slug, name, created_at) VALUES ('partner', 'partner', 'Partner', 3);
      INSERT INTO projects (id, org_id, key, name, created_at)
      VALUES ('partner-work', 'partner', 'WORK', 'Partner Work', 5);
      INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('partner-read', 'partner-work', '${homeOrgId}', 'read', 'writer', 1);
      INSERT INTO tasks
        (id, org_id, project_id, number, parent_id, title, status, rank, created_by, created_at, updated_at)
      VALUES ('foreign-five', 'foreign', 'shared', 5, NULL, 'Foreign Five', 'todo', 3, 'writer', 1, 1),
             ('partner-five', 'partner', 'partner-work', 5, NULL, 'Partner Five', 'todo', 3, 'writer', 1, 1);
      UPDATE tasks SET description = 'Read the board' WHERE id = 'mine';
      INSERT INTO task_deps (task_id, depends_on) VALUES ('mine', 'first');
      INSERT INTO comments (id, task_id, author_id, body, created_at)
      VALUES ('first-comment', 'mine', 'reader', 'Ready', 2),
             ('second-comment', 'mine', NULL, 'Reassigned', 3);
      INSERT INTO task_triage
        (task_id, difficulty, task_type, specialty, size, source, detail, created_at)
      VALUES ('mine', 'medium', 'bugfix', NULL, 's', 'laya', '{}', 1);
      INSERT INTO task_estimates (id, task_id, kind, minutes, source, rationale, created_at)
      VALUES ('past-estimate', 'mine', 'planner', 30, 'agent', NULL, 1),
             ('new-estimate', 'mine', 'reviewer', 45, 'human', 'Touches migration', 1);
    `);
    db.run(
      `INSERT INTO tasks
        (id, org_id, project_id, number, parent_id, title, status, rank, created_by, created_at, updated_at)
       VALUES (?, '${homeOrgId}', 'local', 3, 'mine', 'Child', 'blocked', 3, 'reader', 1, 1)`,
      [subtaskId],
    );
  },
});
afterAll(() => lazy.stop());
afterAll(() => taskFixture.stop());

async function call(port: number, name: string, args: Record<string, unknown>, bearer: string) {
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
      params: { name, arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

async function list(args: Record<string, unknown> = {}, bearer = token) {
  const { port } = await lazy.get();
  return call(port, "board_list", args, bearer);
}

const reply = (value: unknown) => ({ content: [{ type: "text", text: JSON.stringify(value) }] });
const denied = (text: string) => ({ content: [{ type: "text", text }], isError: true });

test("C2-mcp-board: project visibility, filters, pagination and validation [phase:2] [slice:mcp] [focus:1]", async () => {
  const first = {
    id: "first",
    number: 2,
    title: "First",
    status: "todo",
    assignee: null,
    holder: null,
    estimateMinutes: null,
  };
  const mine = {
    id: "mine",
    number: 1,
    title: "Mine",
    status: "todo",
    assignee: "reader",
    holder: "reader",
    estimateMinutes: 30,
  };
  const shared = {
    id: "visible",
    number: 1,
    title: "Shared",
    status: "done",
    assignee: "writer",
    holder: null,
    estimateMinutes: null,
  };
  expect(await list({ limit: 1 })).toEqual(reply({ tasks: [first], next: 1 }));
  expect(await list({ cursor: 1, limit: 2 })).toEqual(reply({ tasks: [mine, shared] }));
  expect(await list({ cursor: Number.MAX_SAFE_INTEGER })).toEqual(reply({ tasks: [] }));
  expect(await list({ mine: true, status: "todo", extra: "ignored" })).toEqual(
    reply({ tasks: [mine] }),
  );
  expect(await list({ status: "done" })).toEqual(reply({ tasks: [shared] }));
  expect(await list({ project: "shared" })).toEqual(reply({ tasks: [shared] }));
  expect(await list({ project: "WORK" })).toEqual(
    denied("project key WORK matches more than one project, use the project id"),
  );
  for (const project of ["private", "PRIVATE"]) {
    expect(await list({ project })).toEqual(denied(`project not found: ${project}`));
  }
  expect(await list({}, unboundToken)).toEqual(denied("token has no member"));
  expect(await list({}, limitedToken)).toEqual(denied("token lacks board scope"));
  expect(
    await list({ project: 1, status: "unknown", mine: null, cursor: -1, limit: 201 }, limitedToken),
  ).toEqual(
    denied(
      'MCP error -32602: Input validation error: Invalid arguments for tool board_list: Invalid input: expected string, received number at project\nInvalid option: expected one of "backlog"|"todo"|"in_progress"|"in_review"|"done"|"blocked"|"cancelled" at status\nInvalid input: expected boolean, received null at mine\nToo small: expected number to be >=0 at cursor\nToo big: expected number to be <=200 at limit',
    ),
  );
});

const childTask = {
  id: subtaskId,
  number: 3,
  title: "Child",
  status: "blocked",
  assignee: null,
  holder: null,
  estimateMinutes: null,
};
const mineDetail = reply({
  id: "mine",
  number: 1,
  title: "Mine",
  status: "todo",
  assignee: "reader",
  holder: "reader",
  estimateMinutes: 30,
  triage: { difficulty: "medium", type: "bugfix", specialty: null, size: "s" },
  prior: "60 min",
  estimates: [
    { kind: "planner", minutes: 30, source: "agent", rationale: null },
    { kind: "reviewer", minutes: 45, source: "human", rationale: "Touches migration" },
  ],
  description: "Read the board",
  deps: [
    {
      id: "first",
      number: 2,
      title: "First",
      status: "todo",
      assignee: null,
      holder: null,
      estimateMinutes: null,
    },
  ],
  subtasks: [childTask],
  comments: [
    { author: "reader", body: "Ready", created_at: 2 },
    { author: null, body: "Reassigned", created_at: 3 },
  ],
});
const partnerDetail = reply({
  id: "partner-five",
  number: 5,
  title: "Partner Five",
  status: "todo",
  assignee: null,
  holder: null,
  estimateMinutes: null,
  estimates: [],
  description: "",
  deps: [],
  subtasks: [],
  comments: [],
});

test("C2-mcp-task-get: task reference, fields and revocation [phase:2] [slice:mcp]", async () => {
  const { port, home } = await taskFixture.get();
  const get = (task: unknown, bearer = token) => call(port, "task_get", { task }, bearer);
  expect(await get(1)).toEqual(mineDetail);
  expect(await get("001")).toEqual(mineDetail);
  expect(await get(subtaskId)).toEqual(
    reply({ ...childTask, estimates: [], description: "", deps: [], subtasks: [], comments: [] }),
  );
  expect(await get("hidden")).toEqual(denied("task not found: hidden"));
  expect(await get("partner-five")).toEqual(partnerDetail);
  expect(await get("005")).toEqual(denied("task #5 exists in more than one org, use the task id"));
  expect(await get("mine", unboundToken)).toEqual(denied("token has no member"));
  expect(await get("mine", limitedToken)).toEqual(denied("token lacks board scope"));
  for (const invalid of [undefined, null, 2.5]) {
    expect(await get(invalid, limitedToken)).toEqual(
      denied(
        "MCP error -32602: Input validation error: Invalid arguments for tool task_get: Invalid input at task",
      ),
    );
  }
  const db = openSeedDb(join(home, "harness.db"));
  try {
    db.run("DELETE FROM grants WHERE id = 'shared-read'");
  } finally {
    db.close();
  }
  expect(await get("foreign-five")).toEqual(denied("task not found: foreign-five"));
  expect(await get(5)).toEqual(partnerDetail);
});

function seedCommentBoard(db: Database, session: SeededSession): void {
  seedBoard(db);
  db.query(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('owner', ?, 'human', ?, 'owner', 'Owner', 'owner', 1)",
  ).run(homeOrgId, session.userId);
  db.exec(`
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
    VALUES ('helper', '${homeOrgId}', 'agent', 'helper', 'helper', 'Helper', 'member', 1);
    UPDATE tasks SET assignee_id = 'helper', holder_id = 'helper' WHERE id = 'mine';
    UPDATE tasks SET number = 9 WHERE id = 'visible';
    INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
    VALUES ('helper-cap', 'agent', 'helper', 'heartbeat.maxRunsPerHour', '1', 'owner', 1);
    CREATE TRIGGER reject_fixture_comment BEFORE INSERT ON comments
    WHEN NEW.body = 'fixture rollback' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;
  `);
  db.query(
    "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('prior-run', 'helper', 'assignment', 'done', 'run-prior', 1, ?)",
  ).run(Date.now());
}

function commentAt(port: number) {
  return (task: unknown, body: unknown, bearer = token) =>
    call(port, "task_comment", { task, body }, bearer);
}

async function checkCommentRefusals(comment: ReturnType<typeof commentAt>, longest: string) {
  expect(await comment("mine", "scope refusal", limitedToken)).toEqual(
    denied("token lacks board scope"),
  );
  expect(await comment("mine", "unbound refusal", unboundToken)).toEqual(
    denied("token has no member"),
  );
  for (const task of ["visible", "009", "hidden"]) {
    expect(await comment(task, "access refusal")).toEqual(denied(`task not found: ${task}`));
  }
  expect(await comment(undefined, null, limitedToken)).toEqual(
    denied(
      "MCP error -32602: Input validation error: Invalid arguments for tool task_comment: Invalid input at task\nInvalid input: expected string, received null at body",
    ),
  );
  for (const task of [Number.MAX_SAFE_INTEGER + 1, 10 ** 19]) {
    expect(await comment(task, "")).toEqual(
      denied(
        "MCP error -32602: Input validation error: Invalid arguments for tool task_comment: Too big: expected int to be <=9007199254740991 at task\nToo small: expected string to have >=1 characters at body",
      ),
    );
  }

  expect(await comment("mine", `${longest}🚀`)).toEqual(
    denied(
      "MCP error -32602: Input validation error: Invalid arguments for tool task_comment: Too big: expected string to have <=8000 characters at body",
    ),
  );
  expect(await comment("mine", "fixture rollback")).toEqual(denied("internal error"));
}

test("C2-mcp-task-comment: storage, write scope and committed effects [phase:2] [slice:mcp]", async () => {
  let session: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      session = seedSession(db);
      seedCommentBoard(db, session);
    },
  });
  const comment = commentAt(server.port);
  const body = " 🚀 Review ready. ";
  const longest = "🚀".repeat(8000);
  const updated = { content: [{ type: "text", text: "ok" }] };
  try {
    if (!session) throw new Error("comment fixture session was not seeded");
    const socket = await openWs(server, `org:${homeOrgId}`, session);
    try {
      await checkCommentRefusals(comment, longest);
      expect(await comment("001", body)).toEqual(updated);
      expect(await comment("first", longest)).toEqual(updated);
      const detail = await call(server.port, "task_get", { task: 1 }, token);
      expect(JSON.parse(detail.content[0].text).comments).toEqual([
        { author: "reader", body, created_at: expect.any(Number) },
      ]);
      const http = await api(server, session).json<TaskDetail>("GET", "/api/tasks/mine");
      expect(http.comments.map((comment) => [comment.authorId, comment.body])).toEqual([
        ["reader", body],
      ]);

      await until(() => socket.frames.length >= 2, "committed task comment nudges");
      expect(socket.frames).toEqual([
        { type: "task", projectId: "local", taskId: "mine", kind: "commented" },
        { type: "task", projectId: "local", taskId: "first", kind: "commented" },
      ]);
      const db = openSeedDb(join(server.home, "harness.db"));
      try {
        expect(
          db.query("SELECT task_id, author_id, body FROM comments ORDER BY task_id").all(),
        ).toEqual([
          { task_id: "first", author_id: "reader", body: longest },
          { task_id: "mine", author_id: "reader", body },
        ]);
        expect(
          db
            .query(
              "SELECT member_id, task_id, caused_by, status FROM wakeups WHERE reason = 'comment'",
            )
            .all(),
        ).toEqual([
          { member_id: "helper", task_id: "mine", caused_by: "reader", status: "skipped" },
        ]);
      } finally {
        db.close();
      }
    } finally {
      socket.close();
    }
  } finally {
    await server.stop();
  }
});

test("C2-mcp-task-depend: same-project writes, retries and refusals [phase:2] [slice:mcp]", async () => {
  const server = await boot({
    seed(db) {
      seedBoard(db);
      db.exec(`
        INSERT INTO tasks
          (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
        VALUES ('third', '${homeOrgId}', 'local', 3, 'Third', 'todo', 3, 'reader', 1, 1),
               ('elsewhere', '${homeOrgId}', 'aliases', 4, 'Elsewhere', 'todo', 1, 'reader', 1, 1),
               ('read-only', 'foreign', 'shared', 3, 'Read Only', 'todo', 2, 'writer', 1, 1);
      `);
    },
  });
  const depend = (task: unknown, dependsOn: unknown, bearer = token) =>
    call(server.port, "task_depend", { task, dependsOn }, bearer);
  const ok = { content: [{ type: "text", text: "ok" }] };
  try {
    expect(await depend(undefined, 2.5, limitedToken)).toEqual(
      denied(
        "MCP error -32602: Input validation error: Invalid arguments for tool task_depend: Invalid input at task\nInvalid input at dependsOn",
      ),
    );
    expect(await depend("mine", "third", limitedToken)).toEqual(denied("token lacks board scope"));
    expect(await depend("mine", "third", unboundToken)).toEqual(denied("token has no member"));
    for (const task of ["visible", "hidden"]) {
      expect(await depend(task, "mine")).toEqual(denied(`task not found: ${task}`));
      expect(await depend("mine", task)).toEqual(denied(`task not found: ${task}`));
    }
    expect(await depend("visible", "read-only")).toEqual(denied("task not found: visible"));
    expect(await depend(1, 4)).toEqual(denied("dependency must be in the same project"));
    expect(await depend(1, "002")).toEqual(ok);
    expect(await depend("mine", "first")).toEqual(ok);
    expect(await depend(2, 3)).toEqual(ok);
    expect(await depend(3, 1)).toEqual(denied("dependency cycle"));
    expect(await depend("third", "third")).toEqual(denied("dependency cycle"));

    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      expect(db.query("SELECT task_id, depends_on FROM task_deps ORDER BY task_id").all()).toEqual([
        { task_id: "first", depends_on: "third" },
        { task_id: "mine", depends_on: "first" },
      ]);
    } finally {
      db.close();
    }
  } finally {
    await server.stop();
  }
});

function seedUpdateBoard(db: Database, session: SeededSession, viewerToken: string): void {
  seedBoard(db);
  db.query(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('owner', ?, 'human', ?, 'owner', 'Owner', 'owner', 1)",
  ).run(homeOrgId, session.userId);
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('unrelated', 'unrelated', 'Unrelated', 3);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
    VALUES ('viewer', '${homeOrgId}', 'agent', 'viewer-agent', 'viewer', 'Viewer', 'viewer', 3),
           ('other-reader', 'foreign', 'agent', 'other-agent', 'reader', 'Other Reader', 'member', 4),
           ('unrelated-member', 'unrelated', 'agent', 'unrelated-agent', 'unrelated', 'Unrelated', 'member', 5);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
    VALUES ('local-write', 'local', 'foreign', 'write', 'reader', 1);
    INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
    VALUES ('writer-cap', 'agent', 'writer', 'heartbeat.maxRunsPerHour', '1', 'owner', 1);
    CREATE TRIGGER reject_fixture_update BEFORE UPDATE OF title ON tasks
    WHEN NEW.title = 'fixture rollback' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;
  `);
  db.query(
    "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('prior-run', 'writer', 'assignment', 'done', 'run-prior', 1, ?)",
  ).run(Date.now());
  db.run(
    "INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id) VALUES (?, ?, ?, ?, ?, ?)",
    [
      new Bun.CryptoHasher("sha256").update(viewerToken).digest("hex"),
      viewerToken,
      '["board"]',
      Date.now(),
      "viewer",
      homeOrgId,
    ],
  );
}

const updateTitle = "🐾".repeat(200);
const updateDescription = "🐾".repeat(20000);

const input = { project: "local", title: "Planned child", parent: 1, assignee: "@writer" };

function createAt(port: number) {
  return (args: Record<string, unknown>, bearer = token) => call(port, "task_create", args, bearer);
}

async function checkCreateRefusals(create: ReturnType<typeof createAt>) {
  expect(await create({}, limitedToken)).toEqual(
    denied(
      "MCP error -32602: Input validation error: Invalid arguments for tool task_create: Invalid input: expected string, received undefined at project\nInvalid input: expected string, received undefined at title",
    ),
  );
  expect(await create(input, limitedToken)).toEqual(denied("token lacks board scope"));
  expect(await create(input, unboundToken)).toEqual(denied("token has no member"));
  expect(await create({ ...input, project: "private" })).toEqual(
    denied("project not found: private"),
  );
  expect(await create({ ...input, project: "WORK" })).toEqual(
    denied("project key WORK matches more than one project, use the project id"),
  );
  expect(await create({ ...input, project: "shared" })).toEqual(
    denied("no write access to this project"),
  );
  expect(await create({ project: "aliases", title: "Wrong project", parent: 1 })).toEqual(
    denied("parent must be in the project"),
  );
  expect(await create({ ...input, assignee: "viewer" })).toEqual(
    denied("@viewer cannot work on this project"),
  );
  expect(await create({ ...input, assignee: "unrelated" })).toEqual(denied("no member @unrelated"));
}

function checkCreationRows(db: Database, id: string) {
  expect(
    db.query("SELECT parent_id, assignee_id, description FROM tasks WHERE id = ?").get(id),
  ).toEqual({
    parent_id: "mine",
    assignee_id: "writer",
    description: "Fixture work",
  });
  expect(
    db
      .query(
        "SELECT kind, minutes, source, by_member, rationale FROM task_estimates WHERE task_id = ?",
      )
      .get(id),
  ).toEqual({
    kind: "planner",
    minutes: 60,
    source: "agent",
    by_member: "reader",
    rationale: null,
  });
  expect(
    db
      .query("SELECT reason, status FROM wakeups WHERE task_id = ? AND member_id = 'writer'")
      .get(id),
  ).toEqual({
    reason: "assignment",
    status: "skipped",
  });
}

async function checkCreateCommit(
  server: Awaited<ReturnType<typeof boot>>,
  owner: SeededSession,
  create: ReturnType<typeof createAt>,
) {
  const socket = await openWs(server, `org:${homeOrgId}`, owner);
  const db = openSeedDb(join(server.home, "harness.db"));
  try {
    expect(await create({ ...input, title: "Rolled back", estimateMinutes: 999 })).toEqual(
      denied("internal error"),
    );
    expect(db.query("SELECT id FROM tasks WHERE title = 'Rolled back'").get()).toBeNull();
    const result = await create({ ...input, estimateMinutes: 60, description: "Fixture work" });
    const created = JSON.parse(result.content[0].text);
    expect(created).toEqual({
      id: expect.any(String),
      number: 3,
      title: input.title,
      status: "backlog",
      assignee: "writer",
      holder: null,
      estimateMinutes: 60,
    });
    checkCreationRows(db, created.id);
    await until(
      () => db.query("SELECT task_id FROM task_triage WHERE task_id = ?").get(created.id),
      "committed task triage",
    );
    await until(() => socket.frames.length > 0, "committed creation event");
    expect(socket.frames).toEqual([
      { type: "task", projectId: "local", taskId: created.id, kind: "created" },
    ]);
  } finally {
    db.close();
    socket.close();
  }
}

test("C2-mcp-task-create: scoped creation commits the estimate before task effects [phase:2] [slice:mcp]", async () => {
  let owner: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      owner = seedSession(db);
      seedUpdateBoard(db, owner, crypto.randomUUID());
      db.exec(`
        CREATE TRIGGER reject_create_estimate BEFORE INSERT ON task_estimates
        WHEN NEW.minutes = 999 BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;
      `);
    },
  });
  try {
    if (!owner) throw new Error("fixture owner was not seeded");
    const create = createAt(server.port);
    await checkCreateRefusals(create);
    await checkCreateCommit(server, owner, create);
  } finally {
    await server.stop();
  }
});

function updateAt(port: number) {
  return (args: Record<string, unknown>, bearer: string = token) =>
    call(port, "task_update", args, bearer);
}

function transitionTools(port: number) {
  const checkout = (task: unknown, bearer = token) => call(port, "task_checkout", { task }, bearer);
  const release = (task: unknown) => call(port, "task_release", { task }, token);
  const move = (task: unknown, to: unknown) => call(port, "task_move", { task, to }, token);
  return { checkout, release, move };
}

async function checkTransitionRefusals({
  checkout,
  release,
  move,
}: ReturnType<typeof transitionTools>) {
  expect(await checkout(undefined, limitedToken)).toEqual(
    denied(
      "MCP error -32602: Input validation error: Invalid arguments for tool task_checkout: Invalid input at task",
    ),
  );
  expect(await checkout(1, limitedToken)).toEqual(denied("token lacks board scope"));
  expect(await checkout(1, unboundToken)).toEqual(denied("token has no member"));
  expect(await checkout("visible")).toEqual(denied("task not found: visible"));
  expect(await move("mine", "finished")).toEqual(
    denied(
      'MCP error -32602: Input validation error: Invalid arguments for tool task_move: Invalid option: expected one of "backlog"|"todo"|"in_progress"|"in_review"|"done"|"blocked"|"cancelled" at to',
    ),
  );
  expect(await checkout("mine")).toEqual(denied("deps_open: open tasks #2"));
  expect(await move("mine", "done")).toEqual(denied("children_open: open tasks #3"));
  expect(await move("held", "done")).toEqual(denied("held by @writer"));
  expect(await release("first")).toEqual(denied("held by @unknown"));
  const unavailable = denied("home instance is unavailable, nothing was changed");
  expect(await move("remote-empty", "in_progress")).toEqual(unavailable);
  expect(await move("remote-mine", "done")).toEqual(unavailable);
}

test("C2-mcp-board-transitions: claims, releases and moves share the board rules [phase:2] [slice:mcp]", async () => {
  let owner: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      owner = seedSession(db);
      seedUpdateBoard(db, owner, crypto.randomUUID());
      db.exec(`
        INSERT INTO projects (id, org_id, key, name, created_at, home_instance)
        VALUES ('mirror', '${homeOrgId}', 'MIRROR', 'Mirror', 6, 'unavailable-home');
        INSERT INTO task_deps (task_id, depends_on) VALUES ('mine', 'first');
        INSERT INTO tasks
          (id, org_id, project_id, number, title, status, rank, parent_id, holder_id, created_by, created_at, updated_at)
        VALUES ('child-open', '${homeOrgId}', 'local', 3, 'Open child', 'todo', 3, 'mine', NULL, 'reader', 1, 1),
               ('held', '${homeOrgId}', 'local', 4, 'Held elsewhere', 'in_progress', 1, NULL, 'writer', 'reader', 1, 1),
               ('remote-empty', '${homeOrgId}', 'mirror', 5, 'Remote task', 'todo', 1, NULL, NULL, 'reader', 1, 1),
               ('remote-mine', '${homeOrgId}', 'mirror', 6, 'Remote held', 'in_progress', 1, NULL, 'reader', 'reader', 1, 1);
        UPDATE tasks SET checked_out_at = 1 WHERE id = 'remote-mine';
      `);
    },
  });
  try {
    if (!owner) throw new Error("fixture owner was not seeded");
    const tools = transitionTools(server.port);
    const { checkout, release, move } = tools;
    await checkTransitionRefusals(tools);
    const socket = await openWs(server, `org:${homeOrgId}`, owner);
    try {
      const read = async (result: ReturnType<typeof checkout>) =>
        JSON.parse((await result).content[0].text);
      expect(await read(move("first", "done"))).toMatchObject({
        id: "first",
        status: "done",
        holder: null,
      });
      expect(await checkout("first")).toEqual(denied("task not found or already closed"));
      expect(await read(checkout(1))).toMatchObject({
        id: "mine",
        status: "in_progress",
        holder: "reader",
      });
      expect(await read(release("mine"))).toMatchObject({
        id: "mine",
        status: "in_progress",
        holder: null,
      });
      expect(await read(move("mine", "in_review"))).toMatchObject({
        id: "mine",
        status: "in_review",
        holder: null,
      });
      await until(() => socket.frames.length >= 4, "committed task transition events");
      expect(socket.frames).toEqual([
        { type: "task", projectId: "local", taskId: "first", kind: "moved" },
        { type: "task", projectId: "local", taskId: "mine", kind: "checked_out" },
        { type: "task", projectId: "local", taskId: "mine", kind: "released" },
        { type: "task", projectId: "local", taskId: "mine", kind: "moved" },
      ]);
      const result = await api(server, owner).json<TaskDetail>("GET", "/api/tasks/mine");
      expect(result.task).toMatchObject({
        status: "in_review",
        holderId: null,
        checkedOutAt: null,
      });
    } finally {
      socket.close();
    }
  } finally {
    await server.stop();
  }
});

async function checkUpdateValidation(update: ReturnType<typeof updateAt>) {
  const invalid = (...issues: string[]) =>
    denied(
      `MCP error -32602: Input validation error: Invalid arguments for tool task_update: ${issues.join("\n")}`,
    );
  expect(
    await update(
      { title: "", description: `${updateDescription}x`, estimateMinutes: 0, assignee: "" },
      limitedToken,
    ),
  ).toEqual(
    invalid(
      "Invalid input at task",
      "Too small: expected string to have >=1 characters at title",
      "Too big: expected string to have <=20000 characters at description",
      "Too small: expected number to be >0 at estimateMinutes",
      "Too small: expected string to have >=1 characters at assignee",
    ),
  );
  expect(
    await update({ task: 1, title: null, description: false, estimateMinutes: 1.5, assignee: [] }),
  ).toEqual(
    invalid(
      "Invalid input: expected string, received null at title",
      "Invalid input: expected string, received boolean at description",
      "Invalid input: expected int, received number at estimateMinutes",
      "Invalid input at assignee",
    ),
  );
  for (const estimateMinutes of [Number.MAX_SAFE_INTEGER + 1, 1e20]) {
    expect(await update({ task: 1, estimateMinutes })).toEqual(
      invalid("Too big: expected int to be <=9007199254740991 at estimateMinutes"),
    );
  }
}

async function checkUpdateRefusals(update: ReturnType<typeof updateAt>, viewerToken: string) {
  expect(await update({ task: "mine" }, limitedToken)).toEqual(denied("token lacks board scope"));
  expect(await update({ task: "mine" }, unboundToken)).toEqual(denied("token has no member"));
  expect(await update({ task: "mine", title: updateTitle }, viewerToken)).toEqual(
    denied("task not found: mine"),
  );
  for (const task of ["visible", "hidden"]) {
    expect(await update({ task, assignee: "missing" })).toEqual(denied(`task not found: ${task}`));
  }
  expect(await update({ task: 1, assignee: "missing" })).toEqual(denied("no member @missing"));
  expect(await update({ task: 1, assignee: "unrelated" })).toEqual(denied("no member @unrelated"));
  expect(await update({ task: 1, assignee: "viewer" })).toEqual(
    denied("@viewer cannot work on this project"),
  );
  expect(await update({ task: 1, assignee: "reader" })).toEqual(
    denied("@reader matches more than one member, use a unique handle"),
  );
  expect(await update({ task: 1, title: "fixture rollback", assignee: "writer" })).toEqual(
    denied("internal error"),
  );
}

function checkUpdatedRows(home: string) {
  const db = openSeedDb(join(home, "harness.db"));
  try {
    expect(
      db
        .query(
          "SELECT title, description, estimate_minutes, assignee_id, status, holder_id FROM tasks WHERE id = 'mine'",
        )
        .get(),
    ).toEqual({
      title: updateTitle,
      description: "",
      estimate_minutes: null,
      assignee_id: null,
      status: "todo",
      holder_id: "reader",
    });
    expect(db.query("SELECT count(*) AS total FROM task_estimates").get()).toEqual({ total: 0 });
    expect(
      db
        .query(
          "SELECT member_id, caused_by, status FROM wakeups WHERE task_id = 'mine' AND reason = 'assignment'",
        )
        .all(),
    ).toEqual([{ member_id: "writer", caused_by: "reader", status: "skipped" }]);
  } finally {
    db.close();
  }
}

test("C2-mcp-task-update: scoped patch, explicit nulls and committed task nudges [phase:2] [slice:mcp]", async () => {
  const viewerToken = crypto.randomUUID();
  let session: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      session = seedSession(db);
      seedUpdateBoard(db, session, viewerToken);
    },
  });
  const update = updateAt(server.port);
  const expected = {
    id: "mine",
    number: 1,
    title: updateTitle,
    status: "todo",
    assignee: "writer",
    holder: "reader",
    estimateMinutes: 45,
  };
  try {
    if (!session) throw new Error("update fixture session was not seeded");
    const socket = await openWs(server, `org:${homeOrgId}`, session);
    try {
      await checkUpdateValidation(update);
      await checkUpdateRefusals(update, viewerToken);
      expect(
        await update({
          task: "001",
          title: updateTitle,
          description: updateDescription,
          estimateMinutes: 45,
          assignee: "@writer",
          status: "done",
          holder: null,
        }),
      ).toEqual(reply(expected));
      const detail = await call(server.port, "task_get", { task: "mine" }, token);
      expect(JSON.parse(detail.content[0].text).description).toBe(updateDescription);
      expect(await update({ task: "mine", description: "", assignee: "writer" })).toEqual(
        reply(expected),
      );
      expect(await update({ task: "mine", estimateMinutes: null, assignee: null })).toEqual(
        reply({ ...expected, assignee: null, estimateMinutes: null }),
      );
      await until(() => socket.frames.length >= 3, "committed task update nudges");
      expect(socket.frames).toEqual(
        ["assigned", "updated", "assigned"].map((kind) => ({
          type: "task",
          projectId: "local",
          taskId: "mine",
          kind,
        })),
      );
      checkUpdatedRows(server.home);
    } finally {
      socket.close();
    }
  } finally {
    await server.stop();
  }
});

test("C2-mcp-task-estimate: scoped reviewer and atomic planner estimates [phase:2] [slice:mcp]", async () => {
  const server = await boot({
    seed(db) {
      seedBoard(db);
      db.exec(`
        CREATE TRIGGER reject_planner_estimate BEFORE UPDATE OF estimate_minutes ON tasks
        WHEN NEW.estimate_minutes = 999 BEGIN SELECT RAISE(ABORT, 'fixture rejection'); END;
      `);
    },
  });
  const estimate = (args: Record<string, unknown>, bearer = token) =>
    call(server.port, "task_estimate", args, bearer);
  const reviewer = { task: 1, minutes: 45, kind: "reviewer" };
  const planner = { task: "mine", minutes: 60, kind: "planner" };
  const rationale = "🐾".repeat(500);
  const ok = { content: [{ type: "text", text: "ok" }] };
  try {
    expect(
      await estimate({ minutes: 0, kind: "other", rationale: `${rationale}x` }, limitedToken),
    ).toEqual(
      denied(
        'MCP error -32602: Input validation error: Invalid arguments for tool task_estimate: Invalid input at task\nToo small: expected number to be >0 at minutes\nInvalid option: expected one of "planner"|"reviewer" at kind\nToo big: expected string to have <=500 characters at rationale',
      ),
    );
    expect(await estimate(reviewer, limitedToken)).toEqual(denied("token lacks board scope"));
    expect(await estimate(reviewer, unboundToken)).toEqual(denied("token has no member"));
    expect(await estimate({ ...planner, task: "visible" })).toEqual(
      denied("task not found: visible"),
    );
    expect(await estimate({ ...planner, task: "hidden" })).toEqual(
      denied("task not found: hidden"),
    );
    expect(await estimate({ ...reviewer, rationale })).toEqual(ok);
    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      const current = db.query("SELECT estimate_minutes FROM tasks WHERE id = 'mine'");
      expect(current.get()).toEqual({ estimate_minutes: 30 });
      expect(await estimate(planner)).toEqual(ok);
      expect(await estimate({ ...planner, minutes: 999 })).toEqual(denied("internal error"));
      expect(current.get()).toEqual({ estimate_minutes: 60 });
      expect(
        db
          .query(
            "SELECT kind, minutes, source, by_member, rationale FROM task_estimates ORDER BY rowid",
          )
          .all(),
      ).toEqual([
        { kind: "reviewer", minutes: 45, source: "agent", by_member: "reader", rationale },
        { kind: "planner", minutes: 60, source: "agent", by_member: "reader", rationale: "" },
      ]);
    } finally {
      db.close();
    }
  } finally {
    await server.stop();
  }
});
