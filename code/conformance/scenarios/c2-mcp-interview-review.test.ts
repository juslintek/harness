import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { lazyBoot } from "../kit/server";

const reviewer = crypto.randomUUID();
const otherReviewer = crypto.randomUUID();
const outsider = crypto.randomUUID();
const admin = crypto.randomUUID();
const away = crypto.randomUUID();
const noScope = crypto.randomUUID();
const noMember = crypto.randomUUID();
const removed = crypto.randomUUID();

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id,slug,name,created_at) VALUES ('home','home','Home',1),('away','away','Away',1);
    INSERT INTO teams (id,org_id,name,created_at) VALUES ('build','home','Build',1);
    INSERT INTO members (id,org_id,kind,agent_id,user_id,handle,display_name,role,created_at) VALUES
      ('r1','home','agent','fake',NULL,'r1','Reviewer one','member',1),
      ('r2','home','agent','fake',NULL,'r2','Reviewer two','member',1),
      ('outsider','home','agent','fake',NULL,'out','Outsider','member',1),
      ('admin','home','human',NULL,'u1','admin','Admin','admin',1),
      ('away','away','agent','fake',NULL,'away','Away reviewer','member',1);
    INSERT INTO profiles (id,org_id,runtime,persona,skills,scope,fallbacks,created_at,updated_at)
      VALUES ('profile','home','interview-fixture','Reviews logs','[]','{}','[]',1,1);
  `);
  const hire = db.query(`
    INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at)
    VALUES (?,'home','build','r1','{"title":"Build","specialty":"devops","summary":"Review logs","mustHave":[],"taskTypes":["ops"]}','followups',?,1,1)
  `);
  const now = Date.now();
  hire.run("questions", now);
  hire.run("ratings", now);
  hire.run("queued", now);
  db.exec(`
    INSERT INTO hire_candidates (id,request_id,profile_id,status) VALUES
      ('one','questions','profile','answered'),('two','questions','profile','answered'),
      ('failed-question','questions','profile','failed'),
      ('rated','ratings','profile','answered'),('failed-rating','ratings','profile','failed'),
      ('probe','queued','profile','answered');
    INSERT INTO hire_reviewers (request_id,member_id) VALUES
      ('questions','r1'),('questions','r2'),('questions','removed'),('ratings','r1'),('ratings','r2'),
      ('queued','r1'),('queued','r2');
  `);
  const token = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,?,?,1,?,?)",
  );
  for (const [bearer, scope, member, org] of [
    [reviewer, "hiring", "r1", "home"],
    [otherReviewer, "hiring", "r2", "home"],
    [outsider, "hiring", "outsider", "home"],
    [admin, "hiring", "admin", "home"],
    [away, "hiring", "away", "away"],
    [noScope, "report", "r1", "home"],
    [noMember, "hiring", null, "home"],
    [removed, "hiring", "removed", "home"],
  ] as const) {
    token.run(
      new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
      bearer,
      JSON.stringify([scope]),
      member,
      org,
    );
  }
}

const server = lazyBoot({ seed });
afterAll(() => server.stop());

const reply = (text: string, isError = false) => ({
  ...(isError ? { isError } : {}),
  content: [{ type: "text", text }],
});
const ok = reply("ok");
const refuse = (text: string) => reply(text, true);
const rating = { hire: "ratings", candidate: "rated", fit: 4, depth: 3, honesty: 5 };

async function call(
  bearer: string,
  name: "interview_ask" | "interview_pass" | "interview_score",
  args: Record<string, unknown>,
) {
  const { port } = await server.get();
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

test("C2-mcp-interview-review: records one trimmed question per reviewer and live candidate [phase:2] [slice:mcp]", async () => {
  const args = { hire: "questions", candidate: "one", question: "\u00a0 Inspect CI logs? \u3000" };
  expect(await call(noScope, "interview_ask", args)).toEqual(refuse("token lacks hiring scope"));
  expect(await call(noMember, "interview_ask", args)).toEqual(refuse("token has no member"));
  expect(await call(away, "interview_ask", args)).toEqual(refuse("unknown hire"));
  expect(await call(outsider, "interview_ask", args)).toEqual(
    refuse("not a reviewer of this request"),
  );
  expect(await call(admin, "interview_pass", { hire: "questions" })).toEqual(
    refuse("not a reviewer of this request"),
  );
  expect(await call(reviewer, "interview_ask", { ...args, candidate: "rated" })).toEqual(
    refuse("unknown candidate"),
  );
  expect(await call(reviewer, "interview_ask", { ...args, candidate: "failed-question" })).toEqual(
    refuse("unknown candidate"),
  );
  for (const question of [" \u3000 ", "🙂".repeat(501)]) {
    expect(await call(reviewer, "interview_ask", { ...args, question })).toEqual(
      refuse("question must be 1 to 1000 characters"),
    );
  }
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  const questions = db.query(
    "SELECT candidate_id, asked_by, kind, body FROM interview_questions WHERE request_id = 'questions' ORDER BY rowid",
  );
  const asked = db.query(
    "SELECT asked FROM hire_reviewers WHERE request_id = 'questions' AND member_id = 'r1'",
  );
  expect(questions.all()).toEqual([]);
  const duplicates = await Promise.all([
    call(reviewer, "interview_ask", args),
    call(reviewer, "interview_ask", args),
  ]);
  expect(duplicates).toContainEqual(ok);
  expect(duplicates).toContainEqual(refuse("already asked this candidate"));
  expect(asked.get()).toEqual({ asked: 0 });
  expect(
    await call(reviewer, "interview_ask", { ...args, candidate: "two", question: "Compare runs?" }),
  ).toEqual(ok);
  expect(asked.get()).toEqual({ asked: 1 });
  expect(questions.all()).toEqual([
    { candidate_id: "one", asked_by: "r1", kind: "followup", body: "Inspect CI logs?" },
    { candidate_id: "two", asked_by: "r1", kind: "followup", body: "Compare runs?" },
  ]);
});

async function checkScoreRefusals() {
  expect(await call(away, "interview_score", rating)).toEqual(refuse("unknown hire"));
  expect(await call(outsider, "interview_score", rating)).toEqual(
    refuse("not allowed to score this request"),
  );
  expect(
    await call(reviewer, "interview_score", { ...rating, candidate: "failed-rating" }),
  ).toEqual(refuse("candidate cannot be scored now"));
  expect(
    await call(reviewer, "interview_score", {
      ...rating,
      fit: 0,
      depth: 2.5,
      notes: "🙂".repeat(1001),
    }),
  ).toEqual(
    refuse(
      "MCP error -32602: Input validation error: Invalid arguments for tool interview_score: " +
        "Too small: expected number to be >=1 at fit\n" +
        "Invalid input: expected int, received number at depth\n" +
        "Too big: expected string to have <=1000 characters at notes",
    ),
  );
}

test("C2-mcp-interview-review: passes into scoring and settles only after invited reviews [phase:2] [slice:mcp]", async () => {
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  const status = db.query("SELECT status FROM hire_requests WHERE id = 'ratings'");
  const cards = db.query(
    "SELECT scorer_id, fit, depth, honesty, notes FROM scorecards ORDER BY scorer_id",
  );
  const pass = { hire: "ratings" };

  expect(await call(reviewer, "interview_score", rating)).toEqual(
    refuse("candidate cannot be scored now"),
  );
  expect(await call(outsider, "interview_pass", pass)).toEqual(
    refuse("not a reviewer of this request"),
  );
  expect(await call(reviewer, "interview_pass", pass)).toEqual(ok);
  expect(status.get()).toEqual({ status: "followups" });
  expect(await call(otherReviewer, "interview_pass", pass)).toEqual(ok);
  expect(status.get()).toEqual({ status: "scoring" });
  expect(await call(otherReviewer, "interview_pass", pass)).toEqual(
    refuse("follow-ups are not open"),
  );
  await checkScoreRefusals();
  expect(cards.all()).toEqual([]);
  expect(await call(admin, "interview_score", rating)).toEqual(ok);
  expect(await call(reviewer, "interview_score", rating)).toEqual(ok);
  expect(
    await call(reviewer, "interview_score", { ...rating, depth: 2, notes: "Needs detail" }),
  ).toEqual(ok);
  expect(status.get()).toEqual({ status: "scoring" });
  expect(await call(otherReviewer, "interview_score", rating)).toEqual(ok);
  expect(status.get()).toEqual({ status: "deciding" });
  expect(await call(reviewer, "interview_score", rating)).toEqual(
    refuse("candidate cannot be scored now"),
  );
  expect(cards.all()).toEqual([
    { scorer_id: "admin", fit: 4, depth: 3, honesty: 5, notes: "" },
    { scorer_id: "r1", fit: 4, depth: 2, honesty: 5, notes: "Needs detail" },
    { scorer_id: "r2", fit: 4, depth: 3, honesty: 5, notes: "" },
  ]);
  const totals = db
    .query<{ system_score: number; total: number }, []>(
      "SELECT system_score, total FROM hire_candidates WHERE id = 'rated'",
    )
    .get();
  expect(totals?.system_score).toBe(0);
  expect(totals?.total).toBeCloseTo(7 / 3);
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-mcp-interview-review: refuses an invite left behind by a removed Zig member [phase:2] [slice:mcp]",
  async () => {
    expect(await call(removed, "interview_pass", { hire: "questions" })).toEqual(
      refuse("token has no member"),
    );
    const { home } = await server.get();
    using db = new Database(join(home, "harness.db"), { readonly: true });
    expect(db.query("SELECT asked FROM hire_reviewers WHERE member_id = 'removed'").get()).toEqual({
      asked: 0,
    });
  },
);

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-mcp-interview-review: rolls back a failed follow-up transition before retrying [phase:2] [slice:mcp]",
  async () => {
    const { home } = await server.get();
    using db = new Database(join(home, "harness.db"));
    const phase = db.query("SELECT status FROM hire_requests WHERE id = 'queued'");
    const asked = db.query(
      "SELECT asked FROM hire_reviewers WHERE request_id = 'queued' AND member_id = 'r2'",
    );
    const rounds = db.query(
      "SELECT candidate_id, kind FROM hire_interview_rounds WHERE candidate_id = 'probe'",
    );
    expect(
      await call(reviewer, "interview_ask", {
        hire: "queued",
        candidate: "probe",
        question: "Compare reports?",
      }),
    ).toEqual(ok);
    db.exec(`
      CREATE TRIGGER reject_phase_for_test BEFORE UPDATE OF status ON hire_requests
      WHEN NEW.id = 'queued' AND NEW.status = 'answering'
      BEGIN SELECT RAISE(ABORT, 'fixture blocks phase update'); END;
    `);
    expect(await call(otherReviewer, "interview_pass", { hire: "queued" })).toEqual(
      refuse("internal error"),
    );
    expect(phase.get()).toEqual({ status: "followups" });
    expect(asked.get()).toEqual({ asked: 0 });
    expect(rounds.all()).toEqual([]);
    db.exec("DROP TRIGGER reject_phase_for_test");
    expect(await call(otherReviewer, "interview_pass", { hire: "queued" })).toEqual(ok);
    expect(phase.get()).toEqual({ status: "answering" });
    expect(asked.get()).toEqual({ asked: 1 });
    expect(rounds.all()).toEqual([{ candidate_id: "probe", kind: "followup" }]);
  },
);
