import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { lazyBoot } from "../kit/server";

const candidate = crypto.randomUUID();
const wrongCandidateScope = crypto.randomUUID();
const closed = crypto.randomUUID();
const mismatchedOrg = crypto.randomUUID();
const foreignProfile = crypto.randomUUID();
const memberProfile = crypto.randomUUID();
const sharedProfile = crypto.randomUUID();
const answerBlocked = crypto.randomUUID();
const member = crypto.randomUUID();
const wrongMemberScope = crypto.randomUUID();

const card = {
  summary: "Backend dev",
  specialties: ["backend"],
  strengths: ["sql"],
  limits: ["no frontend"],
  preferredTaskTypes: ["feature"],
};

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home','home','Home',1),('away','away','Away',1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES ('build','home','Build',1),('other','away','Other',1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('agent','home','agent','claude','dev','Developer','member',1);
    INSERT INTO profiles (id,org_id,runtime,persona,skills,scope,fallbacks,created_at,updated_at)
      VALUES ('local-profile','home','local','','[]','{}','[]',1,1),
             ('away-profile','away','local','','[]','{}','[]',1,1),
             ('closed-profile','home','local','','[]','{}','[]',1,1),
             ('foreign-profile','away','local','','[]','{}','[]',1,1),
             ('member-profile','home','local','','[]','{}','[]',1,1),
             ('shared-profile','home','local','','[]','{}','[]',1,1),
             ('answer-blocked-profile','home','local','','[]','{}','[]',1,1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at, profile_id)
      VALUES ('other-agent','home','agent','claude','other','Other','member',1,'member-profile');
  `);
  const hire = db.query(`
    INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at)
    VALUES (?,?,?,'agent','{"title":"Build","specialty":"backend","summary":"Review logs"}',?,?,1,1)
  `);
  const now = Date.now();
  hire.run("open", "home", "build", "interviewing", now);
  hire.run("closed", "home", "build", "scoring", now);
  hire.run("away", "away", "other", "interviewing", now);
  db.exec(`
    INSERT INTO hire_candidates (id,request_id,profile_id,status) VALUES
      ('candidate','open','local-profile','interviewing'),
      ('closed-candidate','closed','closed-profile','interviewing'),
      ('away-candidate','away','away-profile','interviewing'),
      ('foreign-profile-candidate','open','foreign-profile','interviewing'),
      ('member-profile-candidate','open','member-profile','interviewing'),
      ('shared-profile-candidate','open','shared-profile','interviewing'),
      ('other-shared-profile-candidate','open','shared-profile','interviewing'),
      ('answer-blocked-candidate','open','answer-blocked-profile','interviewing');
    INSERT INTO interview_questions (id,request_id,candidate_id,kind,body,created_at) VALUES
      ('open-card','open',NULL,'base','Submit your self-description card with profile_card_submit.',1),
      ('closed-card','closed',NULL,'base','Submit your self-description card with profile_card_submit.',1),
      ('away-card','away',NULL,'base','Submit your self-description card with profile_card_submit.',1);
    CREATE TRIGGER reject_test_card BEFORE UPDATE OF card ON profiles
      WHEN NEW.card LIKE '%forced card failure%' BEGIN SELECT RAISE(ABORT, 'card failure'); END;
    CREATE TRIGGER reject_test_answer BEFORE INSERT ON interview_answers
      WHEN NEW.candidate_id = 'answer-blocked-candidate' BEGIN SELECT RAISE(ABORT, 'answer failure'); END;
  `);
  const insert = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id,candidate_id) VALUES (?,?,?,1,?,?,?)",
  );
  for (const [bearer, run, scope, memberId, orgId, candidateId] of [
    [candidate, "candidate-run", "interview", null, "home", "candidate"],
    [wrongCandidateScope, "unscoped-candidate", "profile", null, "home", "candidate"],
    [closed, "closed-run", "interview", null, "home", "closed-candidate"],
    [member, "member-run", "profile", "agent", "home", null],
    [wrongMemberScope, "unscoped-member", "interview", "agent", "home", null],
    [mismatchedOrg, "wrong-org-run", "interview", null, "away", "candidate"],
    [foreignProfile, "foreign-profile-run", "interview", null, "home", "foreign-profile-candidate"],
    [memberProfile, "member-profile-run", "interview", null, "home", "member-profile-candidate"],
    [sharedProfile, "shared-profile-run", "interview", null, "home", "shared-profile-candidate"],
    [answerBlocked, "answer-blocked-run", "interview", null, "home", "answer-blocked-candidate"],
  ] as const) {
    insert.run(
      new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
      run,
      JSON.stringify([scope]),
      memberId,
      orgId,
      candidateId,
    );
  }
}

function fixture(seedDb = seed) {
  const server = lazyBoot({ seed: seedDb });
  afterAll(() => server.stop());

  async function request(bearer: string, method: string, params: Record<string, unknown> = {}) {
    const { port } = await server.get();
    const response = await fetch(`http://127.0.0.1:${port}/mcp`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${bearer}`,
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    });
    expect(response.status).toBe(200);
    return (await response.json()).result;
  }

  const submit = (bearer: string, args: Record<string, unknown>) =>
    request(bearer, "tools/call", { name: "profile_card_submit", arguments: args });

  return { get: server.get, request, submit };
}

const validation = fixture();
const writing = fixture();
const missingQuestion = fixture((db) => {
  seed(db);
  db.exec("DELETE FROM interview_questions WHERE id = 'open-card'");
});
const siblingQuestion = fixture((db) => {
  seed(db);
  db.exec(
    "UPDATE interview_questions SET candidate_id = 'answer-blocked-candidate' WHERE id = 'open-card'",
  );
});

const reply = (text: string, isError = false) => ({
  ...(isError ? { isError } : {}),
  content: [{ type: "text", text }],
});

test("C2-mcp-profile-card-submit: scope, discovery, validation and rollback [phase:2] [slice:mcp]", async () => {
  const { get, request, submit } = validation;
  const { home } = await get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  const candidateTools = await request(candidate, "tools/list");
  const memberTools = await request(member, "tools/list");
  const definition = (tools: { name: string }[]) =>
    tools.find((tool) => tool.name === "profile_card_submit");
  expect(definition(candidateTools.tools)).toMatchObject({ inputSchema: { required: ["card"] } });
  expect(definition(memberTools.tools)).toEqual(definition(candidateTools.tools));

  expect(await submit(wrongCandidateScope, { card })).toEqual(
    reply("token lacks interview scope", true),
  );
  expect(await submit(wrongMemberScope, { card })).toEqual(
    reply("token lacks profile scope", true),
  );
  for (const token of [closed, mismatchedOrg, foreignProfile, memberProfile, sharedProfile]) {
    expect(await submit(token, { card })).toEqual(reply("interview is closed", true));
  }
  expect(await submit(candidate, {})).toEqual(
    reply(
      "MCP error -32602: Input validation error: Invalid arguments for tool profile_card_submit: Invalid input: expected record, received undefined at card",
      true,
    ),
  );
  expect(await submit(candidate, { card: { ...card, summary: "", limits: [] } })).toEqual(
    reply(
      "invalid card: summary: Too small: expected string to have >=1 characters; limits: Too small: expected array to have >=1 items",
      true,
    ),
  );
  expect(await submit(answerBlocked, { card })).toEqual(reply("internal error", true));
  expect(await submit(candidate, { card: { ...card, summary: "forced card failure" } })).toEqual(
    reply("internal error", true),
  );
  expect(db.query("SELECT id FROM profiles WHERE card IS NOT NULL").all()).toEqual([]);
  expect(db.query("SELECT question_id FROM interview_answers").all()).toEqual([]);
  expect(db.query("SELECT id FROM hire_candidates WHERE status <> 'interviewing'").all()).toEqual(
    [],
  );
});

test("C2-mcp-profile-card-submit: stores owned cards and preserves the first answer [phase:2] [slice:mcp]", async () => {
  const { get, submit } = writing;
  const { home } = await get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  const answers = db.query(
    "SELECT question_id, candidate_id, body, run_id, created_at FROM interview_answers",
  );
  const profile = db.query<{ card: string | null }, [string]>(
    "SELECT card FROM profiles WHERE id = ?",
  );
  const status = db.query("SELECT status FROM hire_candidates WHERE id = ?");
  const expectedAnswer = {
    question_id: "open-card",
    candidate_id: "candidate",
    body: "card submitted",
    run_id: "candidate-run",
    created_at: expect.any(Number),
  };
  expect(
    await submit(candidate, { card, candidateId: "away-candidate", profileId: "away-profile" }),
  ).toEqual(reply("ok"));
  const originalAnswers = answers.all();
  expect(originalAnswers).toEqual([expectedAnswer]);
  const updatedCard = { ...card, summary: "Backend and data" };
  expect(await submit(candidate, { card: updatedCard })).toEqual(reply("ok"));
  expect(JSON.parse(profile.get("local-profile")?.card ?? "null")).toEqual(updatedCard);
  expect(profile.get("away-profile")).toEqual({ card: null });
  expect(profile.get("closed-profile")).toEqual({ card: null });
  expect(answers.all()).toEqual(originalAnswers);
  expect(status.get("candidate")).toEqual({ status: "answered" });
  expect(status.get("away-candidate")).toEqual({ status: "interviewing" });
  expect(status.get("closed-candidate")).toEqual({ status: "interviewing" });

  expect(await submit(member, { card })).toEqual(reply("ok"));
  const memberCard = db
    .query<{ card: string; specialties: string }, []>(`
    SELECT p.card, m.specialties FROM members m JOIN profiles p ON p.id = m.profile_id WHERE m.id = 'agent'
  `)
    .get();
  expect(JSON.parse(memberCard?.card ?? "null")).toEqual(card);
  expect(JSON.parse(memberCard?.specialties ?? "null")).toEqual(card.specialties);
  expect(answers.all()).toEqual(originalAnswers);
});

test("C2-mcp-profile-card-submit: refuses missing and sibling-only card questions [phase:2] [slice:mcp]", async () => {
  for (const { get, submit } of [missingQuestion, siblingQuestion]) {
    const { home } = await get();
    using db = new Database(join(home, "harness.db"), { readonly: true });
    expect(await submit(candidate, { card })).toEqual(reply("unknown question", true));
    expect(
      db.query("SELECT card, card_at, updated_at FROM profiles WHERE id = 'local-profile'").get(),
    ).toEqual({
      card: null,
      card_at: null,
      updated_at: 1,
    });
    expect(db.query("SELECT question_id FROM interview_answers").all()).toEqual([]);
    expect(db.query("SELECT status FROM hire_candidates WHERE id = 'candidate'").get()).toEqual({
      status: "interviewing",
    });
  }
});
