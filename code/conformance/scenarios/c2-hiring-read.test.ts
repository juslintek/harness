import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { HireView } from "../../src/shared/hiring";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const spec: HireView["spec"] = {
  title: "Build engineer",
  specialty: "devops",
  summary: "Review CI logs",
  mustHave: ["Zig"],
  taskTypes: ["ops"],
};

const card = {
  summary: "Builds and reviews",
  specialties: ["devops"],
  strengths: ["CI"],
  limits: ["No deploys"],
  preferredTaskTypes: ["ops"],
};

const hire: HireView = {
  id: "café",
  orgId: "home",
  teamId: "build",
  requestedBy: "home-viewer",
  spec,
  status: "hired",
  phaseStartedAt: 60,
  decidedBy: "home-viewer",
  decisionReason: "Good fit",
  hiredMemberId: "new-member",
  onboarding: "Read the docs",
  createdAt: 20,
  candidates: [
    {
      id: "primary",
      status: "hired",
      systemScore: 0.75,
      total: 4.5,
      profile: {
        id: "profile",
        orgId: "home",
        runtime: "local",
        model: null,
        persona: "Reviews CI",
        skills: ["logs"],
        scope: { readOnly: true },
        fallbacks: [{ runtime: "other", model: null }],
        card: {
          summary: card.summary,
          specialties: ["devops"],
          strengths: card.strengths,
          limits: card.limits,
          preferredTaskTypes: ["ops"],
        },
        cardAt: 43,
      },
      answers: [
        { questionId: "followup", body: 'Check the "error" log', runId: null, createdAt: 40 },
        { questionId: "base", body: "CI logs", runId: "interview-run", createdAt: 42 },
      ],
      scorecards: [
        { scorerId: "home-viewer", fit: 5, depth: 4, honesty: 3, notes: "Clear", createdAt: 50 },
      ],
    },
    {
      id: "reserve",
      status: "rejected",
      systemScore: null,
      total: null,
      profile: {
        id: "reserve-profile",
        orgId: "home",
        runtime: "other",
        model: "model",
        persona: "",
        skills: [],
        scope: { readOnly: false },
        fallbacks: [],
        card: null,
        cardAt: null,
      },
      answers: [],
      scorecards: [],
    },
  ],
  questions: [
    {
      id: "base",
      candidateId: null,
      askedBy: null,
      kind: "base",
      body: "Start where?",
      createdAt: 30,
    },
    {
      id: "followup",
      candidateId: "primary",
      askedBy: "home-viewer",
      kind: "followup",
      body: "Which log?",
      createdAt: 35,
    },
  ],
  reviewers: [
    { memberId: "home-viewer", asked: true },
    { memberId: "alternate", asked: false },
  ],
};

const cancelled: HireView = {
  ...hire,
  id: "later",
  status: "cancelled",
  phaseStartedAt: 21,
  decidedBy: null,
  decisionReason: null,
  hiredMemberId: null,
  onboarding: null,
  createdAt: 21,
  candidates: [],
  questions: [],
  reviewers: [],
};

function seedHires(db: Database): void {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1),
      ('empty', 'empty', 'Empty', 1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES
      ('build', 'home', 'Build', 1), ('foreign-team', 'foreign', 'Build', 1);
  `);
  db.run(
    `INSERT INTO hire_requests (id, org_id, team_id, requested_by, spec, status, phase_started_at,
      decided_by, decision_reason, hired_member_id, onboarding, created_at, updated_at) VALUES
      ('café', 'home', 'build', 'home-viewer', ?1, 'hired', 60,
        'home-viewer', 'Good fit', 'new-member', 'Read the docs', 20, 60),
      ('z-tie', 'home', 'build', 'home-viewer', ?1, 'cancelled', 21, NULL, NULL, NULL, NULL, 21, 21),
      ('later', 'home', 'build', 'home-viewer', ?1, 'cancelled', 21, NULL, NULL, NULL, NULL, 21, 21),
      ('secret', 'foreign', 'foreign-team', 'foreign-viewer', ?1, 'cancelled', 61,
        NULL, NULL, NULL, NULL, 61, 61)`,
    [JSON.stringify(spec)],
  );
  db.run(
    `INSERT INTO profiles (id, org_id, runtime, model, persona, skills, scope, fallbacks, card,
      card_at, created_at, updated_at) VALUES
      ('profile', 'home', 'local', NULL, 'Reviews CI', '["logs"]', '{"readOnly":true}',
        '[{"runtime":"other","model":null}]', ?, 43, 21, 43),
      ('reserve-profile', 'home', 'other', 'model', '', '[]', '{"readOnly":false}', '[]',
        NULL, NULL, 21, 21)`,
    [JSON.stringify(card)],
  );
  db.exec(`
    INSERT INTO hire_candidates (id, request_id, profile_id, status, system_score, total) VALUES
      ('primary', 'café', 'profile', 'hired', 0.75, 4.5),
      ('reserve', 'café', 'reserve-profile', 'rejected', NULL, NULL);
    INSERT INTO interview_questions (id, request_id, candidate_id, asked_by, kind, body, created_at) VALUES
      ('base', 'café', NULL, NULL, 'base', 'Start where?', 30),
      ('followup', 'café', 'primary', 'home-viewer', 'followup', 'Which log?', 35);
    INSERT INTO interview_answers (question_id, candidate_id, body, run_id, created_at) VALUES
      ('base', 'primary', 'CI logs', 'interview-run', 42),
      ('followup', 'primary', 'Check the "error" log', NULL, 40);
    INSERT INTO scorecards (candidate_id, scorer_id, fit, depth, honesty, notes, created_at) VALUES
      ('primary', 'home-viewer', 5, 4, 3, 'Clear', 50);
    INSERT INTO hire_reviewers (request_id, member_id, asked) VALUES
      ('café', 'home-viewer', 1), ('café', 'alternate', 0);
  `);
}

function addViewer(db: Database, org: string, session: SeededSession): void {
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
      VALUES (?, ?, 'human', ?, ?, ?, 'viewer', 1)`,
    [`${org}-viewer`, org, session.userId, org, org],
  );
}

async function expectHidden(client: Api, path: string): Promise<void> {
  const response = await client.call("GET", path);
  expect(response.status).toBe(404);
  expect(await response.json()).toEqual({ error: "not_found" });
}

test("Hiring reads return full persisted views only to members of the requested org", async () => {
  let home: SeededSession | undefined;
  let foreign: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      seedHires(db);
      home = seedSession(db);
      foreign = seedSession(db);
      addViewer(db, "home", home);
      addViewer(db, "empty", home);
      addViewer(db, "foreign", foreign);
    },
  });
  const path = "/api/orgs/home/hires";
  const detail = `${path}/${encodeURIComponent(hire.id)}`;
  const viewer = api(server, home);
  const stranger = api(server, foreign);
  try {
    expect(await viewer.json("GET", path)).toEqual([
      cancelled,
      { ...cancelled, id: "z-tie" },
      hire,
    ]);
    expect(await viewer.json("GET", detail)).toEqual(hire);
    expect(await viewer.json("GET", "/api/orgs/empty/hires")).toEqual([]);
    expect((await api(server).call("GET", path)).status).toBe(401);
    expect((await api(server).call("GET", detail)).status).toBe(401);
    await expectHidden(stranger, path);
    await expectHidden(stranger, detail);
    await expectHidden(viewer, `${path}/secret`);
    await expectHidden(viewer, "/api/orgs/foreign/hires");
    await expectHidden(viewer, "/api/orgs/foreign/hires/secret");
    await expectHidden(viewer, "/api/orgs/empty/hires/caf%C3%A9");
  } finally {
    await server.stop();
  }
});
