import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { lazyBoot } from "../kit/server";

const identities = {
  proposer: ["proposer", "home", "policy"],
  reviewer: ["reviewer", "home", "policy"],
  manager: ["manager", "home", "policy"],
  outsider: ["outsider", "away", "policy"],
  noScope: ["proposer", "home", "report"],
  unbound: [null, null, "policy"],
} as const;

type Caller = keyof typeof identities;
type Tool = "policy_propose" | "policy_review" | "policy_decide";

const bearers = new Map(
  (Object.keys(identities) as Caller[]).map((caller) => [caller, crypto.randomUUID()]),
);

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id,slug,name,created_at) VALUES ('home','home','Home',1),('away','away','Away',1);
    INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at) VALUES
      ('proposer','home','agent','unlinked','maker','Maker','member',1),
      ('reviewer','home','agent','unlinked','auditor','Auditor','member',1),
      ('manager','home','agent','unlinked','lead','Lead','member',1),
      ('outsider','away','agent','unlinked','away','Away','member',1);
    INSERT INTO positions (id,org_id,title,member_id,is_manager,created_at)
      VALUES ('manager-position','home','Manager','manager',1,1);
    INSERT INTO positions (id,org_id,title,member_id,reports_to,created_at)
      VALUES ('proposer-position','home','Proposer','proposer','manager-position',1);
    INSERT INTO policies (id,layer,target_id,key,value,set_by,updated_at)
      VALUES ('org-autonomy','org','home','autonomy','"supervised"','fixture',1);
  `);
  const token = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,?,?,1,?,?)",
  );
  for (const [caller, bearer] of bearers) {
    const [member, org, scope] = identities[caller];
    const hash = new Bun.CryptoHasher("sha256").update(bearer).digest("hex");
    token.run(hash, caller, JSON.stringify([scope]), member, org);
  }
}

const server = lazyBoot({ seed });
afterAll(() => server.stop());

const reply = (text: string) => ({ content: [{ type: "text", text }] });
const refused = (text: string) => ({ ...reply(text), isError: true });

async function call(caller: Caller, name: Tool, args: Record<string, unknown>) {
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
      params: { name, arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

const draft = { key: "autonomy", value: "strict", reason: "Limit unattended changes" };

async function propose(args: Record<string, unknown>) {
  const result = await call("proposer", "policy_propose", { ...draft, ...args });
  expect(result).toEqual({ content: [{ type: "text", text: expect.any(String) }] });
  const body = JSON.parse(result.content[0].text) as { proposal: string; status: string };
  expect(body).toEqual({ proposal: expect.any(String), status: "open" });
  return body.proposal;
}

test("C2-mcp-policy-workflow: checks policy scope, member binding and proposal inputs [phase:2] [slice:mcp]", async () => {
  const inputs = [
    ["policy_propose", draft],
    ["policy_review", { proposal: "missing", verdict: "approve" }],
    ["policy_decide", { proposal: "missing", decision: "approve" }],
  ] as const;
  for (const [tool, args] of inputs) {
    expect(await call("noScope", tool, args)).toEqual(refused("token lacks policy scope"));
    expect(await call("unbound", tool, args)).toEqual(refused("token has no member"));
  }

  expect(await call("proposer", "policy_propose", { ...draft, value: "wild" })).toEqual(
    refused("invalid value"),
  );
  expect(await call("proposer", "policy_propose", { ...draft, reviewers: ["@away"] })).toEqual(
    refused("no member @away"),
  );
  expect(await call("proposer", "policy_propose", { ...draft, reviewers: ["maker"] })).toEqual(
    refused("a proposer cannot review their own proposal"),
  );
});

test("C2-mcp-policy-workflow: checks review and decision authority [phase:2] [slice:mcp]", async () => {
  const proposal = await propose({ value: "full", reviewers: ["@auditor"] });
  const review = { proposal, verdict: "approve" };
  const approve = { proposal, decision: "approve" };
  expect(await call("outsider", "policy_review", review)).toEqual(refused("unknown proposal"));
  expect(await call("outsider", "policy_decide", approve)).toEqual(refused("unknown proposal"));
  expect(await call("proposer", "policy_review", review)).toEqual(
    refused("a proposer cannot review their own proposal"),
  );
  expect(await call("manager", "policy_review", review)).toEqual(
    refused("not invited to review this proposal"),
  );
  expect(await call("reviewer", "policy_decide", approve)).toEqual(
    refused("decider is not a manager of the proposer"),
  );
  expect(await call("manager", "policy_decide", approve)).toEqual(
    refused("an agent cannot approve loosening this key"),
  );
  expect(await call("manager", "policy_decide", { proposal, decision: "reject" })).toEqual(
    reply("ok"),
  );

  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"), { readonly: true });
  expect(
    db
      .query("SELECT status, decided_by, decision_reason FROM policy_proposals WHERE id = ?")
      .get(proposal),
  ).toEqual({ status: "rejected", decided_by: "manager", decision_reason: "" });
  expect(
    db.query("SELECT value FROM policies WHERE set_by = ?").get(`proposal:${proposal}`),
  ).toBeNull();
  expect(proposalWakes(db, proposal)).toContainEqual({
    member_id: "proposer",
    reason: "approval_resolved",
    caused_by: "manager",
    detail: { kind: "policy", outcome: "rejected", reason: "", proposal },
  });
});

function checkProposal(db: Database, proposal: string) {
  expect(
    db
      .query(
        "SELECT org_id, layer, target_id, key, value, reason, proposed_by FROM policy_proposals WHERE id = ?",
      )
      .get(proposal),
  ).toEqual({
    org_id: "home",
    layer: "agent",
    target_id: "proposer",
    key: "autonomy",
    value: '"strict"',
    reason: draft.reason,
    proposed_by: "proposer",
  });
  expect(
    db.query("SELECT reviewer_id FROM policy_review_requests WHERE proposal_id = ?").all(proposal),
  ).toEqual([{ reviewer_id: "reviewer" }]);
}

async function checkReviews(db: Database, proposal: string) {
  const reviews = db.query(
    "SELECT reviewer_id, verdict, comment FROM policy_reviews WHERE proposal_id = ?",
  );
  expect(await call("reviewer", "policy_review", { proposal, verdict: "reject" })).toEqual(
    reply("ok"),
  );
  expect(reviews.all(proposal)).toEqual([
    { reviewer_id: "reviewer", verdict: "reject", comment: "" },
  ]);
  const review = { proposal, verdict: "approve", comment: "Restrictions verified" };
  expect(await call("reviewer", "policy_review", review)).toEqual(reply("ok"));
  expect(reviews.all(proposal)).toEqual([
    { reviewer_id: "reviewer", verdict: "approve", comment: review.comment },
  ]);
}

function proposalWakes(db: Database, proposal: string) {
  return db
    .query<{ member_id: string; reason: string; caused_by: string; detail: string }, [string]>(
      "SELECT member_id, reason, caused_by, detail FROM wakeups WHERE json_extract(detail, '$.proposal') = ? ORDER BY reason",
    )
    .all(proposal)
    .map(({ detail, ...wake }) => ({ ...wake, detail: JSON.parse(detail) }));
}

test("C2-mcp-policy-workflow: persists reviews and settles one atomic approval [phase:2] [slice:mcp]", async () => {
  const proposal = await propose({
    layer: "org",
    target: "manager",
    reviewers: ["@auditor", "auditor"],
  });
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"));
  checkProposal(db, proposal);
  const invitation = {
    member_id: "reviewer",
    reason: "policy_review",
    caused_by: "proposer",
    detail: {
      proposal,
      excerpt: `${proposal}: @maker proposes autonomy = "strict" because "${draft.reason}"`,
    },
  };
  expect(proposalWakes(db, proposal)).toEqual([invitation]);
  await checkReviews(db, proposal);
  expect(proposalWakes(db, proposal)).toEqual([invitation]);
  const approval = await checkApproval(db, proposal);
  expect(await call("reviewer", "policy_review", { proposal, verdict: "reject" })).toEqual(
    refused("already decided"),
  );
  expect(proposalWakes(db, proposal)).toEqual([
    {
      member_id: "proposer",
      reason: "approval_resolved",
      caused_by: "manager",
      detail: { kind: "policy", outcome: "approved", reason: approval.reason, proposal },
    },
    invitation,
  ]);
});

async function checkApproval(db: Database, proposal: string) {
  const status = db.query(
    "SELECT status, decided_by, decision_reason FROM policy_proposals WHERE id = ?",
  );
  const applied = db.query(
    "SELECT value, set_by FROM policies WHERE layer = 'agent' AND target_id = 'proposer' AND key = 'autonomy'",
  );
  const approval = { proposal, decision: "approve", reason: "Accept tighter controls" };
  db.exec(`
    CREATE TRIGGER fixture_abort_policy BEFORE INSERT ON policies
    WHEN NEW.layer = 'agent' AND NEW.target_id = 'proposer' AND NEW.key = 'autonomy'
    BEGIN SELECT RAISE(ABORT, 'fixture blocks policy write'); END;
  `);
  try {
    expect(await call("manager", "policy_decide", approval)).toEqual(refused("internal error"));
    expect(status.get(proposal)).toEqual({
      status: "open",
      decided_by: null,
      decision_reason: null,
    });
    expect(applied.get()).toBeNull();
    expect(proposalWakes(db, proposal).map(({ reason }) => reason)).toEqual(["policy_review"]);
  } finally {
    db.exec("DROP TRIGGER fixture_abort_policy");
  }

  const decisions = await Promise.all([
    call("manager", "policy_decide", approval),
    call("manager", "policy_decide", approval),
  ]);
  expect(decisions).toContainEqual(reply("ok"));
  expect(decisions).toContainEqual(refused("already decided"));
  expect(status.get(proposal)).toEqual({
    status: "approved",
    decided_by: "manager",
    decision_reason: approval.reason,
  });
  expect(applied.get()).toEqual({ value: '"strict"', set_by: `proposal:${proposal}` });
  return approval;
}

test("C2-mcp-policy-workflow: rolls back when the reviewer wake write fails [phase:2] [slice:mcp]", async () => {
  const request = {
    ...draft,
    reason: "Retry after reviewer wake write failure",
    reviewers: ["@auditor"],
  };
  const { home } = await server.get();
  using db = new Database(join(home, "harness.db"));
  const writes = db.query(`
    SELECT
      (SELECT COUNT(*) FROM policy_proposals WHERE reason = ?) AS proposals,
      (SELECT COUNT(*) FROM policy_review_requests WHERE reviewer_id = 'reviewer') AS invitations,
      (SELECT COUNT(*) FROM wakeups WHERE reason = 'policy_review' AND member_id = 'reviewer') AS wakes
  `);
  const before = writes.get(request.reason);
  db.exec(`
    CREATE TRIGGER fixture_abort_policy_review_wake BEFORE INSERT ON wakeups
    WHEN NEW.reason = 'policy_review' AND NEW.member_id = 'reviewer'
    BEGIN SELECT RAISE(ABORT, 'fixture blocks reviewer wake write'); END;
  `);
  try {
    expect(await call("proposer", "policy_propose", request)).toEqual(refused("internal error"));
    expect(writes.get(request.reason)).toEqual(before);
  } finally {
    db.exec("DROP TRIGGER fixture_abort_policy_review_wake");
  }

  const proposal = await propose(request);
  expect(
    db.query("SELECT id, status FROM policy_proposals WHERE reason = ?").all(request.reason),
  ).toEqual([{ id: proposal, status: "open" }]);
  expect(
    db.query("SELECT reviewer_id FROM policy_review_requests WHERE proposal_id = ?").all(proposal),
  ).toEqual([{ reviewer_id: "reviewer" }]);
  expect(proposalWakes(db, proposal)).toEqual([
    {
      member_id: "reviewer",
      reason: "policy_review",
      caused_by: "proposer",
      detail: {
        proposal,
        excerpt: `${proposal}: @maker proposes autonomy = "strict" because "${request.reason}"`,
      },
    },
  ]);
});
