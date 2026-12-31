import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { EffectivePolicy } from "../../src/shared/policies";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/orgs/home/policies";
const token = crypto.randomUUID();

function member(db: Database, role: "admin" | "member", org = "home", admin = false) {
  const who = seedSession(db, { admin });
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    [who.userId, org, who.userId, who.userId, org, role],
  );
  return who;
}

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES
      ('member-team', 'home', 'Member team', 1), ('task-team', 'home', 'Task team', 1),
      ('explicit team', 'home', 'Override team', 1), ('foreign-team', 'foreign', 'Foreign team', 1),
      ('z-own-team', 'home', 'Own fallback team', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
      ('agent', 'home', 'agent', 'agent', 'Agent', 'Agent', 'member', 1),
      ('foreign-agent', 'foreign', 'agent', 'agent', 'Agent', 'Agent', 'member', 1),
      ('fallback-agent', 'home', 'agent', 'agent', 'Fallback', 'Fallback', 'member', 1);
    INSERT INTO positions (id, org_id, team_id, title, member_id, created_at) VALUES
      ('position', 'home', 'member-team', 'Member', 'agent', 1),
      ('cross-team-position', 'home', 'foreign-team', 'Cross team', 'agent', 0),
      ('cross-org-position', 'foreign', 'task-team', 'Cross org', 'agent', 0);
    INSERT INTO team_members (team_id, member_id) VALUES
      ('foreign-team', 'fallback-agent'), ('z-own-team', 'fallback-agent');
    INSERT INTO projects (id, org_id, team_id, key, name, created_at) VALUES
      ('project', 'home', 'task-team', 'HOME', 'Home', 1),
      ('plain-project', 'home', NULL, 'PLAIN', 'No team', 1),
      ('cross-team-project', 'home', 'foreign-team', 'CROSS', 'Cross team', 1),
      ('foreign-project', 'foreign', 'foreign-team', 'FOR', 'Foreign', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('grant', 'foreign-project', 'home', 'write', 'foreign', 1);
    INSERT INTO tasks
      (id, org_id, project_id, number, title, description, status, rank, assignee_id, created_by, created_at, updated_at)
      VALUES ('task', 'home', 'project', 1, 'Home task', '', 'todo', 1, 'agent', 'user', 1, 1),
             ('plain-task', 'home', 'plain-project', 2, 'No team task', '', 'todo', 1, 'agent', 'user', 1, 1),
             ('cross-team-task', 'home', 'cross-team-project', 3, 'Cross team task', '', 'todo', 1, 'agent', 'user', 1, 1),
             ('foreign-task', 'foreign', 'foreign-project', 1, 'Foreign task', '', 'todo', 1, 'agent', 'user', 1, 1);
    INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
      ('cap-harness', 'harness', '', 'heartbeat.maxRunsPerHour', '10', 'harness-setter', 1),
      ('cap-org', 'org', 'home', 'heartbeat.maxRunsPerHour', '11', 'org-setter', 1),
      ('cap-team-member', 'team', 'member-team', 'heartbeat.maxRunsPerHour', '12', 'member-team-setter', 1),
      ('cap-team-task', 'team', 'task-team', 'heartbeat.maxRunsPerHour', '13', 'task-team-setter', 1),
      ('cap-team-explicit', 'team', 'explicit team', 'heartbeat.maxRunsPerHour', '14', 'explicit-setter', 1),
      ('cap-team-foreign', 'team', 'foreign-team', 'heartbeat.maxRunsPerHour', '91', 'foreign-setter', 1),
      ('cap-team-fallback', 'team', 'z-own-team', 'heartbeat.maxRunsPerHour', '18', 'fallback-setter', 1),
      ('score-agent', 'agent', 'agent', 'hiring.autoMinScore', '1e-7', 'agent-setter', 1),
      ('cap-agent', 'agent', 'agent', 'heartbeat.maxRunsPerHour', '15', 'agent-setter', 1),
      ('cap-task', 'task', 'task', 'heartbeat.maxRunsPerHour', '16', 'task-setter', 1),
      ('autonomy-org', 'org', 'home', 'autonomy', '"supervised"', 'org-setter', 1),
      ('autonomy-team', 'team', 'task-team', 'autonomy', '"strict"', 'task-team-setter', 1),
      ('autonomy-agent', 'agent', 'agent', 'autonomy', '"strict"', 'agent-setter', 1),
      ('autonomy-task', 'task', 'task', 'autonomy', '"full"', 'task-setter', 1);
  `);
  db.run(
    "INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id) VALUES (?, ?, ?, 1, 'agent', 'home')",
    [new Bun.CryptoHasher("sha256").update(token).digest("hex"), token, '["policy"]'],
  );
  return {
    owner: member(db, "admin"),
    regular: member(db, "member", "home", true),
    outsider: member(db, "admin", "foreign", true),
  };
}

async function explains(client: Api, query = "") {
  return client.json<EffectivePolicy[]>("GET", `${path}${query ? `?${query}` : ""}`);
}

function policy(rows: EffectivePolicy[], key: EffectivePolicy["key"]) {
  const row = rows.find((item) => item.key === key);
  if (!row) throw new Error(`Missing effective policy ${key}`);
  return row;
}

const cap = (rows: EffectivePolicy[]) => policy(rows, "heartbeat.maxRunsPerHour");

function chain(rows: EffectivePolicy[]) {
  return cap(rows).chain.map(({ targetId }) => targetId);
}

async function expectError(client: Api, query: string, status: number, error: string) {
  const response = await client.call("GET", `${path}${query ? `?${query}` : ""}`);
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

async function expectAuthority(owner: Api, regular: Api, outsider: Api, anonymous: Api) {
  await expectError(anonymous, "team=foreign-team", 401, "unauthorized");
  await expectError(outsider, "unknown=bad", 404, "not_found");
  await expectError(regular, "unknown=bad", 403, "forbidden");
  for (const bad of ["team", "team=", "member=&member=agent", "foo=bar", "team+=member-team"]) {
    await expectError(owner, bad, 400, "invalid query");
  }
  for (const outside of [
    "team=foreign-team",
    "member=foreign-agent",
    "task=foreign-task",
    "task=missing",
  ]) {
    await expectError(owner, outside, 404, "not_found");
  }
}

async function expectHierarchy(client: Api) {
  const base = await explains(client);
  expect(base.map((row) => row.key)).toEqual([
    "autonomy",
    "hiring.decision",
    "hiring.autoMinScore",
    "router.allowedRuntimes",
    "router.failover",
    "router.accountPolicy",
    "heartbeat.maxRunsPerHour",
  ]);
  expect(policy(base, "router.allowedRuntimes")).toEqual({
    key: "router.allowedRuntimes",
    value: null,
    layer: "default",
    targetId: null,
    setBy: null,
    chain: [],
  });
  expect(chain(base)).toEqual(["", "home"]);
  expect(chain(await explains(client, "task=task"))).toEqual(["", "home", "task"]);
  expect(chain(await explains(client, "member=agent"))).toEqual([
    "",
    "home",
    "member-team",
    "agent",
  ]);
  expect(chain(await explains(client, "task=plain-task&member=agent"))).toEqual([
    "",
    "home",
    "member-team",
    "agent",
  ]);

  await expectCombined(client);
}

async function expectCombined(client: Api) {
  const combined = await explains(client, "task=task&member=agent");
  expect(cap(combined)).toEqual({
    key: "heartbeat.maxRunsPerHour",
    value: 16,
    layer: "task",
    targetId: "task",
    setBy: "task-setter",
    chain: [
      { layer: "harness", targetId: "", value: 10 },
      { layer: "org", targetId: "home", value: 11 },
      { layer: "team", targetId: "task-team", value: 13 },
      { layer: "agent", targetId: "agent", value: 15 },
      { layer: "task", targetId: "task", value: 16 },
    ],
  });
  expect(policy(combined, "autonomy")).toEqual({
    key: "autonomy",
    value: "strict",
    layer: "team",
    targetId: "task-team",
    setBy: "task-team-setter",
    chain: [
      { layer: "org", targetId: "home", value: "supervised" },
      { layer: "team", targetId: "task-team", value: "strict" },
      { layer: "agent", targetId: "agent", value: "strict" },
      { layer: "task", targetId: "task", value: "full" },
    ],
  });
  expect(
    chain(await explains(client, "task=task&member=agent&%74eam=explicit+team&team=foreign-team")),
  ).toEqual(["", "home", "explicit team", "agent", "task"]);
}

async function expectDerivedOrg(client: Api) {
  expect(chain(await explains(client, "member=fallback-agent"))).toEqual([
    "",
    "home",
    "z-own-team",
  ]);
  expect(chain(await explains(client, "task=cross-team-task&member=agent"))).toEqual([
    "",
    "home",
    "member-team",
    "agent",
  ]);
}

async function expectMcpShape(client: Api, port: number) {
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
      params: { name: "policy_get", arguments: {} },
    }),
  });
  expect(response.status).toBe(200);
  const { result } = await response.json();
  const effective = await explains(client, "member=agent");
  const content = effective.map(({ key, value, layer, chain }) => ({ key, value, layer, chain }));
  expect(result).toEqual({ content: [{ type: "text", text: JSON.stringify(content) }] });
}

test("C2-policies-read [phase:2] [slice:policies] matches strict org-admin explain semantics", async () => {
  let sessions: ReturnType<typeof seed> | undefined;
  const server = await boot({
    seed(db) {
      sessions = seed(db);
    },
  });
  try {
    if (!sessions) throw new Error("Missing session fixtures");
    const client = api(server, sessions.owner);
    await expectAuthority(
      client,
      api(server, sessions.regular),
      api(server, sessions.outsider),
      api(server),
    );
    await expectHierarchy(client);
    await expectDerivedOrg(client);
    await expectMcpShape(client, server.port);
  } finally {
    await server.stop();
  }
});
