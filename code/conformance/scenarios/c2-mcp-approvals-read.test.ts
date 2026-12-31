import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { dirname, join } from "node:path";
import { lazyBoot } from "../kit/server";

const managerToken = crypto.randomUUID();
const peerToken = crypto.randomUUID();
const limitedToken = crypto.randomUUID();
const unboundToken = crypto.randomUUID();
const expiresAt = Date.now() + 86_400_000;

function seedWorld(db: Database) {
  db.exec(`
      INSERT INTO orgs (id, slug, name, created_at)
      VALUES ('local', 'local', 'Local', 1), ('foreign', 'foreign', 'Foreign', 1);
      INSERT INTO teams (id, org_id, name, created_at)
      VALUES ('supervised', 'local', 'Supervised', 1), ('full', 'local', 'Full', 1);
      INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('boss', 'local', 'agent', 'boss-agent', 'boss', 'Boss', 'member', 1),
             ('direct', 'local', 'agent', 'direct-agent', 'direct', 'Direct', 'member', 1),
             ('indirect', 'local', 'agent', 'indirect-agent', 'indirect', 'Indirect', 'member', 1),
             ('peer', 'local', 'agent', 'peer-agent', 'peer', 'Peer', 'member', 1),
             ('visitor', 'foreign', 'agent', 'visitor-agent', 'visitor', 'Visitor', 'member', 1);
      INSERT INTO positions (id, org_id, team_id, title, member_id, reports_to, is_manager, created_at)
      VALUES ('lead', 'local', NULL, 'Lead', 'boss', NULL, 1, 1),
             ('direct-position', 'local', NULL, 'Direct', 'direct', 'lead', 0, 1),
             ('indirect-position', 'local', 'supervised', 'Indirect', 'indirect', 'direct-position', 0, 1),
             ('independent', 'local', NULL, 'Independent', 'peer', NULL, 1, 1),
             ('foreign-position', 'foreign', NULL, 'Foreign', 'visitor', NULL, 0, 1);
      INSERT INTO projects (id, org_id, team_id, key, name, created_at)
      VALUES ('owned', 'local', 'full', 'OWNED', 'Owned', 1),
             ('shared', 'foreign', NULL, 'SHARED', 'Shared', 1);
      INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('sharing', 'shared', 'local', 'write', 'visitor', 1);
      INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
      VALUES ('ordinary-task', 'local', 'owned', 1, 'Ordinary', 'todo', 1, 'boss', 1, 1),
             ('strict-task', 'local', 'owned', 2, 'Strict', 'todo', 2, 'boss', 1, 1);
      INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at)
      VALUES ('team-limit', 'team', 'supervised', 'autonomy', '"supervised"', 'boss', 1),
             ('task-limit', 'task', 'strict-task', 'autonomy', '"strict"', 'boss', 1),
             ('looser-agent', 'agent', 'indirect', 'autonomy', '"full"', 'boss', 1);
      INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, ended_at, member_id, project_id, task_id)
      VALUES ('boss-run', 'boss-agent', '/fixture', 'Boss', 'done', 1, 2, 'boss', NULL, NULL),
             ('direct-run', 'direct-agent', '/fixture', 'Direct', 'done', 1, 2, 'direct', NULL, NULL),
             ('ordinary-run', 'indirect-agent', '/fixture', 'Indirect', 'done', 1, 2, 'indirect', 'owned', 'ordinary-task'),
             ('supervised-run', 'indirect-agent', '/fixture', 'Supervised', 'done', 1, 2, 'indirect', NULL, NULL),
             ('strict-run', 'indirect-agent', '/fixture', 'Strict', 'done', 1, 2, 'indirect', 'owned', 'strict-task'),
             ('shared-run', 'direct-agent', '/fixture', 'Shared', 'done', 1, 2, 'direct', 'shared', NULL),
             ('peer-run', 'peer-agent', '/fixture', 'Peer', 'done', 1, 2, 'peer', NULL, NULL),
             ('foreign-run', 'visitor-agent', '/fixture', 'Foreign', 'done', 1, 2, 'visitor', NULL, NULL),
             ('anonymous-run', 'interview', '/fixture', 'Interview', 'done', 1, 2, NULL, NULL, NULL);
    `);
}

const command = (text: string) => ({ kind: "execute", command: text, paths: [] });
const ordinary = command("bun test");
const ask = { verdict: "ask", rule: "shell.unknown", category: "shell", reason: "Needs review" };

function seedApprovals(db: Database) {
  const approval = db.query(
    `INSERT INTO approvals (id, run_id, action, l1, l2, status, created_at, expires_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
  );
  const insert = (
    id: string,
    runId: string,
    createdAt: number,
    {
      action = ordinary,
      l1 = ask,
      l2 = null,
      expiry = expiresAt,
      status = "pending",
    }: {
      action?: object;
      l1?: object;
      l2?: object | null;
      expiry?: number;
      status?: "approved" | "pending";
    } = {},
  ) =>
    approval.run(
      id,
      runId,
      JSON.stringify(action),
      JSON.stringify(l1),
      l2 && JSON.stringify(l2),
      status,
      createdAt,
      expiry,
    );

  insert("b-direct", "direct-run", 1);
  insert("a-indirect", "ordinary-run", 1, {
    action: { kind: "edit", paths: ["/fixture/x.txt", "/fixture/y.txt"] },
    l1: { verdict: "ask", rule: null, category: "edit" },
  });
  for (const run of ["boss", "peer", "foreign", "anonymous", "shared", "supervised", "strict"]) {
    insert(run, `${run}-run`, 2);
  }
  insert("expired", "direct-run", 3, { expiry: 1 });
  insert("decided", "direct-run", 3, { status: "approved" });
  for (const [id, refusal] of [
    ["network", { l1: { ...ask, category: "network" } }],
    ["secret", { l1: { ...ask, category: "secret" } }],
    ["fetch", { action: { kind: "fetch", paths: [] } }],
    ["exfiltration", { l2: { probs: { exfiltration: 1 } } }],
    ["outside-root", { l1: { ...ask, rule: "edit.outside-root" } }],
    ["environment", { l1: { ...ask, rule: "env.injection" } }],
    ["indirection", { action: command("cd docs && bun test") }],
    ["home", { action: command(`ls ${dirname(db.filename)}`) }],
    ["account", { action: command("cat accounts/fixture/settings.json") }],
  ] as const) {
    insert(id, "direct-run", 4, refusal);
  }
}

function seedAuditFailure(db: Database) {
  db.query(
    `INSERT INTO approvals (id, run_id, action, l1, l2, status, created_at, expires_at)
     VALUES ('audit-failure', 'direct-run', ?, ?, NULL, 'pending', 1, ?)`,
  ).run(JSON.stringify(ordinary), JSON.stringify(ask), expiresAt);
  db.exec(`
    CREATE TRIGGER reject_manager_audit
    BEFORE INSERT ON events
    WHEN NEW.guard_rule = 'rollback probe'
    BEGIN
      SELECT RAISE(ABORT, 'audit insert rejected');
    END;
  `);
}

function seedTokens(db: Database) {
  const insertToken = db.query(
    "INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id) VALUES (?, ?, ?, ?, ?, ?)",
  );
  for (const [token, runId, scopes, memberId, orgId] of [
    [managerToken, "boss-run", '["approvals_decide"]', "boss", "local"],
    [peerToken, "peer-run", '["approvals_decide"]', "peer", "local"],
    [limitedToken, "boss-run", '["report"]', "boss", "local"],
    [unboundToken, "anonymous-run", '["approvals_decide"]', null, null],
  ] as const) {
    insertToken.run(
      new Bun.CryptoHasher("sha256").update(token).digest("hex"),
      runId,
      scopes,
      1,
      memberId,
      orgId,
    );
  }
}

const lazy = lazyBoot({
  seed: (db) => {
    seedWorld(db);
    seedApprovals(db);
    seedAuditFailure(db);
    seedTokens(db);
  },
});
afterAll(() => lazy.stop());

async function list(token: string) {
  const { port } = await lazy.get();
  const response = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "approvals_list", arguments: { memberId: "boss", orgId: "foreign" } },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

async function decide(id: string, token: string, reason: string, decision = "approve") {
  const { port } = await lazy.get();
  const response = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 2,
      method: "tools/call",
      params: { name: "approvals_decide", arguments: { id, decision, reason } },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

async function assertDecisionEffects() {
  const { home } = await lazy.get();
  const db = new Database(join(home, "harness.db"), { readonly: true });
  try {
    expect(
      db.query("SELECT status, decided_by FROM approvals WHERE id = 'b-direct'").get(),
    ).toEqual({ status: "approved", decided_by: "agent:boss" });
    expect(
      db
        .query(
          "SELECT source, guard_layer, guard_verdict, guard_rule, command, pending_payloads.body AS body FROM events JOIN pending_payloads ON pending_payloads.event_rowid = events.rowid WHERE events.run_id = 'direct-run'",
        )
        .get(),
    ).toMatchObject({
      source: "manager_agent",
      guard_layer: "L3",
      guard_verdict: "allow",
      guard_rule: "reviewed safely",
      command: "bun test",
      body: "approve by agent:boss",
    });
    expect(
      db
        .query(
          "SELECT status FROM approvals WHERE id IN ('peer', 'shared', 'supervised', 'strict', 'boss') ORDER BY id",
        )
        .all(),
    ).toEqual(Array.from({ length: 5 }, () => ({ status: "pending" })));
  } finally {
    db.close();
  }
}

test("C2-mcp-approvals-read: only eligible report approvals are visible [phase:2] [slice:mcp]", async () => {
  const reply = (text: string, isError?: true) => ({
    ...(isError ? { isError } : {}),
    content: [{ type: "text", text }],
  });
  expect(await list(managerToken)).toEqual(
    reply(
      JSON.stringify([
        {
          id: "a-indirect",
          runId: "ordinary-run",
          command: "/fixture/x.txt /fixture/y.txt",
          reason: null,
          expiresAt,
        },
        {
          id: "audit-failure",
          runId: "direct-run",
          command: "bun test",
          reason: "Needs review",
          expiresAt,
        },
        {
          id: "b-direct",
          runId: "direct-run",
          command: "bun test",
          reason: "Needs review",
          expiresAt,
        },
      ]),
    ),
  );
  expect(await list(peerToken)).toEqual(reply("[]"));
  expect(await list(limitedToken)).toEqual(reply("token lacks approvals_decide scope", true));
  expect(await list(unboundToken)).toEqual(reply("token has no member", true));
});

test("C2-mcp-approvals-read: manager decisions enforce scope and org boundaries and record audit [phase:2] [slice:mcp]", async () => {
  const denied = (text: string) => ({
    isError: true,
    content: [{ type: "text", text }],
  });
  const success = { content: [{ type: "text", text: "ok" }] };
  expect(await decide("b-direct", limitedToken, "reviewed safely")).toEqual(
    denied("token lacks approvals_decide scope"),
  );
  expect(await decide("peer", managerToken, "reviewed safely")).toEqual(
    denied("the requester does not report to you"),
  );
  expect(await decide("shared", managerToken, "reviewed safely")).toEqual(
    denied("the run works on another org's project; a human must decide"),
  );
  expect(await decide("supervised", managerToken, "reviewed safely")).toEqual(
    denied("autonomy is supervised (team)"),
  );
  expect(await decide("strict", managerToken, "reviewed safely")).toEqual(
    denied("autonomy is strict (task)"),
  );
  expect(await decide("boss", managerToken, "reviewed safely")).toEqual(
    denied("managers cannot decide their own request"),
  );
  expect(await decide("b-direct", managerToken, "reviewed safely")).toEqual(success);
  expect(await decide("b-direct", managerToken, "reviewed twice")).toEqual(denied("not pending"));
  await assertDecisionEffects();
});

test("C2-mcp-approvals-read: decision validation uses the Bun wire schema and Unicode limits [phase:2] [slice:mcp]", async () => {
  const denied = (text: string) => ({
    isError: true,
    content: [{ type: "text", text }],
  });
  expect(await decide("peer", managerToken, "😀".repeat(500))).toEqual(
    denied("the requester does not report to you"),
  );
  expect(await decide("peer", managerToken, "😀".repeat(501))).toEqual(
    denied(
      "MCP error -32602: Input validation error: Invalid arguments for tool approvals_decide: Too big: expected string to have <=500 characters at reason",
    ),
  );
  expect(await decide("peer", managerToken, "x".repeat(501), "invalid")).toEqual(
    denied(
      'MCP error -32602: Input validation error: Invalid arguments for tool approvals_decide: Invalid option: expected one of "approve"|"deny" at decision\nToo big: expected string to have <=500 characters at reason',
    ),
  );
});

test("C2-mcp-approvals-read: a failed manager audit insert rolls back the decision [phase:2] [slice:mcp]", async () => {
  const result = await decide("audit-failure", managerToken, "rollback probe");
  expect(result).toHaveProperty("isError", true);
  const { home } = await lazy.get();
  const db = new Database(join(home, "harness.db"), { readonly: true });
  try {
    expect(db.query("SELECT status FROM approvals WHERE id = 'audit-failure'").get()).toEqual({
      status: "pending",
    });
    expect(db.query("SELECT 1 FROM events WHERE guard_rule = 'rollback probe'").get()).toBeNull();
  } finally {
    db.close();
  }
});
