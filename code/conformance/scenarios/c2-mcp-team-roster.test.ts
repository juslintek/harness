import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { lazyBoot } from "../kit/server";

const leadToken = crypto.randomUUID();
const hiddenOnlyToken = crypto.randomUUID();
const outsideToken = crypto.randomUUID();
const unboundToken = crypto.randomUUID();
const noScopeToken = crypto.randomUUID();

function seed(db: Database): void {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home','home','Home',1),('away','away','Away',1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES ('delivery','home','Delivery',1);
    INSERT INTO members (id,org_id,kind,user_id,agent_id,model,handle,display_name,role,specialties,paused,created_at) VALUES
      ('lead','home','agent',NULL,'codex',NULL,'lead','Lead','member','[]',0,1),
      ('dev','home','agent',NULL,'codex','gpt-local','dev','Dev','member','["docs"]',0,2),
      ('human','home','human','human-user',NULL,NULL,'human','Human','member','["docs"]',0,3),
      ('specialist','home','agent',NULL,'gemini',NULL,'specialist','Specialist','member','["design"]',0,4),
      ('fallback','home','agent',NULL,'anthropic-local',NULL,'fallback','Fallback','member','[]',0,5),
      ('viewer','home','agent',NULL,'codex',NULL,'viewer','Viewer','viewer','[]',0,6),
      ('paused','home','agent',NULL,'codex',NULL,'paused','Paused','member','[]',1,7),
      ('hidden-boss','home','agent',NULL,'codex',NULL,'hidden-boss','Hidden Boss','member','[]',0,8),
      ('outside','away','agent',NULL,'codex',NULL,'outside','Outside','member','[]',0,9),
      ('hidden-leaf','home','agent',NULL,'codex',NULL,'hidden-leaf','Hidden Leaf','member','[]',0,10);
    INSERT INTO profiles (id,org_id,runtime,model,persona,skills,scope,fallbacks,card,created_at,updated_at) VALUES
      ('dev-profile','home','claude',NULL,'','[]','{}','[]',
        '{"summary":"Builds APIs","specialties":["backend"],"strengths":[],"limits":["No UI"],"preferredTaskTypes":["feature"]}',1,1),
      ('private-profile','away','private-runtime','private-model','','[]','{}','[]',NULL,1,1);
    UPDATE members SET profile_id = 'dev-profile' WHERE id = 'dev';
    UPDATE members SET profile_id = 'private-profile' WHERE id = 'fallback';
    INSERT INTO positions (id,org_id,team_id,title,member_id,reports_to,created_at) VALUES
      ('lead-pos','home',NULL,'Lead','lead',NULL,1),
      ('hidden-boss-pos','home',NULL,'Hidden Manager','hidden-boss',NULL,1),
      ('dev-pos','home','delivery','Backend','dev','lead-pos',2),
      ('dev-other-pos','home',NULL,'Mentor','dev',NULL,3),
      ('human-pos','home',NULL,'Writer','human','lead-pos',1),
      ('viewer-pos','home',NULL,'Viewer','viewer','lead-pos',1),
      ('paused-pos','home',NULL,'Paused','paused','lead-pos',1),
      ('only-hidden-pos','home',NULL,'Unavailable','paused','hidden-boss-pos',1),
      ('too-far-pos','home',NULL,'Other','hidden-leaf','only-hidden-pos',1),
      ('specialist-pos','home',NULL,'Designer','specialist','dev-pos',1),
      ('fallback-pos','home',NULL,'Support','fallback','paused-pos',1),
      ('outside-pos','away',NULL,'Private','outside','lead-pos',1);
    INSERT INTO projects (id,org_id,key,name,created_at) VALUES
      ('project','home','HOME','Home Project',1),('shared','away','SHARED','Shared Project',1),
      ('private','away','PRIVATE','Private Project',1);
    INSERT INTO grants (id,project_id,org_id,permission,granted_by,created_at)
      VALUES ('grant','shared','home','read','outside',1);
    INSERT INTO tasks (id,org_id,project_id,number,title,status,rank,assignee_id,created_by,created_at,updated_at) VALUES
      ('open','home','project',1,'Open','in_progress',1,'dev','lead',1,1),
      ('done','home','project',2,'Done','done',2,'dev','lead',1,1),
      ('cancelled','home','project',3,'Cancelled','cancelled',3,'dev','lead',1,1),
      ('shared-task','away','shared',1,'Shared','blocked',1,'dev','outside',1,1),
      ('private-task','away','private',2,'Private','todo',1,'dev','outside',1,1);
    INSERT INTO team_members (team_id, member_id) VALUES ('delivery','dev'),('delivery','human');
    INSERT INTO budgets (id,org_id,scope_kind,scope_id,monthly_usd,created_by,updated_at) VALUES
      ('org-budget','home','org','home',100,'lead',1),
      ('team-budget','home','team','delivery',4,'lead',1),
      ('member-budget','home','member','specialist',1,'lead',1),
      ('foreign-budget','away','org','away',0.1,'outside',1);
    INSERT INTO runs (id,agent_id,repo,prompt,state,created_at,member_id,charged_to) VALUES
      ('priced','codex','','fixture','done',1,'dev',NULL),
      ('charged','codex','','fixture','done',1,NULL,'human'),
      ('designer','gemini','','fixture','done',1,'specialist',NULL),
      ('foreign','codex','','fixture','done',1,'outside',NULL);
    INSERT INTO model_registry
      (provider,model_id,name,input_usd_mtok,output_usd_mtok,cache_read_usd_mtok,tool_call,reasoning,fetched_at)
      VALUES ('openai','roster-model','Fixture',2,2,NULL,0,0,unixepoch() * 1000);
  `);
  db.run(
    `INSERT INTO events
      (id,ts,run_id,kind,gen_ai_request_model,gen_ai_usage_input_tokens,reported_cost_usd) VALUES
      ('priced',?1,'priced','usage','roster-model-variant',1000000,NULL),
      ('charged',?1,'charged','usage',NULL,0,1.3),
      ('designer',?1,'designer','usage',NULL,0,1),
      ('foreign',?1,'foreign','usage',NULL,0,1000),
      ('previous',1,'priced','usage',NULL,0,50)`,
    [Date.now()],
  );
  const insert = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,?,?,?,?,?)",
  );
  for (const [bearer, scopes, member, org] of [
    [leadToken, '["board"]', "lead", "home"],
    [hiddenOnlyToken, '["board"]', "hidden-boss", "home"],
    [outsideToken, '["board"]', "outside", "away"],
    [unboundToken, '["board"]', null, null],
    [noScopeToken, '["report"]', "lead", "home"],
  ] as const) {
    insert.run(
      new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
      bearer,
      scopes,
      1,
      member,
      org,
    );
  }
}

const lazy = lazyBoot({ seed });
afterAll(() => lazy.stop());

async function roster(bearer: string, args: Record<string, unknown> = {}) {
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
      params: { name: "team_roster", arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  const { result } = await response.json();
  const text = result.content[0].text;
  return result.isError ? { error: text } : JSON.parse(text);
}

test("C2-mcp-team-roster: scoped reports, assigned work and monthly budgets [phase:2] [slice:mcp]", async () => {
  const reports = [
    {
      handle: "dev",
      position: "Backend, Mentor",
      direct: true,
      runtime: "claude",
      model: "gpt-local",
      summary: "Builds APIs",
      specialties: ["backend"],
      openTasks: 2,
      budget: "warn",
    },
    {
      handle: "human",
      position: "Writer",
      direct: true,
      runtime: null,
      model: null,
      summary: null,
      specialties: ["docs"],
      openTasks: 0,
      budget: null,
    },
    {
      handle: "specialist",
      position: "Designer",
      direct: false,
      runtime: "gemini",
      model: null,
      summary: null,
      specialties: ["design"],
      openTasks: 0,
      budget: "paused",
    },
    {
      handle: "fallback",
      position: "Support",
      direct: false,
      runtime: "anthropic-local",
      model: null,
      summary: null,
      specialties: [],
      openTasks: 0,
      budget: "ok",
    },
  ];
  expect(await roster(leadToken)).toEqual(reports);
  expect(await roster(leadToken, { team: "missing" })).toEqual(reports);
  expect(await roster(hiddenOnlyToken)).toEqual([]);
  expect(await roster(outsideToken)).toEqual([]);
  expect(await roster(unboundToken)).toEqual({ error: "token has no member" });
  expect(await roster(noScopeToken)).toEqual({ error: "token lacks board scope" });
});
