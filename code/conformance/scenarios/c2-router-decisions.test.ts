import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { type RouteDecisionView, routeDecisionViewSchema } from "../../src/shared/router";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/router/decisions";
const candidates = [
  { account: "codex-main", runtime: "codex", model: "test-model", score: 0.75, rejectedBy: null },
  { account: "codex-off", runtime: "codex", model: null, score: null, rejectedBy: "state" },
];

function seedDecisions(db: Database, ownerId: string, ts: number): void {
  db.query("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, ?, ?, ?)").run(
    "decisions-org",
    "decisions-org",
    "Decisions",
    ts,
  );
  db.query(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, 'decisions-org', 'human', ?, 'owner', 'Owner', 'owner', ?)",
  ).run("decisions-owner", ownerId, ts);
  const insert = db.query(
    "INSERT INTO route_decisions (id, run_id, ts, policy, candidates_json, chosen_account) VALUES (?, ?, ?, ?, ?, ?)",
  );
  insert.run(
    "same-b",
    "run +1",
    ts,
    "drain",
    JSON.stringify({ total: 17, candidates }),
    "codex-main",
  );
  insert.run("same-a", null, ts, "spread", "{broken", null);
  insert.run(
    "wrong-total",
    "run +1",
    ts - 1,
    "spread",
    '{"total":"99","candidates":[null,{"score":1e999,"nested":[-1e999]}]}',
    null,
  );
  insert.run(
    "wrong-array",
    "run +1",
    ts - 2,
    "spread",
    '{"total":1,"total":4,"candidates":{}}',
    null,
  );
  insert.run("null-payload", null, ts - 3, "spread", "null", null);
  for (let i = 0; i < 201; i++) {
    insert.run(`filler-${i}`, "other", ts - 4 - i, "spread", "{}", null);
  }
}

async function assertFilters(client: Api, rows: RouteDecisionView[]): Promise<void> {
  const filtered = await client.json<RouteDecisionView[]>(
    "GET",
    `${path}?runId=run+%2B1&runId=other&%6cimit=0x3&limit=1`,
  );
  expect(filtered.map(({ id }) => id)).toEqual(["same-b", "wrong-total", "wrong-array"]);
  expect(filtered[1]).toMatchObject({
    totalCandidates: 0,
    candidates: [null, { score: null, nested: [null] }],
  });
  expect(filtered[2]).toMatchObject({ totalCandidates: 4, candidates: [] });
  expect(await client.json("GET", `${path}?runId=missing`)).toEqual([]);
  expect(await client.json("GET", `${path}?runId=&limit=%202e0%20`)).toEqual(rows.slice(0, 2));
  expect(await client.json("GET", `${path}?limit=1e100`)).toHaveLength(200);
  for (const limit of ["", "%C2%A0", "0", "-1", "1.5", "1_0", "Infinity"]) {
    const response = await client.call("GET", `${path}?limit=${limit}`);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid query" });
  }
}

test("C2-router-decisions lists and decodes persisted decisions for instance admins [phase:2] [slice:router]", async () => {
  let admin!: SeededSession;
  let owner!: SeededSession;
  const ts = Date.now();
  const server = await boot({
    seed(db) {
      admin = seedSession(db, { admin: true });
      owner = seedSession(db);
      seedDecisions(db, owner.userId, ts);
    },
  });
  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    expect((await api(server, owner).call("GET", path)).status).toBe(403);

    const client = api(server, admin);
    const rows = await client.json<RouteDecisionView[]>("GET", path, { headers: { origin: null } });
    expect(rows).toHaveLength(50);
    expect(rows.slice(0, 5).map(({ id }) => id)).toEqual([
      "same-b",
      "same-a",
      "wrong-total",
      "wrong-array",
      "null-payload",
    ]);
    expect(routeDecisionViewSchema.parse(rows[0])).toEqual({
      id: "same-b",
      runId: "run +1",
      ts,
      policy: "drain",
      chosenAccount: "codex-main",
      totalCandidates: 17,
      candidates,
    });
    expect(rows[1]).toEqual({
      id: "same-a",
      runId: null,
      ts,
      policy: "spread",
      chosenAccount: null,
      totalCandidates: 0,
      candidates: [],
    });
    expect(rows[4]).toMatchObject({ totalCandidates: 0, candidates: [] });

    await assertFilters(client, rows);
  } finally {
    await server.stop();
  }
});
