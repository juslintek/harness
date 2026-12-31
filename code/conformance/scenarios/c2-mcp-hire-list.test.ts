import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { lazyBoot } from "../kit/server";

const token = crypto.randomUUID();
const outsider = crypto.randomUUID();
const noScope = crypto.randomUUID();
const reviewer = crypto.randomUUID();
const approver = crypto.randomUUID();
const laterManager = crypto.randomUUID();
const teamApprover = crypto.randomUUID();

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home','home','Home',1),('away','away','Away',2);
    INSERT INTO teams (id, org_id, name, created_at) VALUES ('build','home','Build',1),('other','away','Other',2);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
      ('reader','home','agent','reader-agent','reader','Reader','member',1),
      ('away-reader','away','agent','away-agent','away','Away','member',2),
      ('reviewer','home','agent','review-agent','reviewer','Reviewer','member',3),
      ('approver','home','agent','approve-agent','approver','Approver','member',4),
      ('later-manager','home','agent','later-agent','later-manager','Later manager','member',5),
      ('team-approver','home','agent','team-approve-agent','team-approver','Team approver','member',6),
      ('requesting-manager','home','agent','requesting-agent','requesting-manager','Requesting manager','member',7),
      ('ordinary-member','home','agent','ordinary-agent','ordinary-member','Ordinary member','member',8),
      ('null-manager','home','agent','null-agent','null-manager','Null manager','member',9);
    INSERT INTO team_members VALUES ('build','reader');
    INSERT INTO teams (id, org_id, name, created_at) VALUES
      ('review-team','home','Review',3),('manager-team','home','Managers',4),
      ('nonmanager-team','home','Nonmanagers',5),('manager-null-team','home','Manager null',6);
    INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at) VALUES
      ('review-only','home','review-team','reader','{"title":"Review","specialty":"devops","summary":"Review only"}','scoring',1,40,40),
      ('manager-request','home','manager-team','requesting-manager','{"title":"Manager request","specialty":"devops","summary":"Manager"}','interviewing',1,30,30),
      ('nonmanager-request','home','nonmanager-team','ordinary-member','{"title":"Nonmanager request","specialty":"devops","summary":"Nonmanager"}','interviewing',1,25,25),
      ('manager-null-request','home','manager-null-team','null-manager','{"title":"Manager null","specialty":"devops","summary":"Manager null"}','interviewing',1,15,15);
    INSERT INTO hire_reviewers (request_id, member_id, asked) VALUES ('review-only','reviewer',0),('open','reviewer',0);
    INSERT INTO positions (id,org_id,team_id,title,member_id,reports_to,is_manager,created_at) VALUES
      ('manager-position-1','home','manager-team','first','requesting-manager',NULL,1,1),
      ('manager-position-2','home','manager-team','second','requesting-manager',NULL,1,2),
      ('approver-position','home',NULL,'Approver','approver',NULL,0,1),
      ('later-position','home',NULL,'Later','later-manager',NULL,0,1),
      ('first-team-manager','home','nonmanager-team','First team manager','team-approver',NULL,1,1),
      ('second-team-manager','home','nonmanager-team','Second team manager','later-manager',NULL,1,2),
      ('ordinary-position','home','nonmanager-team','Ordinary','ordinary-member','later-position',0,1),
      ('requester-manager-null','home','manager-null-team','Requester manager','null-manager',NULL,1,1),
      ('null-fallback-manager','home','manager-null-team','Team manager','team-approver',NULL,1,2);
    UPDATE positions SET reports_to='approver-position' WHERE id='manager-position-1';
    UPDATE positions SET reports_to='later-position' WHERE id='manager-position-2';
    INSERT INTO profiles (id,org_id,runtime,model,persona,skills,scope,fallbacks,card,created_at,updated_at)
      VALUES ('profile','home','local',NULL,'Reviews logs','[]','{}','[]','{"summary":"Reads logs","specialties":["devops"],"strengths":["CI"],"limits":["No deploys"],"preferredTaskTypes":["ops"]}',1,1);
    INSERT INTO hire_candidates (id,request_id,profile_id,status,total) VALUES ('candidate','open','profile','answered',4.5);
    INSERT INTO interview_questions (id,request_id,candidate_id,asked_by,kind,body,created_at) VALUES ('question','open',NULL,NULL,'base','Where begin?',1);
    INSERT INTO interview_answers (question_id,candidate_id,body,created_at) VALUES ('question','candidate','Inspect the CI logs',2);
    INSERT INTO scorecards (candidate_id,scorer_id,fit,depth,honesty,notes,created_at) VALUES ('candidate','reviewer',5,4,3,'Clear evidence',3);
    INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at) VALUES
      ('open','home','build','reader','{"title":"Build","specialty":"devops","summary":"Review logs"}','interviewing',1,20,20),
      ('closed','home','build','reader','{"title":"Closed","specialty":"devops","summary":"Private"}','cancelled',1,10,10),
      ('foreign','away','other','away-reader','{"title":"Foreign","specialty":"devops","summary":"Secret"}','interviewing',1,30,30);
  `);
  const insert = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,?,?,?,?,?)",
  );
  for (const [bearer, scopes, member, org] of [
    [token, '["hiring"]', "reader", "home"],
    [outsider, '["hiring"]', "away-reader", "away"],
    [noScope, '["report"]', "reader", "home"],
    [reviewer, '["hiring"]', "reviewer", "home"],
    [approver, '["hiring"]', "approver", "home"],
    [laterManager, '["hiring"]', "later-manager", "home"],
    [teamApprover, '["hiring"]', "team-approver", "home"],
  ] as const)
    insert.run(
      new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
      bearer,
      scopes,
      1,
      member,
      org,
    );
}
const lazy = lazyBoot({ seed });
afterAll(() => lazy.stop());

const openDigest = {
  hire: "open",
  team: "build",
  title: "Build",
  specialty: "devops",
  summary: "Review logs",
  status: "interviewing",
  candidates: [
    {
      candidate: "candidate",
      runtime: "local",
      model: null,
      status: "answered",
      total: 4.5,
      card: {
        summary: "Reads logs",
        specialties: ["devops"],
        strengths: ["CI"],
        limits: ["No deploys"],
        preferredTaskTypes: ["ops"],
      },
      answers: [{ question: "Where begin?", answer: "Inspect the CI logs" }],
      scorecards: [{ by: "reviewer", fit: 5, depth: 4, honesty: 3, notes: "Clear evidence" }],
    },
  ],
};

async function list(bearer: string) {
  const { port } = await lazy.get();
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
      params: { name: "hire_list", arguments: {} },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

test("C2-mcp-hire-list: team access, closed status and org isolation [phase:2] [slice:mcp]", async () => {
  expect(await list(token)).toEqual({
    content: [{ type: "text", text: JSON.stringify([openDigest]) }],
  });
  expect(await list(outsider)).toEqual({ content: [{ type: "text", text: "[]" }] });
  expect(await list(noScope)).toEqual({
    isError: true,
    content: [{ type: "text", text: "token lacks hiring scope" }],
  });
  expect(await list(reviewer)).toEqual({
    content: [
      {
        type: "text",
        text: JSON.stringify([
          {
            hire: "review-only",
            team: "review-team",
            title: "Review",
            specialty: "devops",
            summary: "Review only",
            status: "scoring",
            candidates: [],
          },
          openDigest,
        ]),
      },
    ],
  });
  expect(await list(approver)).toEqual({
    content: [
      {
        type: "text",
        text: JSON.stringify([
          {
            hire: "manager-request",
            team: "manager-team",
            title: "Manager request",
            specialty: "devops",
            summary: "Manager",
            status: "interviewing",
            candidates: [],
          },
        ]),
      },
    ],
  });
  expect(await list(laterManager)).toEqual({ content: [{ type: "text", text: "[]" }] });
  expect(await list(teamApprover)).toEqual({
    content: [
      {
        type: "text",
        text: JSON.stringify([
          {
            hire: "nonmanager-request",
            team: "nonmanager-team",
            title: "Nonmanager request",
            specialty: "devops",
            summary: "Nonmanager",
            status: "interviewing",
            candidates: [],
          },
        ]),
      },
    ],
  });
});
