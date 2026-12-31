import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import type { BudgetView } from "../../src/shared/budgets";
import { type Api, api, headersFor } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

const path = "/api/orgs/home/budgets";
const orgBody = { scopeKind: "org", scopeId: "home", monthlyUsd: 15 };
const teamId = "🧪".repeat(100);

async function verifyAccess(
  server: Booted,
  sessions: Record<string, SeededSession>,
): Promise<void> {
  const admin = api(server, sessions.admin);
  const viewer = api(server, sessions.viewer);
  const outsider = api(server, sessions.outsider);
  const stale = api(server, sessions.stale);
  await expectError(await api(server).call("GET", path), 401, "unauthorized");
  await expectError(await outsider.call("GET", path), 404, "not_found");
  await expectError(await viewer.call("GET", path), 403, "forbidden");
  await expectError(await viewer.call("PUT", path), 403, "forbidden");
  await expectError(await outsider.call("PUT", path), 404, "not_found");
  await expectError(await stale.call("PUT", path), 403, "step_up_required");
  await expectError(await stale.call("DELETE", `${path}/home-budget`), 403, "step_up_required");
  await expectError(await viewer.call("DELETE", `${path}/home-budget`), 403, "forbidden");
  await expectError(await admin.call("DELETE", `${path}/outside-budget`), 404, "not_found");
  await expectError(
    await admin.call("PUT", path, { body: orgBody, headers: { origin: "https://foreign.test" } }),
    403,
    "forbidden origin",
  );
  expect(await outsider.json("GET", "/api/orgs/foreign/budgets")).toMatchObject([
    { id: "outside-budget", scopeId: "foreign", spentUsd: 500 },
  ]);
}

async function verifyValidation(admin: Api): Promise<void> {
  for (const body of [
    null,
    { ...orgBody, monthlyUsd: "15" },
    { ...orgBody, monthlyUsd: 0 },
    { ...orgBody, monthlyUsd: -1 },
    { ...orgBody, scopeKind: "project" },
    { ...orgBody, scopeId: "" },
    { ...orgBody, scopeId: `${teamId}x` },
    { ...orgBody, extra: true },
  ]) {
    await expectError(await admin.call("PUT", path, { body }), 400, "invalid body");
  }
  for (const [scopeKind, scopeId] of [
    ["org", "foreign"],
    ["team", "outside-team"],
    ["member", "outsider"],
    ["org", "\ud800"],
  ]) {
    const body = { ...orgBody, scopeKind, scopeId };
    await expectError(await admin.call("PUT", path, { body }), 400, "scope not in this org");
  }
}

async function verifyDeletion(server: Booted, owner: Api, memberId: string): Promise<void> {
  const db = openSeedDb(join(server.home, "harness.db"));
  try {
    const updated = db
      .query<{ created_by: string; updated_at: number }, []>(
        "SELECT created_by, updated_at FROM budgets WHERE id = 'home-budget'",
      )
      .get();
    expect(updated?.created_by).toBe("original-creator");
    expect(updated?.updated_at).toBeGreaterThan(1);
    expect(db.query("SELECT created_by FROM budgets WHERE id = ?").get(memberId)).toEqual({
      created_by: "admin",
    });
    expect(
      db.query("SELECT period FROM budget_alerts WHERE budget_id = 'home-budget'").get(),
    ).toEqual({ period: "2020-01" });
    expect(await owner.json("DELETE", `${path}/%68ome-budget`)).toEqual({ ok: true });
    await expectError(await owner.call("DELETE", `${path}/home-budget`), 404, "not_found");
    expect(
      db.query("SELECT period FROM budget_alerts WHERE budget_id = 'home-budget'").get(),
    ).toBeNull();
  } finally {
    db.close();
  }
}

function seedBudgetWorld(db: Database, sessions: Record<string, SeededSession>): void {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES ('outside-team', 'foreign', 'Other', 1);
    INSERT INTO budgets (id, org_id, scope_kind, scope_id, monthly_usd, created_by, updated_at) VALUES
      ('home-budget', 'home', 'org', 'home', 15, 'original-creator', 1),
      ('outside-budget', 'foreign', 'org', 'foreign', 999, 'outsider', 1);
    INSERT INTO budget_alerts (budget_id, period, level, at) VALUES
      ('home-budget', '2020-01', 'warn', 1);
  `);
  for (const [member, org, role, stepUp] of [
    ["owner", "home", "owner", true],
    ["admin", "home", "admin", true],
    ["stale", "home", "admin", false],
    ["viewer", "home", "viewer", true],
    ["outsider", "foreign", "owner", true],
  ] as const) {
    const session = seedSession(db, { admin: member === "outsider", stepUp });
    sessions[member] = session;
    db.run(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
      [member, org, session.userId, member, member, role],
    );
  }
  db.run("INSERT INTO teams (id, org_id, name, created_at) VALUES (?, 'home', 'Team', 1)", [
    teamId,
  ]);
  db.run("INSERT INTO team_members (team_id, member_id) VALUES (?, 'admin')", [teamId]);
  const now = Date.now();
  db.exec(`
    INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, member_id, charged_to) VALUES
      ('charged-run', 'codex', '', 'fixture', 'done', 1, NULL, 'admin'),
      ('assigned-run', 'codex', '', 'fixture', 'done', 1, 'admin', 'owner'),
      ('owner-run', 'codex', '', 'fixture', 'done', 1, 'owner', NULL),
      ('outsider-run', 'codex', '', 'fixture', 'done', 1, 'outsider', NULL);
  `);
  db.run(
    `INSERT INTO model_registry
      (provider, model_id, name, input_usd_mtok, output_usd_mtok, cache_read_usd_mtok, tool_call, reasoning, fetched_at)
     VALUES ('openai', 'budget-fixture', 'Decoy', 90, 90, 90, 0, 0, ?1),
       ('openai', 'budget-fixture-v2', 'Fixture', 2, 2, NULL, 0, 0, ?1)`,
    [now],
  );
  const lastMonth = now - 45 * 24 * 60 * 60 * 1000;
  db.run(
    `INSERT INTO events
      (id, ts, run_id, kind, gen_ai_request_model, gen_ai_usage_input_tokens,
       gen_ai_usage_output_tokens, cache_read_tokens, reported_cost_usd)
     VALUES ('reported', ?1, 'charged-run', 'usage', 'unknown', 0, 0, 0, 6),
       ('priced', ?1, 'assigned-run', 'usage', 'budget-fixture-v2-20251001', 1000000, 500000, 500000, NULL),
       ('unpriced', ?1, 'assigned-run', 'usage', 'unknown', 10, 0, 0, NULL),
       ('owner', ?1, 'owner-run', 'usage', NULL, 0, 0, 0, 2),
       ('outsider', ?1, 'outsider-run', 'usage', NULL, 0, 0, 0, 500),
       ('previous-month', ?2, 'charged-run', 'usage', NULL, 0, 0, 0, 100),
       ('non-usage', ?1, 'charged-run', 'log', NULL, 0, 0, 0, 500)`,
    [now, lastMonth],
  );
}

test("C2-budgets [phase:2] [slice:budgets] enforces org roles and step-up and persists monthly limits", async () => {
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({ seed: (db) => seedBudgetWorld(db, sessions) });
  const owner = api(server, sessions.owner);
  const admin = api(server, sessions.admin);
  const stale = api(server, sessions.stale);
  try {
    await verifyAccess(server, sessions);
    await verifyValidation(admin);
    const orgView: BudgetView = {
      ...orgBody,
      scopeKind: "org",
      id: "home-budget",
      spentUsd: 12,
      ratio: 0.8,
      state: "warn",
      unpriced: 1,
    };
    expect(await stale.json("GET", path.replace("/home/", "/%68ome/"))).toEqual([orgView]);
    const lowered = await owner.json<BudgetView>("PUT", path, {
      body: { ...orgBody, monthlyUsd: 12 },
    });
    expect(lowered).toEqual({ ...orgView, monthlyUsd: 12, ratio: 1, state: "paused" });

    const member = await admin.json<BudgetView>("PUT", path, {
      body: { scopeKind: "member", scopeId: "admin", monthlyUsd: 20 },
    });
    expect(member).toEqual({
      id: expect.any(String),
      monthlyUsd: 20,
      ratio: 0.5,
      scopeKind: "member",
      scopeId: "admin",
      spentUsd: 10,
      state: "ok",
      unpriced: 1,
    });
    const team = await admin.json<BudgetView>("PUT", path, {
      body: { scopeKind: "team", scopeId: teamId, monthlyUsd: 10 },
    });
    expect(team).toEqual({
      ...member,
      id: expect.any(String),
      monthlyUsd: 10,
      ratio: 1,
      scopeKind: "team",
      scopeId: teamId,
      state: "paused",
    });
    expect(await admin.json("GET", path)).toEqual([member, lowered, team]);

    await verifyDeletion(server, owner, member.id);
    expect(await admin.json("GET", path)).toEqual([member, team]);
  } finally {
    await server.stop();
  }
});

test("C2-budgets accepts finite amounts outside the integer range [phase:2] [slice:budgets]", async () => {
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({ seed: (db) => seedBudgetWorld(db, sessions) });
  try {
    const upsert = (amount: string) =>
      fetch(`${server.base}${path}`, {
        method: "PUT",
        headers: headersFor(server, sessions.owner, { "content-type": "application/json" }),
        body: `{"scopeKind":"org","scopeId":"home","monthlyUsd":${amount}}`,
      });
    for (const amount of ["10000000000000000000", "1e19"]) {
      const response = await upsert(amount);
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({ monthlyUsd: 1e19, state: "ok" });
    }
    await expectError(await upsert("1e309"), 400, "invalid body");
  } finally {
    await server.stop();
  }
});
