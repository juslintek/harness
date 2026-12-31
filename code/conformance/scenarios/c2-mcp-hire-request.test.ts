import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { fakeAgent } from "../kit/fixtures";
import { type Booted, boot, lazyBoot } from "../kit/server";

const callers = {
  lead: ["lead", "hiring"],
  solo: ["solo", "hiring"],
  unaffiliated: ["unaffiliated", "hiring"],
  noScope: ["lead", "report"],
  unbound: [null, "hiring"],
} as const;

type Caller = keyof typeof callers;
const bearers = new Map(
  (Object.keys(callers) as Caller[]).map((caller) => [caller, crypto.randomUUID()]),
);
const spec = {
  title: "Build Engineer",
  specialty: "devops",
  summary: "Improve CI.",
  taskTypes: ["ops"],
};

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home','home','Home',1),('away','away','Away',1);
    INSERT INTO teams (id,org_id,name,created_at) VALUES
      ('build','home','Build',1),('ops','home','Operations',1),('foreign','away','Foreign',1);
    INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at) VALUES
      ('lead','home','agent','unlinked','lead','Lead','member',1),
      ('solo','home','agent','unlinked','solo','Solo','member',1),
      ('unaffiliated','home','agent','unlinked','unaffiliated','Unaffiliated','member',1);
    INSERT INTO team_members (team_id,member_id) VALUES ('build','lead'),('ops','lead'),('ops','solo');
  `);
  db.run(
    "INSERT INTO hire_requests (id,org_id,team_id,requested_by,spec,status,phase_started_at,created_at,updated_at) VALUES ('existing','home','build','lead',?,'interviewing',1,1,1)",
    [JSON.stringify({ ...spec, mustHave: [] })],
  );
  for (const [caller, bearer] of bearers) {
    const [member, scope] = callers[caller];
    db.run(
      "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,?,?,1,?,?)",
      [
        new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
        caller,
        JSON.stringify([scope]),
        member,
        member && "home",
      ],
    );
  }
}

const server = lazyBoot({ agents: [], seed });
afterAll(() => server.stop());

const refused = (text: string) => ({ isError: true, content: [{ type: "text", text }] });

async function request(server: Booted, caller: Caller, overrides: Record<string, unknown> = {}) {
  const response = await fetch(`${server.base}/mcp`, {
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
      params: { name: "hire_request", arguments: { ...spec, ...overrides } },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

test("C2-mcp-hire-request: checks scope, team selection and filing limits before creating work [phase:2] [slice:mcp]", async () => {
  const fixture = await server.get();
  expect(await request(fixture, "noScope")).toEqual(refused("token lacks hiring scope"));
  expect(await request(fixture, "unbound")).toEqual(refused("token has no member"));
  expect(await request(fixture, "unaffiliated")).toEqual(refused("you are in no team"));
  expect(await request(fixture, "lead")).toEqual(refused("you are in several teams: pass team"));
  expect(await request(fixture, "lead", { team: "Foreign" })).toEqual(
    refused("unknown team, or you are not in it"),
  );
  expect(await request(fixture, "solo", { team: "Build" })).toEqual(
    refused("unknown team, or you are not in it"),
  );
  expect(await request(fixture, "lead", { team: "Build" })).toEqual(
    refused("this team already has an open hire request"),
  );
  expect(await request(fixture, "solo")).toEqual(refused("no engine is available for this role"));
  expect(await request(fixture, "solo", { title: "😀".repeat(60) })).toEqual(
    refused("no engine is available for this role"),
  );
  for (const [invalid, field] of [
    [{ title: "😀".repeat(61) }, "title"],
    [{ taskTypes: [] }, "taskTypes"],
  ] as const) {
    const body = await request(fixture, "solo", invalid);
    expect(body.isError).toBe(true);
    expect(body.content[0].text).toContain(field);
  }

  using db = new Database(join(fixture.home, "harness.db"), { readonly: true });
  expect(db.query("SELECT id FROM hire_requests").all()).toEqual([{ id: "existing" }]);
  expect(db.query("SELECT id FROM hire_candidates").all()).toEqual([]);
});

test("C2-mcp-hire-request: intake with a discovered engine honors the configured admission gate [phase:2] [slice:mcp]", async () => {
  const fixture = await boot({
    agents: [
      {
        ...fakeAgent("hiring-fake", [], "mcp-hire-request"),
        versionArgs: [process.execPath, "--version"],
      },
    ],
    seed(db) {
      seed(db);
      db.run(
        "INSERT INTO agent_links (agent_id, enabled, updated_at) VALUES ('hiring-fake', 1, 1)",
      );
    },
  });
  try {
    const result = await request(fixture, "lead", { team: "Operations" });
    using db = new Database(join(fixture.home, "harness.db"), { readonly: true });
    if (process.env.HARNESS_TARGET === "zig") {
      expect(result).toEqual(refused("hiring_unavailable"));
      expect(db.query("SELECT id FROM hire_requests WHERE team_id = 'ops'").all()).toEqual([]);
      expect(db.query("SELECT 1 FROM hire_interview_rounds").all()).toEqual([]);
      return;
    }
    const hire = JSON.parse(result.content[0].text);
    expect(hire).toEqual({ hire: expect.any(String), status: "interviewing", candidates: 1 });
    expect(
      db.query("SELECT team_id, requested_by FROM hire_requests WHERE id = ?").get(hire.hire),
    ).toEqual({
      team_id: "ops",
      requested_by: "lead",
    });
    expect(
      db.query("SELECT id FROM interview_questions WHERE request_id = ?").all(hire.hire),
    ).toHaveLength(3);
  } finally {
    await fixture.stop();
  }
});
