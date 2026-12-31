import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { openSeedDb } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const ownToken = crypto.randomUUID();
const emptyToken = crypto.randomUUID();
const foreignToken = crypto.randomUUID();
const unboundToken = crypto.randomUUID();
const noScopeToken = crypto.randomUUID();

const card = {
  summary: "Plans safe deploys",
  specialties: ["devops"],
  strengths: ["CI"],
  limits: ["No production access"],
  preferredTaskTypes: ["ops"],
};

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home','home','Home',1),('away','away','Away',2);
    INSERT INTO members (id, org_id, kind, user_id, agent_id, model, handle, display_name, role, created_at) VALUES
      ('own','home','agent',NULL,'claude','opus','own','Own','member',1),
      ('target','home','agent',NULL,'codex','gpt','target','Target','member',2),
      ('empty','home','agent',NULL,'legacy-runtime',NULL,'empty','Empty','member',3),
      ('crosslinked','home','agent',NULL,'local-runtime',NULL,'crosslinked','Crosslinked','member',6),
      ('human','home','human','human-user',NULL,NULL,'human','Human','member',4),
      ('foreign','away','agent',NULL,'foreign-runtime',NULL,'foreign','Foreign','member',5);
    INSERT INTO profiles (id,org_id,runtime,model,persona,skills,scope,fallbacks,card,created_at,updated_at) VALUES
      ('target-profile','home','codex','gpt','Review deploys','["deploy","review"]','{"readOnly":true}','[]',NULL,1,1),
      ('foreign-profile','away','secret-runtime',NULL,'Secret','[]','{}','[]','{"summary":"Secret card","specialties":["security"],"strengths":["secrets"],"limits":["private"],"preferredTaskTypes":["ops"]}',1,1);
    UPDATE members SET profile_id='target-profile' WHERE id='target';
    UPDATE members SET profile_id='foreign-profile' WHERE id='crosslinked';
  `);
  db.query("UPDATE profiles SET card = ? WHERE id = 'target-profile'").run(JSON.stringify(card));
  const insert = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,?,?,?,?,?)",
  );
  for (const [bearer, scopes, member, org] of [
    [ownToken, '["profile"]', "own", "home"],
    [emptyToken, '["profile"]', "empty", "home"],
    [foreignToken, '["profile"]', "foreign", "away"],
    [unboundToken, '["profile"]', null, null],
    [noScopeToken, '["report"]', "own", "home"],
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

async function get(bearer: string, args: Record<string, unknown> = {}) {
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
      params: { name: "profile_get", arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

const reply = (value: unknown) => ({ content: [{ type: "text", text: JSON.stringify(value) }] });
const denied = (text: string) => ({ isError: true, content: [{ type: "text", text }] });

test("C2-mcp-profile-get: own lazy profile, scoped teammate reads and no foreign writes [phase:2] [slice:mcp]", async () => {
  const own = { handle: "own", runtime: "claude", model: "opus", skills: [], card: null };
  const teammate = {
    handle: "target",
    runtime: "codex",
    model: "gpt",
    skills: ["deploy", "review"],
    card,
  };
  expect(await get(ownToken)).toEqual(reply(own));
  expect(await get(ownToken, { handle: "" })).toEqual(reply(own));
  expect(await get(ownToken, { handle: "@own" })).toEqual(reply(own));
  expect(await get(ownToken, { handle: "@target" })).toEqual(reply(teammate));
  expect(await get(ownToken, { handle: "empty" })).toEqual(denied("no profile"));
  expect(await get(ownToken, { handle: "crosslinked" })).toEqual(denied("no profile"));
  expect(await get(ownToken, { handle: "human" })).toEqual(denied("no agent with that handle"));
  expect(await get(ownToken, { handle: "missing" })).toEqual(denied("no agent with that handle"));
  expect(await get(foreignToken, { handle: "target" })).toEqual(
    denied("no agent with that handle"),
  );
  expect(await get(unboundToken)).toEqual(denied("token has no member"));
  expect(await get(noScopeToken)).toEqual(denied("token lacks profile scope"));

  const { home } = await lazy.get();
  const db = openSeedDb(`${home}/harness.db`);
  try {
    expect(db.query("SELECT count(*) AS n FROM profiles WHERE org_id = 'home'").get()).toEqual({
      n: 2,
    });
    expect(db.query("SELECT profile_id FROM members WHERE id = 'own'").get()).toEqual({
      profile_id: expect.any(String),
    });
    expect(db.query("SELECT profile_id FROM members WHERE id = 'empty'").get()).toEqual({
      profile_id: null,
    });
    expect(db.query("SELECT profile_id FROM members WHERE id = 'crosslinked'").get()).toEqual({
      profile_id: "foreign-profile",
    });
  } finally {
    db.close();
  }
});
