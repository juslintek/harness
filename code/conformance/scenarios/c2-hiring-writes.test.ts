import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { hireViewSchema } from "../../src/shared/hiring";
import { api } from "../kit/client";
import { fakeAgent } from "../kit/fixtures";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/orgs/home/hires";
const spec = {
  title: "Build Engineer",
  summary: "Improve CI.",
  specialty: "devops",
  mustHave: ["CI"],
  taskTypes: ["ops"],
};
const card = {
  summary: "Works on CI",
  specialties: ["devops", "backend"],
  strengths: ["CI"],
  limits: ["CSS"],
  preferredTaskTypes: ["ops"],
};
const score = { fit: 5, depth: 4, honesty: 3 };

function member(db: Database, id: string, role: string, org = "home", stepUp = false) {
  const session = seedSession(db, { stepUp });
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    [id, org, session.userId, id, id, role],
  );
  return session;
}

function request(db: Database, id: string, team: string, status: string) {
  db.run(
    `INSERT INTO hire_requests (id, org_id, team_id, requested_by, spec, status, phase_started_at, created_at, updated_at)
      VALUES (?, 'home', ?, 'requester', ?, ?, ?, 1, 1)`,
    [id, team, JSON.stringify(spec), status, Date.now()],
  );
}

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES
      ('build', 'home', 'Build', 1), ('empty', 'home', 'Empty', 1), ('auto', 'home', 'Auto', 1),
      ('reject', 'home', 'Reject', 1), ('foreign-team', 'foreign', 'Foreign', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
      ('requester', 'home', 'agent', 'unlinked', 'requester', 'Requester', 'member', 1),
      ('lead', 'home', 'agent', 'unlinked', 'lead', 'Lead', 'member', 2),
      ('collision', 'home', 'agent', 'unlinked', 'build-engineer', 'Existing', 'member', 3);
    INSERT INTO team_members (team_id, member_id) VALUES ('build', 'lead'), ('build', 'requester');
    INSERT INTO positions (id, org_id, team_id, title, member_id, is_manager, created_at)
      VALUES ('build-lead', 'home', 'build', 'Lead', 'lead', 1, 1);
    INSERT INTO projects (id, org_id, team_id, key, name, created_at)
      VALUES ('ci-project', 'home', 'build', 'CI', 'Pipelines', 1);
    INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
      ('mode', 'team', 'auto', 'hiring.decision', '"auto"', 'admin', 1),
      ('min', 'team', 'auto', 'hiring.autoMinScore', '2', 'admin', 1);
  `);
  request(db, "café", "build", "scoring");
  request(db, "automatic", "auto", "scoring");
  request(db, "rejection", "reject", "deciding");

  for (const [id, hire, status, selfCard] of [
    ["winner", "café", "answered", card],
    ["reserve", "café", "answered", null],
    ["failed", "café", "failed", null],
    ["auto-winner", "automatic", "answered", null],
    ["rejected", "rejection", "answered", null],
  ] as const) {
    db.run(
      `INSERT INTO profiles (id, org_id, runtime, model, persona, skills, scope, fallbacks, card, created_at, updated_at)
        VALUES (?, 'home', 'unlinked', 'sample-model', '', '[]', '{"readOnly":true}', '[]', ?, 1, 1)`,
      [`profile-${id}`, selfCard && JSON.stringify(selfCard)],
    );
    db.run("INSERT INTO hire_candidates (id, request_id, profile_id, status) VALUES (?, ?, ?, ?)", [
      id,
      hire,
      `profile-${id}`,
      status,
    ]);
  }
  db.exec(`
    INSERT INTO interview_questions (id, request_id, kind, body, created_at)
      VALUES ('base', 'café', 'base', 'Where would you start?', 1);
    INSERT INTO interview_answers (question_id, candidate_id, body, created_at)
      VALUES ('base', 'winner', 'Open job logs.', 2);
    INSERT INTO hire_reviewers (request_id, member_id, asked) VALUES ('café', 'lead', 1);
  `);
  return {
    admin: member(db, "admin", "admin", "home", true),
    stale: member(db, "stale", "admin"),
    requester: member(db, "human", "member"),
    viewer: member(db, "viewer", "viewer"),
    outsider: member(db, "other", "admin", "foreign", true),
  };
}

async function fixture() {
  let sessions: ReturnType<typeof seed> | undefined;
  const server = await boot({ agents: [], seed: (db) => (sessions = seed(db)) });
  if (!sessions) {
    await server.stop();
    throw new Error("Missing session fixtures");
  }
  return {
    admin: api(server, sessions.admin),
    stale: api(server, sessions.stale),
    requester: api(server, sessions.requester),
    viewer: api(server, sessions.viewer),
    outsider: api(server, sessions.outsider),
    anonymous: api(server),
    database: () => new Database(join(server.home, "harness.db")),
    stop: server.stop,
  };
}

async function expectError(response: Promise<Response>, status: number, error: string) {
  const result = await response;
  expect({ status: result.status, body: await result.json() }).toEqual({ status, body: { error } });
}

test("C2-hiring-writes checks session, origin, role, step-up and body before mutation", async () => {
  const f = await fixture();
  const base = `${path}/caf%C3%A9`;
  const scorePath = `${base}/score/winner`;
  const decidePath = `${base}/decide`;
  const missing = `${path}/missing/decide`;
  try {
    for (const [client, endpoint, status, error, body] of [
      [f.anonymous, path, 401, "unauthorized"],
      [f.outsider, path, 404, "not_found"],
      [f.viewer, path, 403, "forbidden"],
      [f.requester, scorePath, 403, "forbidden"],
      [f.outsider, scorePath, 404, "not_found"],
      [f.stale, missing, 403, "step_up_required"],
      [f.admin, missing, 404, "not_found"],
      [f.admin, decidePath, 400, "invalid body", { candidateId: null, extra: true }],
      [f.admin, decidePath, 400, "invalid body", { candidateId: "" }],
      [f.admin, decidePath, 409, "not ready to decide", { candidateId: null }],
      [f.admin, decidePath, 409, "unknown candidate", { candidateId: "rejected" }],
      [f.admin, `${base}/score/rejected`, 404, "not_found"],
      [f.admin, `${base}/score/failed`, 400, "candidate cannot be scored now", score],
    ] as const) {
      await expectError(client.call("POST", endpoint, { body }), status, error);
    }
    for (const body of [
      null,
      { ...score, depth: 2.5 },
      { ...score, fit: "5" },
      { ...score, notes: "😀".repeat(1001) },
      { ...score, extra: true },
    ]) {
      await expectError(f.admin.call("POST", scorePath, { body }), 400, "invalid body");
    }
    for (const route of [path, decidePath, scorePath]) {
      await expectError(
        f.admin.call("POST", route, { headers: { origin: "https://other.invalid" } }),
        403,
        "forbidden origin",
      );
    }
  } finally {
    await f.stop();
  }
});

test("C2-hiring-writes validates intake shape, team membership and engine eligibility", async () => {
  const f = await fixture();
  try {
    for (const body of [
      { teamId: "empty", spec, maxCandidates: null },
      { teamId: "empty", spec, maxCandidates: 4 },
      { teamId: "empty", spec: { ...spec, specialty: "design" } },
      { teamId: "empty", spec: { ...spec, taskTypes: [] } },
      { teamId: "empty", spec: { ...spec, title: "😀".repeat(61) } },
      { teamId: "empty", spec: { ...spec, unknown: true } },
    ]) {
      await expectError(f.requester.call("POST", path, { body }), 400, "invalid body");
    }
    await expectError(
      f.requester.call("POST", path, { body: { teamId: "foreign-team", spec } }),
      400,
      "unknown team",
    );
    await expectError(
      f.requester.call("POST", path, { body: { teamId: "build", spec } }),
      400,
      "this team already has an open hire request",
    );
    await expectError(
      f.requester.call("POST", path, { body: { teamId: "empty", spec } }),
      400,
      "no engine is available for this role",
    );
    expect(await f.viewer.json<unknown[]>("GET", path)).toHaveLength(3);
  } finally {
    await f.stop();
  }
});

test("C2-hiring-writes enforces requester budget before the organization filing cap", async () => {
  const f = await fixture();
  const db = f.database();
  try {
    const now = Date.now();
    db.run(`UPDATE hire_requests SET created_at = ?`, [now]);
    db.run(`
      INSERT INTO budgets (id, org_id, scope_kind, scope_id, monthly_usd, created_by, updated_at)
        VALUES ('intake-budget', 'home', 'member', 'human', 1, 'admin', 1)
    `);
    db.run(`
      INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, charged_to)
        VALUES ('charged-hire', 'unlinked', '', 'fixture', 'done', 1, 'human')
    `);
    db.run(
      `
      INSERT INTO events (id, ts, run_id, kind, reported_cost_usd)
        VALUES ('hire-spend', ?, 'charged-hire', 'usage', 2)
    `,
      [now],
    );
    const options = { body: { teamId: "empty", spec } };
    await expectError(
      f.requester.call("POST", path, options),
      400,
      "your budget is exhausted, so no new interviews can start",
    );
    await expectError(
      f.admin.call("POST", path, options),
      400,
      "this org already filed 3 hire requests in the last 24 hours",
    );
    expect(await f.viewer.json<unknown[]>("GET", path)).toHaveLength(3);
  } finally {
    db.close();
    await f.stop();
  }
});

const onboarding = [
  "# Welcome to Home, team Build",
  "",
  "You are the Build Engineer. Improve CI.",
  "Must have: CI.",
  "Task types: ops.",
  "",
  "You report to @lead.",
  "",
  "## Teammates",
  "- @requester (Requester)",
  "- @lead (Lead)",
  "",
  "## Team projects",
  "- CI: Pipelines",
  "",
  "## Policies",
  '- autonomy: "full" (default)',
  '- hiring.decision: "manager" (default)',
  "- hiring.autoMinScore: 3.5 (default)",
  "- router.allowedRuntimes: null (default)",
  "- router.failover: true (default)",
  '- router.accountPolicy: "spread" (default)',
  "- heartbeat.maxRunsPerHour: 20 (default)",
  "",
  "Use the harness MCP tools; ask @lead when blocked.",
  "",
  "## Your interview",
  "- Q: Where would you start?",
  "  A: Open job logs.",
].join("\n");

function expectHireRows(db: Database, memberId: string) {
  expect(
    db
      .query(`
      SELECT m.handle, m.kind, m.role, m.agent_id, m.model, m.profile_id, m.specialties, p.reports_to, p.title, tm.team_id
      FROM members m JOIN positions p ON p.member_id = m.id JOIN team_members tm ON tm.member_id = m.id WHERE m.id = ?
    `)
      .get(memberId),
  ).toEqual({
    handle: "build-engineer-2",
    kind: "agent",
    role: "member",
    agent_id: "unlinked",
    model: "sample-model",
    profile_id: "profile-winner",
    specialties: '["devops","backend"]',
    reports_to: "build-lead",
    title: "Build Engineer",
    team_id: "build",
  });
  expect(
    db
      .query(`
      SELECT member_id, reason, json_extract(detail, '$.requestId') AS requestId,
        json_extract(detail, '$.outcome') AS outcome
      FROM wakeups WHERE caused_by = 'hire:café' ORDER BY reason
    `)
      .all(),
  ).toEqual([
    { member_id: "requester", reason: "approval_resolved", requestId: "café", outcome: "hired" },
    { member_id: "lead", reason: "hire_decision", requestId: "café", outcome: null },
    { member_id: memberId, reason: "onboarding", requestId: "café", outcome: null },
  ]);
}

test("C2-hiring-writes upserts scores and advances the scoring phase", async () => {
  const f = await fixture();
  const base = `${path}/caf%C3%A9`;
  const db = f.database();
  try {
    const first = hireViewSchema.parse(
      await f.stale.json("POST", `${base}/score/winner`, { body: score }),
    );
    expect(first.status).toBe("scoring");
    expect(first.candidates[0]?.scorecards[0]).toMatchObject({
      ...score,
      scorerId: "stale",
      notes: "",
    });
    const updated = hireViewSchema.parse(
      await f.stale.json("POST", `${base}/score/winner`, {
        body: { ...score, depth: 5, notes: "Evidence checked" },
      }),
    );
    expect(updated.candidates[0]?.scorecards).toEqual([
      {
        scorerId: "stale",
        ...score,
        depth: 5,
        notes: "Evidence checked",
        createdAt: expect.any(Number),
      },
    ]);

    db.run("UPDATE hire_requests SET phase_started_at = ? WHERE id = 'café'", [
      Date.now() - 21 * 60_000,
    ]);
    const decision = hireViewSchema.parse(
      await f.admin.json("POST", `${base}/score/winner`, { body: score }),
    );
    expect(decision.status).toBe("deciding");
    expect(decision.candidates[0]?.systemScore).toBeCloseTo(4.5);
    expect(decision.candidates[0]?.total).toBeCloseTo(4.3);
    expect(decision.candidates[1]?.total).toBe(0);
    expect(decision.candidates[2]?.total).toBeNull();
  } finally {
    db.close();
    await f.stop();
  }
});

test("C2-hiring-writes settles concurrent decisions once and stores onboarding and wakes", async () => {
  const f = await fixture();
  const base = `${path}/caf%C3%A9`;
  const db = f.database();
  try {
    db.run("UPDATE hire_requests SET phase_started_at = ? WHERE id = 'café'", [
      Date.now() - 21 * 60_000,
    ]);
    await f.admin.json("POST", `${base}/score/winner`, { body: score });
    const results = await Promise.all([
      f.admin.call("POST", `${base}/decide`, {
        body: { candidateId: "winner", reason: "Best evidence" },
      }),
      f.admin.call("POST", `${base}/decide`, {
        body: { candidateId: "winner", reason: "Best evidence" },
      }),
    ]);
    const success = results.find((result) => result.ok);
    const conflict = results.find((result) => !result.ok);
    expect(success?.status).toBe(200);
    expect(conflict?.status).toBe(409);
    expect(await conflict?.json()).toEqual({ error: "already decided" });
    const result = (await success?.json()) as { ok: boolean; memberId: string };
    expect(result).toEqual({ ok: true, memberId: expect.any(String) });
    const view = hireViewSchema.parse(await f.viewer.json("GET", base));
    expect(view).toMatchObject({
      status: "hired",
      decidedBy: "admin",
      decisionReason: "Best evidence",
      hiredMemberId: result.memberId,
    });
    expect(view.candidates.map((candidate) => candidate.status)).toEqual([
      "hired",
      "rejected",
      "failed",
    ]);
    expect(view.candidates[0]?.profile.scope).toEqual({ readOnly: false });
    expect(view.onboarding).toBe(onboarding);
    expectHireRows(db, result.memberId);
  } finally {
    db.close();
    await f.stop();
  }
});

test("C2-hiring-writes applies auto decisions and explicit rejection", async () => {
  const f = await fixture();
  try {
    const auto = hireViewSchema.parse(
      await f.admin.json("POST", `${path}/automatic/score/auto-winner`, { body: score }),
    );
    expect(auto).toMatchObject({
      status: "hired",
      decidedBy: "policy:auto",
      decisionReason: "best total 2.40 reached 2",
      hiredMemberId: expect.any(String),
    });
    const rejected = await f.admin.json("POST", `${path}/rejection/decide`, {
      body: { candidateId: null },
    });
    expect(rejected).toEqual({ ok: true });
    const view = hireViewSchema.parse(await f.viewer.json("GET", `${path}/rejection`));
    expect(view).toMatchObject({
      status: "rejected",
      decisionReason: "",
      hiredMemberId: null,
      onboarding: null,
      candidates: [{ id: "rejected", status: "rejected" }],
    });
  } finally {
    await f.stop();
  }
});

test("C2-hiring-writes enabled fake engine distinguishes real Bun intake from Zig's unavailable transport", async () => {
  let session: ReturnType<typeof seedSession> | undefined;
  const server = await boot({
    agents: [
      {
        ...fakeAgent("hiring-fake", [], "hiring-write"),
        versionArgs: [process.execPath, "--version"],
      },
    ],
    seed(db) {
      session = seed(db).requester;
      db.run(
        "INSERT INTO agent_links (agent_id, enabled, updated_at) VALUES ('hiring-fake', 1, 1)",
      );
    },
  });
  const client = api(server, session);
  try {
    const response = await client
      .call("POST", path, { body: { teamId: "empty", spec } })
      .catch((cause) => {
        throw new Error(server.stderr(), { cause });
      });
    if (process.env.HARNESS_TARGET === "zig") {
      await expectError(Promise.resolve(response), 503, "hiring_unavailable");
      expect(await client.json<unknown[]>("GET", path)).toHaveLength(3);
    } else {
      expect(response.status).toBe(201);
      const hire = hireViewSchema.parse(await response.json());
      expect(hire).toMatchObject({
        teamId: "empty",
        status: "interviewing",
        candidates: [
          {
            status: "interviewing",
            profile: { runtime: "hiring-fake", scope: { readOnly: true } },
          },
        ],
      });
      expect(hire.questions).toHaveLength(3);
    }
  } finally {
    await server.stop();
  }
});
