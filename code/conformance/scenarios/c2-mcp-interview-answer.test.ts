import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { lazyBoot } from "../kit/server";

const candidate = crypto.randomUUID();
const followup = crypto.randomUUID();
const outsider = crypto.randomUUID();
const member = crypto.randomUUID();
const unscoped = crypto.randomUUID();
const failed = crypto.randomUUID();
const closed = crypto.randomUUID();

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home','home','Home',1),('away','away','Away',1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES ('build','home','Build',1),('other','away','Other',1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('reviewer','home','agent','review-agent','reviewer','Reviewer','member',1);
    INSERT INTO profiles (id,org_id,runtime,persona,skills,scope,fallbacks,created_at,updated_at)
      VALUES ('profile','home','local','Reviews logs','[]','{}','[]',1,1),
             ('away-profile','away','local','Reviews logs','[]','{}','[]',1,1);
  `);
  const hire = db.query(`
    INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at)
    VALUES (?,?,?,'reviewer','{"title":"Build","specialty":"devops","summary":"Review logs"}',?,?,1,1)
  `);
  const now = Date.now();
  hire.run("base", "home", "build", "interviewing", now);
  hire.run("followups", "home", "build", "answering", now);
  hire.run("closed", "home", "build", "scoring", now);
  hire.run("foreign", "away", "other", "interviewing", now);
  db.exec(`
    INSERT INTO hire_candidates (id,request_id,profile_id,status) VALUES
      ('candidate','base','profile','interviewing'),
      ('other-candidate','base','profile','interviewing'),
      ('failed-candidate','base','profile','failed'),
      ('followup-candidate','followups','profile','interviewing'),
      ('closed-candidate','closed','profile','interviewing'),
      ('away-candidate','foreign','away-profile','interviewing');
    INSERT INTO interview_questions (id,request_id,candidate_id,kind,body,created_at) VALUES
      ('q1','base',NULL,'base','Where begin?',1),
      ('q2','base','candidate','base','What next?',2),
      ('other-question','base','other-candidate','base','Private question?',3),
      ('base-unanswered','followups',NULL,'base','Any gaps?',4),
      ('followup-question','followups','followup-candidate','followup','How do you check?',5),
      ('closed-question','closed',NULL,'base','Finished?',6);
  `);
  const insert = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id,candidate_id) VALUES (?,?,?,1,?,?,?)",
  );
  for (const [bearer, run, scope, memberId, org, candidateId] of [
    [candidate, "candidate-run", "interview", null, "home", "candidate"],
    [followup, "followup-run", "interview", null, "home", "followup-candidate"],
    [outsider, "away-run", "interview", null, "away", "away-candidate"],
    [member, "member-run", "interview", "reviewer", "home", null],
    [unscoped, "unscoped-run", "report", null, "home", "candidate"],
    [failed, "failed-run", "interview", null, "home", "failed-candidate"],
    [closed, "closed-run", "interview", null, "home", "closed-candidate"],
  ] as const) {
    insert.run(
      new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
      run,
      JSON.stringify([scope]),
      memberId,
      org,
      candidateId,
    );
  }
}

function fixture() {
  const lazy = lazyBoot({ seed });
  afterAll(() => lazy.stop());

  async function call(bearer: string, args: Record<string, unknown>) {
    const { port } = await lazy.get();
    return fetch(`http://127.0.0.1:${port}/mcp`, {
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
        params: { name: "interview_answer", arguments: args },
      }),
    });
  }

  async function result(bearer: string, args: Record<string, unknown>) {
    const response = await call(bearer, args);
    expect(response.status).toBe(200);
    return (await response.json()).result;
  }

  return { call, result, get: lazy.get };
}

const validation = fixture();
const writing = fixture();

const reply = (text: string, isError = false) => ({
  ...(isError ? { isError } : {}),
  content: [{ type: "text", text }],
});

test("C2-mcp-interview-answer: validates scope, question ownership and interview phase [phase:2] [slice:mcp]", async () => {
  const { call, result } = validation;
  const answer = { question: "q1", answer: "Inspect the logs" };
  const unauthorized = await call(crypto.randomUUID(), answer);
  expect(unauthorized.status).toBe(401);
  expect(await unauthorized.text()).toBe("unauthorized");
  expect(await result(member, answer)).toEqual(reply("token has no candidate", true));
  expect(await result(unscoped, answer)).toEqual(reply("token lacks interview scope", true));
  expect(await result(outsider, answer)).toEqual(reply("unknown question", true));
  expect(await result(candidate, { ...answer, question: "followup-question" })).toEqual(
    reply("unknown question", true),
  );
  expect(await result(candidate, { ...answer, question: "other-question" })).toEqual(
    reply("question is for another candidate", true),
  );
  expect(await result(failed, answer)).toEqual(reply("interview is closed", true));
  expect(await result(closed, { ...answer, question: "closed-question" })).toEqual(
    reply("interview is closed", true),
  );
  const prefix =
    "MCP error -32602: Input validation error: Invalid arguments for tool interview_answer: ";
  expect(await result(candidate, { answer: "" })).toEqual(
    reply(
      `${prefix}Invalid input: expected string, received undefined at question\nToo small: expected string to have >=1 characters at answer`,
      true,
    ),
  );
  expect(await result(candidate, { ...answer, answer: "🙂".repeat(2001) })).toEqual(
    reply(`${prefix}Too big: expected string to have <=2000 characters at answer`, true),
  );

  const { home } = await validation.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  expect(db.query("SELECT COUNT(*) AS count FROM interview_answers").get()).toEqual({ count: 0 });
});

test("C2-mcp-interview-answer: stores original answer and completes each round [phase:2] [slice:mcp]", async () => {
  const { result } = writing;
  const { home } = await writing.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  const status = db.query("SELECT status FROM hire_candidates WHERE id = ?");
  const answers = db.query(`
    SELECT question_id, candidate_id, body, run_id, created_at
    FROM interview_answers ORDER BY question_id
  `);
  const first = { question: "q1", answer: "Inspect the logs" };
  const longAnswer = "🙂".repeat(2000);
  expect(await result(candidate, first)).toEqual(reply("ok"));
  const [stored] = answers.all();
  expect(stored).toEqual({
    question_id: "q1",
    candidate_id: "candidate",
    body: first.answer,
    run_id: "candidate-run",
    created_at: expect.any(Number),
  });
  expect(status.get("candidate")).toEqual({ status: "interviewing" });
  expect(await result(candidate, { ...first, answer: "Replace the original" })).toEqual(
    reply("ok"),
  );
  expect(answers.all()).toEqual([stored]);
  expect(await result(candidate, { question: "q2", answer: longAnswer })).toEqual(reply("ok"));
  expect(status.get("candidate")).toEqual({ status: "answered" });
  expect(status.get("other-candidate")).toEqual({ status: "interviewing" });

  expect(await result(followup, { question: "followup-question", answer: "Compare runs" })).toEqual(
    reply("ok"),
  );
  expect(status.get("followup-candidate")).toEqual({ status: "answered" });
  expect(answers.all()).toEqual([
    {
      question_id: "followup-question",
      candidate_id: "followup-candidate",
      body: "Compare runs",
      run_id: "followup-run",
      created_at: expect.any(Number),
    },
    stored,
    {
      question_id: "q2",
      candidate_id: "candidate",
      body: longAnswer,
      run_id: "candidate-run",
      created_at: expect.any(Number),
    },
  ]);
});
