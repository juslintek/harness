import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/usage/efficiency";
const empty = {
  runs: 0,
  turns: 0,
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  cacheWriteTokens: 0,
  reportedCostUsd: null,
  cacheHitRate: 0,
  avgTokensPerRun: 0,
  avgTurnsPerRun: 0,
};

const recentUsage = {
  since: 10,
  runs: 2,
  turns: 3,
  inputTokens: 220,
  outputTokens: 80,
  cacheReadTokens: 280,
  cacheWriteTokens: 9,
  reportedCostUsd: expect.closeTo(0.35, 10),
  cacheHitRate: 0.56,
  avgTokensPerRun: 150,
  avgTurnsPerRun: 1.5,
  byAgent: [
    {
      agent: "claude",
      runs: 1,
      turns: 2,
      inputTokens: 120,
      outputTokens: 30,
      cacheReadTokens: 280,
      cacheWriteTokens: 9,
      reportedCostUsd: expect.closeTo(0.15, 10),
      cacheHitRate: 0.7,
      avgTokensPerRun: 150,
      avgTurnsPerRun: 2,
    },
    {
      ...empty,
      agent: "codex",
      runs: 1,
      turns: 1,
      inputTokens: 100,
      outputTokens: 50,
      reportedCostUsd: 0.2,
      avgTokensPerRun: 150,
      avgTurnsPerRun: 1,
    },
  ],
};

test("C2-usage-efficiency: aggregate turns, runs and costs by agent [phase:2] [slice:usage]", async () => {
  let admin!: SeededSession;
  let member!: SeededSession;
  const server = await boot({
    agents: [],
    seed(db) {
      admin = seedSession(db, { admin: true });
      member = seedSession(db);
      db.run(`INSERT INTO events (id, ts, run_id, agent, kind, gen_ai_usage_input_tokens,
        gen_ai_usage_output_tokens, cache_read_tokens, cache_write_tokens, reported_cost_usd) VALUES
        ('a', 10, 'r1', 'claude', 'usage', 80, 20, 120, 4, 0.1),
        ('b', 11, 'r1', 'claude', 'usage', 40, 10, 160, 5, 0.05),
        ('c', 12, 'r2', 'codex', 'usage', 100, 50, 0, 0, 0.2),
        ('d', 9, 'r2', NULL, 'usage', 1, 0, 0, 0, NULL),
        ('e', 8, NULL, 'unknown', 'usage', NULL, NULL, NULL, NULL, 0.25),
        ('f', 13, 'r3', 'other', 'log', 100, 50, 0, 0, 1)`);
    },
  });
  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    expect((await api(server, member).call("GET", path)).status).toBe(403);
    const owner = api(server, admin);
    for (const since of ["-1", "1.5", "abc", "Infinity", "9007199254740992"]) {
      const bad = await owner.call("GET", `${path}?since=${since}`);
      expect(bad.status).toBe(400);
      expect(await bad.json()).toEqual({ error: "invalid query" });
    }
    const recent = await owner.call("GET", `${path}?by=ignored&since=0xa`);
    expect(recent.status).toBe(200);
    expect(await recent.json()).toEqual(recentUsage);
    const all = await owner.call("GET", path);
    expect(await all.json()).toMatchObject({
      since: 0,
      runs: 2,
      turns: 5,
      reportedCostUsd: null,
      cacheHitRate: 0.5589,
      avgTokensPerRun: 151,
      avgTurnsPerRun: 2.5,
      byAgent: [
        { agent: "claude" },
        { agent: "codex" },
        { agent: "unknown", runs: 1, turns: 2, reportedCostUsd: null },
      ],
    });
    const none = await owner.call("GET", `${path}?since=13`);
    expect(await none.json()).toEqual({ ...empty, since: 13, byAgent: [] });
  } finally {
    await server.stop();
  }
});
