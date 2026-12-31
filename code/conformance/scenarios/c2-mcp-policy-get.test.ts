import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { lazyBoot } from "../kit/server";

const token = crypto.randomUUID();
const unboundToken = crypto.randomUUID();
const noScopeToken = crypto.randomUUID();
const deletedMemberToken = crypto.randomUUID();

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home','home','Home',1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES ('team','home','Team',1);
    INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at)
      VALUES ('agent','home','agent',NULL,'agent','agent','Agent','member',1);
    INSERT INTO positions (id, org_id, team_id, title, member_id, created_at)
      VALUES ('position','home','team','Member','agent',1);
    INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
      ('harness','harness','','autonomy','"strict"','owner',1),
      ('org','org','home','autonomy','"supervised"','owner',1),
      ('team','team','team','autonomy','"full"','owner',1),
      ('agent','agent','agent','autonomy','"full"','owner',1);
  `);
  const insert = db.query(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,?,?,?,?,?)",
  );
  for (const [bearer, scopes, member, org] of [
    [token, '["policy"]', "agent", "home"],
    [unboundToken, '["policy"]', null, null],
    [noScopeToken, '["report"]', "agent", "home"],
    [deletedMemberToken, '["policy"]', "deleted-member", "home"],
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
      params: { name: "policy_get", arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

const reply = (value: unknown) => ({ content: [{ type: "text", text: JSON.stringify(value) }] });
const denied = (text: string) => ({ isError: true, content: [{ type: "text", text }] });

test("C2-mcp-policy-get: effective layer chain, filtering and token scope [phase:2] [slice:mcp]", async () => {
  expect(await get(token, { key: "autonomy" })).toEqual(
    reply([
      {
        key: "autonomy",
        value: "strict",
        layer: "harness",
        chain: [
          { layer: "harness", targetId: "", value: "strict" },
          { layer: "org", targetId: "home", value: "supervised" },
          { layer: "team", targetId: "team", value: "full" },
          { layer: "agent", targetId: "agent", value: "full" },
        ],
      },
    ]),
  );
  expect(await get(token, { key: "router.failover" })).toEqual(
    reply([{ key: "router.failover", value: true, layer: "default", chain: [] }]),
  );
  expect(await get(token, { key: "missing" })).toEqual(
    denied(
      "MCP error -32602: Input validation error: Invalid arguments for tool policy_get: unknown policy key at key",
    ),
  );
  expect(await get(unboundToken)).toEqual(denied("token has no member"));
  expect(await get(noScopeToken)).toEqual(denied("token lacks policy scope"));
  expect(await get(deletedMemberToken)).toEqual(denied("internal error"));
});
