import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { type DashboardView, dashboardViewSchema } from "../../src/shared/tracking";
import { api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/orgs/home/dashboard";
const actors = ["owner", "viewer", "outsider"] as const;
type Sessions = Record<(typeof actors)[number], SeededSession>;
const now = new Date();
const month = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 1);
const started = month + 1_000;
const ended = started + 90_000;
const sampledAt = now.getTime();
const stale = sampledAt - 61 * 60_000;
const future = sampledAt + 60 * 60_000;

function seedDashboard(db: Database, sessions: Sessions): void {
  for (const actor of actors)
    sessions[actor] = seedSession(db, { admin: actor === "outsider", stepUp: true });
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('home-project', 'home', 'HOME', 'Home', 1), ('foreign-project', 'foreign', 'OTHER', 'Other', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('home-grant', 'home-project', 'foreign', 'read', 'owner', 1),
      ('foreign-grant', 'foreign-project', 'home', 'read', 'outsider', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('bot', 'home', 'agent', 'codex', 'bot', 'Bot', 'member', 1);
    INSERT INTO model_registry
      (provider, model_id, name, input_usd_mtok, output_usd_mtok, tool_call, reasoning, fetched_at)
      VALUES ('openai', 'dashboard-base', 'Fixture', 2, 4, 0, 0, 1);
    INSERT INTO budgets (id, org_id, scope_kind, scope_id, monthly_usd, created_by, updated_at) VALUES
      ('home-budget', 'home', 'org', 'home', 5, 'owner', 1),
      ('other-budget', 'foreign', 'org', 'foreign', 99, 'outsider', 1);
  `);
  db.run(
    `INSERT INTO quota_snapshots (id, provider, account_id, window, used_percent, resets_at, source, ts) VALUES
      ('agy-snapshot', 'agy', NULL, 'week', 10, 1, 'fixture', ?1),
      ('claude-stale', 'claude', NULL, 'day', 25.5, NULL, 'fixture', ?2),
      ('codex-old', 'codex', NULL, 'day', 75, NULL, 'fixture', ?2),
      ('codex-snapshot', 'codex', 'default:codex', 'day', 80, NULL, 'fixture', ?1),
      ('codex-full', 'codex', 'named-codex', 'day', 100, ?3, 'fixture', ?2)`,
    [sampledAt, stale, future],
  );
  for (const [actor, org, role] of [
    ["owner", "home", "owner"],
    ["viewer", "home", "viewer"],
    ["outsider", "foreign", "owner"],
  ] as const) {
    db.run(
      `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
       VALUES (?1, ?2, 'human', ?3, ?1, ?1, ?4, 1)`,
      [actor, org, sessions[actor].userId, role],
    );
  }
  seedTracking(db);
}

function seedTracking(db: Database): void {
  db.run(
    `INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, created_by, created_at, updated_at)
       VALUES ('mine', 'home', 'home-project', 1, 'Ship it', 'done', 1, 'bot', 'owner', 1, ?1),
         ('new', 'home', 'home-project', 2, 'Review it', 'todo', 2, NULL, 'owner', 1, ?1),
         ('old', 'home', 'home-project', 3, 'Archived', 'done', 3, 'bot', 'owner', 1, ?2),
         ('other', 'foreign', 'foreign-project', 1, 'Foreign project', 'done', 1, 'outsider', 'outsider', 1, ?1)`,
    [ended, month - 1],
  );
  db.exec(`
    INSERT INTO task_estimates (id, task_id, kind, minutes, source, created_at) VALUES
      ('older', 'mine', 'planner', 120, 'human', 1),
      ('latest', 'mine', 'planner', 60, 'human', 1),
      ('review', 'mine', 'reviewer', 30, 'human', 2),
      ('archived', 'old', 'planner', 10, 'human', 1);
    INSERT INTO run_stack (run_id, item) VALUES ('tracked', 'Zig'), ('tracked', 'Bun');
  `);
  db.run(
    `INSERT INTO runs (id, task_id, agent_id, repo, prompt, state, created_at, started_at, ended_at, member_id)
       VALUES ('tracked', 'mine', 'codex', '', 'fixture', 'completed', ?1, ?1, ?2, 'bot'),
         ('old-run', 'old', 'codex', '', 'fixture', 'completed', ?3, ?3, ?3, 'bot'),
         ('foreign-run', 'other', 'codex', '', 'fixture', 'completed', ?1, ?1, ?2, 'outsider')`,
    [started, ended, month - 1],
  );
  db.run(
    `INSERT INTO approvals (id, run_id, action, l1, status, created_at, expires_at, decided_at)
       VALUES ('wait', 'tracked', 'fixture', 'fixture', 'approved', ?1, ?3, ?2)`,
    [started + 10_000, started + 30_000, ended],
  );
  db.run(
    `INSERT INTO events
       (id, ts, run_id, kind, agent, gen_ai_request_model, gen_ai_usage_input_tokens,
         gen_ai_usage_output_tokens, cache_read_tokens, reported_cost_usd, gen_ai_tool_name)
       VALUES ('reported', ?1, 'tracked', 'usage', 'codex', 'unknown', 40, 5, 0, 0.5, NULL),
         ('priced', ?1, 'tracked', 'usage', 'codex', 'dashboard-base-20259999', 1000000, 250000, 250000, NULL, NULL),
         ('unpriced', ?1, 'tracked', 'usage', NULL, 'unknown', 3, NULL, NULL, NULL, NULL),
         ('old-cost', ?2, 'old-run', 'usage', 'codex', 'unknown', 500, NULL, NULL, 77, NULL),
         ('foreign-cost', ?1, 'foreign-run', 'usage', 'codex', 'unknown', 999, NULL, NULL, 99, NULL),
         ('read1', ?1, 'tracked', 'tool_call', 'codex', NULL, NULL, NULL, NULL, NULL, 'read'),
         ('read2', ?1, 'tracked', 'tool_call', 'codex', NULL, NULL, NULL, NULL, NULL, 'read'),
         ('list1', ?1, 'tracked', 'tool_call', 'codex', NULL, NULL, NULL, NULL, NULL, 'list')`,
    [started, month - 1],
  );
}

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

function expectTracking(result: DashboardView): void {
  expect(result.members.map((member) => member.handle)).toEqual(["bot", "owner", "viewer"]);
  expect(result.members[0]).toEqual({
    memberId: "bot",
    handle: "bot",
    runs: 1,
    completed: 1,
    inputTokens: 1_000_043,
    outputTokens: 250_005,
    cacheReadTokens: 250_000,
    costUsd: 4,
    costEstimated: true,
    unpricedEvents: 1,
    wallMs: 90_000,
    waitingMs: 20_000,
    activeMs: 70_000,
    plannerMinutes: 60,
    reviewerMinutes: 30,
    tasksDone: 1,
    tools: [
      { name: "read", count: 2 },
      { name: "list", count: 1 },
    ],
    stack: ["Bun", "Zig"],
  });
  expect(result.tasks).toEqual([
    {
      number: 2,
      title: "Review it",
      status: "todo",
      assignee: null,
      plannerMinutes: null,
      reviewerMinutes: null,
      agentActiveMinutes: 0,
    },
    {
      number: 1,
      title: "Ship it",
      status: "done",
      assignee: "bot",
      plannerMinutes: 60,
      reviewerMinutes: 30,
      agentActiveMinutes: 1,
    },
  ]);
}

function expectBudgets(result: DashboardView): void {
  expect(result.budgets).toEqual([
    {
      id: "home-budget",
      scopeKind: "org",
      scopeId: "home",
      monthlyUsd: 5,
      spentUsd: 4,
      ratio: 0.8,
      state: "warn",
      unpriced: 1,
    },
  ]);
}

function expectQuota(quota: unknown): void {
  expect(quota).toEqual([
    {
      provider: "agy",
      accountId: "default:agy",
      window: "week",
      usedPercent: null,
      resetsAt: 1,
      source: "fixture",
      ts: sampledAt,
    },
    {
      provider: "claude",
      accountId: "default:claude",
      window: "day",
      usedPercent: null,
      resetsAt: null,
      source: "fixture",
      ts: stale,
    },
    {
      provider: "codex",
      accountId: "default:codex",
      window: "day",
      usedPercent: 80,
      resetsAt: null,
      source: "fixture",
      ts: sampledAt,
    },
    {
      provider: "codex",
      accountId: "named-codex",
      window: "day",
      usedPercent: 100,
      resetsAt: future,
      source: "fixture",
      ts: stale,
    },
  ]);
}

test("C2-dashboard [phase:2] [slice:tracking] scopes dashboard reports to the organization", async () => {
  const sessions = {} as Sessions;
  const server = await boot({ seed: (db) => seedDashboard(db, sessions) });
  const owner = api(server, sessions.owner);
  const viewer = api(server, sessions.viewer);
  const outsider = api(server, sessions.outsider);
  try {
    await expectError(await api(server).call("GET", path), 401, "unauthorized");
    await expectError(await outsider.call("GET", `${path}?since=invalid`), 403, "forbidden");
    await expectError(await outsider.call("GET", "/api/orgs/missing/dashboard"), 403, "forbidden");
    await expectError(await viewer.call("GET", "/api/orgs/home/budgets"), 403, "forbidden");
    for (const raw of ["invalid", "0.5", "-1", "9007199254740992", "Infinity"]) {
      await expectError(await viewer.call("GET", `${path}?since=${raw}`), 400, "invalid since");
    }
    const raw = await owner.json<{ quota: unknown }>("GET", path);
    const result = dashboardViewSchema.parse(raw);
    expect(await viewer.json("GET", `/api/orgs/%68ome/dashboard?since=${month}&since=bad`)).toEqual(
      raw,
    );
    expectTracking(result);
    expectBudgets(result);
    await expectError(await viewer.call("GET", "/api/quota"), 403, "forbidden");
    const accountQuota = await outsider.json<Array<{ accountId: string }>>("GET", "/api/quota");
    expectQuota(accountQuota);
    expect(raw.quota).toEqual(accountQuota.map(({ accountId: _accountId, ...window }) => window));
    const allTime = dashboardViewSchema.parse(await viewer.json("GET", `${path}?%73ince=0x0`));
    expect(allTime.tasks.map((task) => task.number)).toEqual([2, 1, 3]);
    expect(allTime.members[0]).toMatchObject({ runs: 2, plannerMinutes: 70, costUsd: 81 });
    expect(allTime.budgets).toEqual(result.budgets);
  } finally {
    await server.stop();
  }
});

test("C2-dashboard [phase:2] [slice:tracking] removes shared task totals after grant revocation", async () => {
  const sessions = {} as Sessions;
  const server = await boot({
    seed(db) {
      seedDashboard(db, sessions);
      db.exec(`
        UPDATE tasks SET assignee_id = 'bot' WHERE id = 'other';
        INSERT INTO task_estimates (id, task_id, kind, minutes, source, created_at) VALUES
          ('shared-plan', 'other', 'planner', 90, 'human', 1),
          ('shared-review', 'other', 'reviewer', 12, 'human', 1);
      `);
    },
  });
  const viewer = api(server, sessions.viewer);
  const foreignOwner = api(server, sessions.outsider);
  const botReport = async () =>
    dashboardViewSchema
      .parse(await viewer.json("GET", path))
      .members.find((m) => m.memberId === "bot");
  try {
    expect(await botReport()).toMatchObject({
      tasksDone: 2,
      plannerMinutes: 150,
      reviewerMinutes: 42,
    });
    expect(
      await foreignOwner.json("DELETE", "/api/projects/foreign-project/grants", {
        body: { orgId: "home" },
      }),
    ).toEqual({ ok: true });

    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      expect(db.query("SELECT assignee_id FROM tasks WHERE id = 'other'").get()).toEqual({
        assignee_id: "bot",
      });
      db.run("UPDATE task_estimates SET minutes = 999 WHERE id = 'shared-plan'");
    } finally {
      db.close();
    }

    expect(await botReport()).toMatchObject({
      tasksDone: 1,
      plannerMinutes: 60,
      reviewerMinutes: 30,
    });
  } finally {
    await server.stop();
  }
});
