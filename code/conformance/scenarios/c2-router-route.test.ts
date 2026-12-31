import { expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type Api, api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { type AgentSpec, type Booted, boot } from "../kit/server";

function fakeAgent(id: string): AgentSpec {
  return {
    id,
    name: id,
    lane: "acp",
    bin: "/usr/bin/true",
    args: [],
    versionArgs: ["/usr/bin/true"],
    loginProbe: null,
    loginArgs: null,
    modeOption: null,
    egress: [],
    stateWrite: [],
    weakerNetworkIsolation: false,
    claudeMeta: false,
    mcp: false,
  };
}

type Choice = {
  engine: { runtime: string; model: string | null; accountId?: string };
  score: number;
  reasons: string[];
};

const path = "/api/router/route";

async function assertAccess(server: Booted, member: SeededSession, admin: Api): Promise<void> {
  expect((await api(server).call("GET", path)).status).toBe(401);
  expect((await api(server, member).call("GET", path)).status).toBe(403);
  for (const suffix of ["", "?member=&member=legacy"]) {
    const bad = await admin.call("GET", path + suffix);
    expect(bad.status).toBe(400);
    expect(await bad.json()).toEqual({ error: "invalid query" });
  }
  for (const id of ["missing", "route-human"]) {
    const bad = await admin.call("GET", `${path}?member=${id}`);
    expect(bad.status).toBe(500);
    expect(await bad.text()).toBe("Internal Server Error");
  }
}

async function assertAccountAvailability(
  admin: Api,
  home: string,
  member: string,
  now: number,
): Promise<void> {
  const db = openSeedDb(join(home, "harness.db"));
  try {
    db.query("UPDATE policies SET value = ? WHERE id = 'route-drain'").run(
      JSON.stringify("expiring"),
    );
    db.query("UPDATE quota_snapshots SET resets_at = ? WHERE id = 'quota-drain'").run(
      now + 300_000,
    );
    const expiring = await admin.json<Choice[]>("GET", `${member}&task=hard+task`);
    expect(expiring[0]?.engine.accountId).toBe("codex-drain");
    expect(expiring[0]?.reasons).toContain("80% quota left");

    db.exec(`
      UPDATE agent_accounts SET max_concurrent = 1 WHERE id = 'codex-drain';
      INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, account_id) VALUES
        ('route-live', 'codex', '/fake', 'Prompt', 'running', ${now}, 'codex-drain');
    `);
    const occupied = await admin.json<Choice[]>("GET", `${member}&task=hard+task`);
    expect(occupied[0]?.engine.accountId).toBe("codex-spread");
  } finally {
    db.close();
  }
}

function assertStoredProfile(home: string): void {
  const db = openSeedDb(join(home, "harness.db"));
  try {
    expect(db.query("SELECT COUNT(*) AS count FROM route_decisions").get()).toEqual({ count: 0 });
    expect(db.query("SELECT COUNT(*) AS count FROM profiles").get()).toEqual({ count: 2 });
    expect(
      db
        .query(`
      SELECT p.runtime, p.model, p.scope FROM members m JOIN profiles p ON p.id = m.profile_id
      WHERE m.id = 'legacy'
    `)
        .get(),
    ).toEqual({ runtime: "copilot", model: null, scope: '{"readOnly":false}' });
  } finally {
    db.close();
  }
}

test("C2-router-route previews weighted engines and eligible accounts [phase:2] [slice:router]", async () => {
  let sessions!: { admin: SeededSession; member: SeededSession };
  const home = mkdtempSync(join(tmpdir(), "harness-route-fake-"));
  const now = Date.now();
  let server: Awaited<ReturnType<typeof boot>> | undefined;
  try {
    server = await boot({
      agents: ["codex", "claude", "agy", "copilot"].map(fakeAgent),
      env: { HOME: home, USERPROFILE: home },
      seed(db) {
        sessions = { admin: seedSession(db, { admin: true }), member: seedSession(db) };
        db.exec(`
          INSERT INTO orgs (id, slug, name, created_at) VALUES ('route-org', 'route-org', 'Route', 1);
          INSERT INTO profiles (id, org_id, runtime, model, fallbacks, created_at, updated_at) VALUES
            ('route-profile', 'route-org', 'codex', 'test-codex-dated',
              '[{"runtime":"claude","model":"test-claude"},{"runtime":"agy","model":null},{"runtime":"copilot","model":null}]', 1, 1);
          INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, profile_id, created_at) VALUES
            ('route member', 'route-org', 'agent', 'codex', 'route', 'Route', 'member', 'route-profile', 1),
            ('legacy', 'route-org', 'agent', 'copilot', 'legacy', 'Legacy', 'member', NULL, 1);
          INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES
            ('route-human', 'route-org', 'human', '${sessions.admin.userId}', 'owner', 'Owner', 'owner', 1);
          INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('route-project', 'route-org', 'RTR', 'Route', 1);
          INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at) VALUES
            ('hard task', 'route-org', 'route-project', 1, 'Hard task', 'todo', 1, 'route-human', 1, 1),
            ('exhausted', 'route-org', 'route-project', 2, 'Exhausted', 'todo', 2, 'route-human', 1, 1);
          INSERT INTO task_triage VALUES ('hard task', 'hard', 'feature', NULL, 'm', 'fallback', '{}', 1);
          INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
            ('route-drain', 'task', 'hard task', 'router.accountPolicy', '"drain"', 'route-human', 1),
            ('route-allow', 'task', 'hard task', 'router.allowedRuntimes', '["codex","claude"]', 'route-human', 1),
            ('route-exhausted', 'task', 'exhausted', 'router.allowedRuntimes', '["agy"]', 'route-human', 1);
          INSERT INTO agent_links VALUES ('codex', 1, 1), ('claude', 1, 1), ('agy', 1, 1), ('copilot', 0, 1);
          INSERT INTO agent_accounts (id, runtime, kind, label, state, priority, created_at, updated_at) VALUES
            ('codex-spread', 'codex', 'login', 'Spread', 'active', 5, 1, 1),
            ('codex-drain', 'codex', 'login', 'Drain', 'unknown', 0, 2, 1),
            ('codex-disabled', 'codex', 'login', 'Disabled', 'disabled', -1, 1, 1),
            ('agy-full', 'agy', 'login', 'Full', 'active', 0, 1, 1);
          INSERT INTO quota_snapshots (id, provider, account_id, window, used_percent, resets_at, source, ts) VALUES
            ('quota-spread', 'codex', 'codex-spread', 'primary', 20, ${now + 600_000}, 'manual', ${now}),
            ('quota-drain', 'codex', 'codex-drain', 'primary', 50, ${now + 600_000}, 'manual', ${now}),
            ('quota-full', 'agy', 'agy-full', 'primary', 100, ${now + 600_000}, 'manual', ${now});
          INSERT INTO model_registry VALUES
            ('openai', 'test', 'Short prefix', 1, 1, NULL, NULL, 1, 1, ${now}),
            ('openai', 'test-codex', 'Codex', 4, 30, NULL, NULL, 1, 1, ${now}),
            ('anthropic', 'test-claude', 'Claude', 1, 4, NULL, NULL, 1, 1, ${now});
          INSERT INTO runs (id, task_id, agent_id, model, repo, prompt, state, created_at, ended_at, account_id) VALUES
            ('route-recent', 'hard task', 'codex', 'test-codex-dated', '/fake', 'Prompt', 'completed', ${now - 1000}, ${now}, 'codex-spread'),
            ('route-old', 'hard task', 'codex', 'test-codex-dated', '/fake', 'Prompt', 'failed', ${now - 31 * 86_400_000}, ${now}, 'codex-spread');
        `);
      },
    });
    const admin = api(server, sessions.admin);
    await assertAccess(server, sessions.member, admin);

    const member = `${path}?%6dember=route+member&member=missing`;
    const regular = await admin.json<Choice[]>("GET", member);
    expect(regular.map(({ engine }) => engine)).toEqual([
      { runtime: "codex", model: "test-codex-dated", accountId: "codex-spread" },
      { runtime: "claude", model: "test-claude" },
    ]);
    expect(regular[0]?.reasons).toEqual([
      "profile primary",
      "tier 3 for unknown difficulty",
      "80% quota left",
      "no history",
    ]);
    const hard = await admin.json<Choice[]>("GET", `${member}&task=hard+task`);
    expect(hard.map(({ engine }) => engine)).toEqual([
      { runtime: "codex", model: "test-codex-dated", accountId: "codex-drain" },
      { runtime: "claude", model: "test-claude" },
    ]);
    expect(hard[0]?.score).toBeCloseTo(0.35 + 0.25 * 0.8 + 0.15 * 0.825 + 0.2 * (2 / 3) + 0.05, 12);
    expect(hard[0]?.reasons).toEqual([
      "profile primary",
      "tier 3 for hard difficulty",
      "80% quota left",
      "1/1 completed recently",
    ]);
    expect(hard[1]?.reasons).toEqual(["tier 1 for hard difficulty", "no quota data", "no history"]);
    expect(await admin.json("GET", `${member}&task=exhausted`)).toEqual([]);

    const legacy = `${path}?member=legacy`;
    expect((await admin.json<Choice[]>("GET", legacy)).map(({ engine }) => engine.runtime)).toEqual(
      ["codex", "claude"],
    );
    await admin.json("GET", legacy);
    await assertAccountAvailability(admin, server.home, member, now);
    assertStoredProfile(server.home);
  } finally {
    await server?.stop();
    rmSync(home, { recursive: true, force: true });
  }
});
