import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { lazyBoot } from "../kit/server";

const identities = {
  lead: ["lead", "home", ["hiring"], null],
  requester: ["requester", "home", ["hiring"], null],
  admin: ["admin", "home", ["hiring"], null],
  away: ["away", "away", ["hiring"], null],
  noScope: ["lead", "home", ["report"], null],
  review: ["lead", "home", ["hiring_review"], null],
  reviewWithHiring: ["lead", "home", ["hiring", "hiring_review"], null],
  decisionWithoutWake: ["lead", "home", ["hiring_decide"], null],
  missingMember: [null, "home", ["hiring"], null],
  removedMember: ["removed", "home", ["hiring"], null],
  candidate: [null, "home", ["interview"], "chosen"],
} as const;

type Caller = keyof typeof identities;

const bearers = new Map(
  (Object.keys(identities) as Caller[]).map((caller) => [caller, crypto.randomUUID()]),
);

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id,slug,name,created_at) VALUES ('home','home','Home',1),('away','away','Away',1);
    INSERT INTO teams (id,org_id,name,created_at) VALUES ('build','home','Build',1),('manual','home','Manual',1);
    INSERT INTO members (id,org_id,kind,agent_id,user_id,handle,display_name,role,created_at) VALUES
      ('lead','home','agent','unlinked',NULL,'lead','Lead','member',1),
      ('requester','home','agent','unlinked',NULL,'requester','Requester','member',1),
      ('admin','home','human',NULL,'u1','admin','Admin','admin',1),
      ('away','away','agent','unlinked',NULL,'away','Away manager','member',1);
    INSERT INTO positions (id,org_id,team_id,title,member_id,is_manager,created_at) VALUES
      ('lead-position','home',NULL,'Lead','lead',1,1);
    INSERT INTO positions (id,org_id,team_id,title,member_id,reports_to,is_manager,created_at) VALUES
      ('requester-position','home','build','Requester','requester','lead-position',1,2);
    INSERT INTO policies (id,layer,target_id,key,value,set_by,updated_at)
      VALUES ('manual-mode','team','manual','hiring.decision','"human"','admin',1);
  `);
  const request = db.query(`
    INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at)
    VALUES (?,'home',?,'requester','{"title":"Build Engineer","specialty":"devops","summary":"Improve CI","mustHave":[],"taskTypes":["ops"]}',?,?,1,1)
  `);
  for (const [id, team, status] of [
    ["approve", "build", "deciding"],
    ["reject", "build", "deciding"],
    ["manual", "manual", "deciding"],
    ["early", "build", "scoring"],
  ] as const) {
    request.run(id, team, status, Date.now());
  }
  for (const [id, hire, status] of [
    ["chosen", "approve", "answered"],
    ["reserve", "approve", "answered"],
    ["failed", "approve", "failed"],
    ["rejectee", "reject", "answered"],
  ] as const) {
    db.run(
      `INSERT INTO profiles (id,org_id,runtime,persona,skills,scope,fallbacks,created_at,updated_at)
       VALUES (?,'home','unlinked','','[]','{"readOnly":true}','[]',1,1)`,
      [id],
    );
    db.run("INSERT INTO hire_candidates (id,request_id,profile_id,status) VALUES (?,?,?,?)", [
      id,
      hire,
      id,
      status,
    ]);
  }
  const token = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id,candidate_id) VALUES (?,?,?,1,?,?,?)",
  );
  for (const [caller, bearer] of bearers) {
    const [member, org, scopes, candidate] = identities[caller];
    token.run(
      new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
      bearer,
      JSON.stringify(scopes),
      member,
      org,
      candidate,
    );
  }
}

const server = lazyBoot({ seed });
afterAll(() => server.stop());

const reply = (text: string, isError = false) => ({
  ...(isError ? { isError } : {}),
  content: [{ type: "text", text }],
});
const refuse = (text: string) => reply(text, true);
const hire = { hire: "approve", candidate: "chosen" };

async function call(caller: Caller, args: Record<string, unknown>) {
  const { port } = await server.get();
  const response = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${bearers.get(caller)}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "hire_decide", arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

test("C2-mcp-hire-decide: refuses actors, candidates and phases outside the decision [phase:2] [slice:mcp]", async () => {
  for (const caller of ["candidate", "noScope", "review"] as const) {
    expect(await call(caller, hire)).toEqual(refuse("token lacks hiring scope"));
  }
  expect(await call("missingMember", hire)).toEqual(refuse("token has no member"));
  expect(await call("removedMember", hire)).toEqual(refuse("not allowed to decide"));
  expect(await call("away", hire)).toEqual(refuse("unknown hire"));
  expect(await call("requester", hire)).toEqual(refuse("not allowed to decide"));
  expect(await call("admin", { hire: "manual", candidate: "none" })).toEqual(
    refuse("this org lets only a person decide hires"),
  );
  expect(await call("lead", { hire: "early", candidate: "none" })).toEqual(
    refuse("not ready to decide"),
  );
  for (const candidate of ["failed", "rejectee", "missing", ""]) {
    expect(await call("lead", { ...hire, candidate })).toEqual(refuse("unknown candidate"));
  }
  expect(await call("lead", { ...hire, reason: "🙂".repeat(501) })).toEqual(
    refuse(
      "MCP error -32602: Input validation error: Invalid arguments for tool hire_decide: " +
        "Too big: expected string to have <=500 characters at reason",
    ),
  );
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-mcp-hire-decide: requires a started decision wake for a scoped run [phase:2] [slice:mcp]",
  async () => {
    expect(await call("reviewWithHiring", hire)).toEqual(refuse("not allowed to decide"));
    expect(await call("decisionWithoutWake", hire)).toEqual(refuse("decision wake is unavailable"));
  },
);

test("C2-mcp-hire-decide: rolls back, then settles one concurrent approval [phase:2] [slice:mcp]", async () => {
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"));
  const head = db.query(
    "SELECT status, decided_by, decision_reason, hired_member_id FROM hire_requests WHERE id = 'approve'",
  );
  const chosen = db.query("SELECT status FROM hire_candidates WHERE id = 'chosen'");
  const candidates = db.query(
    "SELECT id, status FROM hire_candidates WHERE request_id = 'approve' ORDER BY id",
  );
  const hires = db.query("SELECT id, profile_id FROM members WHERE handle = 'build-engineer'");
  db.exec(`
    CREATE TRIGGER reject_hire_write_for_test BEFORE UPDATE OF status ON hire_candidates
    WHEN NEW.id = 'chosen' AND NEW.status = 'hired'
    BEGIN SELECT RAISE(ABORT, 'fixture blocks candidate update'); END;
  `);
  expect(await call("lead", hire)).toEqual(refuse("internal error"));
  expect(head.get()).toEqual({
    status: "deciding",
    decided_by: null,
    decision_reason: null,
    hired_member_id: null,
  });
  expect(chosen.get()).toEqual({ status: "answered" });
  expect(hires.all()).toEqual([]);
  db.exec("DROP TRIGGER reject_hire_write_for_test");

  const reason = "🙂".repeat(500);
  const calls = await Promise.all([
    call("lead", { ...hire, reason }),
    call("lead", { ...hire, reason }),
  ]);
  const member = hires.get() as { id: string; profile_id: string } | null;
  expect(member).toEqual({ id: expect.any(String), profile_id: "chosen" });
  expect(calls).toContainEqual(reply(JSON.stringify({ ok: true, member: member?.id })));
  expect(calls).toContainEqual(refuse("already decided"));
  expect(head.get()).toEqual({
    status: "hired",
    decided_by: "lead",
    decision_reason: reason,
    hired_member_id: member?.id,
  });
  expect(candidates.all()).toEqual([
    { id: "chosen", status: "hired" },
    { id: "failed", status: "failed" },
    { id: "reserve", status: "rejected" },
  ]);
});

test("C2-mcp-hire-decide: a same-org admin can reject with a hiring token and no reason [phase:2] [slice:mcp]", async () => {
  expect(await call("admin", { hire: "reject", candidate: "none" })).toEqual(
    reply(JSON.stringify({ ok: true, member: null })),
  );
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  expect(
    db
      .query(
        "SELECT status, decided_by, decision_reason, hired_member_id FROM hire_requests WHERE id = 'reject'",
      )
      .get(),
  ).toEqual({
    status: "rejected",
    decided_by: "admin",
    decision_reason: "",
    hired_member_id: null,
  });
  expect(db.query("SELECT status FROM hire_candidates WHERE id = 'rejectee'").get()).toEqual({
    status: "rejected",
  });
});
