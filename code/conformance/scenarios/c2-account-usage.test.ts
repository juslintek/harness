import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/agents/claude/accounts/named%3Ausage/usage";
const hour = 3_600_000;
const emptyTotals = {
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  cacheWriteTokens: 0,
  reasoningTokens: 0,
  reportedCostUsd: null,
  estimatedCostUsd: 0,
  unpricedEvents: 0,
  events: 0,
};

const dayOf = (ts: number) => new Date(ts).toISOString().slice(0, 10);

function seedUsage(db: Database, older: number, recent: number, reset: number): void {
  db.run(`INSERT INTO agent_accounts (id, runtime, kind, label, state, created_at, updated_at) VALUES
    ('named:usage', 'claude', 'login', 'fixture', 'removed', 1, 1),
    ('other', 'claude', 'login', 'other', 'active', 1, 1)`);
  db.run(`INSERT INTO model_registry (provider, model_id, name, input_usd_mtok, output_usd_mtok,
    cache_read_usd_mtok, context_window, tool_call, reasoning, fetched_at) VALUES
    ('anthropic', 'priced', 'Broad prefix', 2, 0, NULL, 200000, 1, 1, 1),
    ('anthropic', 'priced-pro', 'Longest prefix', 3, 10, 0.25, 200000, 1, 1, 1)`);
  const event = db.query(`INSERT INTO events (id, ts, agent, account_id, kind, gen_ai_request_model,
    gen_ai_usage_input_tokens, gen_ai_usage_output_tokens, cache_read_tokens, cache_write_tokens,
    reasoning_tokens, reported_cost_usd) VALUES (?, ?, 'claude', ?, ?, ?, ?, ?, ?, ?, ?, ?)`);
  event.run("old", older, "named:usage", "usage", null, 3, 0, 0, 0, 0, 1.25);
  event.run(
    "longest",
    recent,
    "named:usage",
    "usage",
    "priced-pro-dated",
    1e6,
    1e5,
    1e6,
    9,
    11,
    null,
  );
  event.run("fallback", recent, "named:usage", "usage", "priced", 5e5, 0, 5e5, 0, 0, null);
  event.run("unpriced", recent, "named:usage", "usage", "unknown", 1, 0, 0, 0, 0, null);
  event.run("reported", recent, "named:usage", "usage", "unknown", 2, 0, 0, 0, 0, 2.5);
  event.run("future", reset + 1, "named:usage", "usage", null, 5, 0, 0, 0, 0, 0.5);
  event.run("other", recent, "other", "usage", "priced", 100, 0, 0, 0, 0, null);
  event.run("other-kind", recent, "named:usage", "log", "priced", 100, 0, 0, 0, 0, null);
  event.run("legacy", recent, null, "usage", "priced", 5e5, 0, 0, 0, 0, null);
  event.run("default", recent, "default:claude", "usage", "priced", 5e5, 0, 0, 0, 0, null);
}

function seedQuota(db: Database, now: number, reset: number): void {
  const quota = db.query(`INSERT INTO quota_snapshots
    (id, provider, account_id, window, used_percent, resets_at, source, ts)
    VALUES (?, ?, ?, ?, ?, ?, 'probe', ?)`);
  quota.run("first", "claude", "named:usage", "primary", 20, reset, now - hour / 4);
  quota.run("last", "codex", "named:usage", "primary", 42, reset, now - hour / 4);
  quota.run("full", "codex", "named:usage", "five_hour", 100, reset, now - hour);
  quota.run("expired", "claude", "named:usage", "secondary", 100, now - hour, now);
  quota.run("other", "claude", "other", "primary", 90, reset, now);
  quota.run("legacy", "claude", null, "legacy", 33, reset, now);
}

async function checkErrors(owner: Api): Promise<void> {
  for (const [url, error] of [
    ["/api/agents/unknown/accounts/named%3Ausage/usage", "unknown agent"],
    ["/api/agents/codex/accounts/named%3Ausage/usage", "account not found"],
    ["/api/agents/claude/accounts/missing/usage", "account not found"],
  ] as const) {
    const response = await owner.call("GET", url);
    expect(response.status).toBe(404);
    expect(await response.json()).toEqual({ error });
  }
  for (const value of ["", "+%C2%A0", "1.5", "-1", "abc", "Infinity"]) {
    const response = await owner.call("GET", `${path}?since=${value}`);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid query" });
  }
}

const recentTotals = {
  ...emptyTotals,
  inputTokens: 1_500_003,
  outputTokens: 100_000,
  cacheReadTokens: 1_500_000,
  cacheWriteTokens: 9,
  reasoningTokens: 11,
  estimatedCostUsd: 8.75,
  unpricedEvents: 1,
  events: 4,
};

async function checkFilteredUsage(
  owner: Api,
  now: number,
  recent: number,
  reset: number,
): Promise<void> {
  const filteredTotals = {
    ...recentTotals,
    inputTokens: 1_500_008,
    estimatedCostUsd: 9.25,
    events: 5,
  };
  const report = await owner.json("GET", `${path}?%73ince=0x${recent.toString(16)}&since=bad`);
  expect(report).toMatchObject({
    accountId: "named:usage",
    runtime: "claude",
    totals: filteredTotals,
    windows: [
      { window: "five_hour", usedPercent: 100, resetsAt: reset, ...recentTotals },
      { window: "primary", usedPercent: null, resetsAt: reset, ...recentTotals },
      { window: "secondary", usedPercent: null, resetsAt: now - hour, ...recentTotals },
    ],
  });
  expect(await owner.json("GET", `${path}?since=1e100`)).toMatchObject({
    totals: emptyTotals,
    byDay: [],
  });
}

async function checkFullUsage(owner: Api, now: number, older: number): Promise<void> {
  expect(await owner.json("GET", path)).toMatchObject({
    totals: { ...recentTotals, inputTokens: 1_500_011, estimatedCostUsd: 10.5, events: 6 },
    byDay: expect.arrayContaining([
      {
        day: dayOf(older),
        ...emptyTotals,
        inputTokens: 3,
        reportedCostUsd: 1.25,
        estimatedCostUsd: 1.25,
        events: 1,
      },
    ]),
    windows: expect.arrayContaining([
      {
        window: "secondary",
        usedPercent: null,
        resetsAt: now - hour,
        ...recentTotals,
        inputTokens: 1_500_006,
        estimatedCostUsd: 10,
        events: 5,
      },
    ]),
  });
}

async function checkDefaultUsage(owner: Api, recent: number, reset: number): Promise<void> {
  const defaultTotals = {
    ...emptyTotals,
    inputTokens: 1_000_000,
    estimatedCostUsd: 2,
    events: 2,
  };
  expect(await owner.json("GET", "/api/agents/%63laude/accounts/default:claude/usage")).toEqual({
    accountId: "default:claude",
    runtime: "claude",
    totals: defaultTotals,
    byDay: [{ day: dayOf(recent), ...defaultTotals }],
    windows: [{ window: "legacy", usedPercent: 33, resetsAt: reset, ...defaultTotals }],
  });
}

test("C2-account-usage [phase:2] [slice:agents] reports scoped usage and quota to admins", async () => {
  let admin: SeededSession | undefined;
  let plain: SeededSession | undefined;
  const now = Date.now();
  const reset = now + hour;
  const recent = reset - 5 * hour;
  const older = now - 48 * hour;
  const server = await boot({
    seed(db) {
      admin = seedSession(db, { admin: true });
      plain = seedSession(db);
      seedUsage(db, older, recent, reset);
      seedQuota(db, now, reset);
    },
  });
  const owner = api(server, admin);
  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    const forbidden = await api(server, plain).call("GET", path);
    expect(forbidden.status).toBe(403);
    expect(await forbidden.json()).toEqual({ error: "forbidden" });
    await checkErrors(owner);
    await checkFilteredUsage(owner, now, recent, reset);
    await checkFullUsage(owner, now, older);
    await checkDefaultUsage(owner, recent, reset);
  } finally {
    await server.stop();
  }
});
