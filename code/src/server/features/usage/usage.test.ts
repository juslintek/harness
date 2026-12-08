import type { Database } from "bun:sqlite";
import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { usageEfficiencySchema } from "../../../shared/usage";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { recordUsage, type UsageRecord, usageEfficiency, usageSummary } from "./api";

let dir: string;
let db: Database;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "harness-usage-"));
  db = openDb(join(dir, "t.db"));
  migrate(db, migrations);
});
afterEach(() => {
  db.close();
  rmSync(dir, { recursive: true, force: true });
});

const rec = (over: Partial<UsageRecord> = {}): UsageRecord => ({
  model: "m",
  inputTokens: 10,
  outputTokens: 5,
  cacheReadTokens: 2,
  cacheWriteTokens: 1,
  reasoningTokens: 0,
  reportedCostUsd: null,
  source: "acp",
  ...over,
});

test("recordUsage writes one event per record and later turns do not collide", () => {
  recordUsage(db, { id: "run1", agent: "claude" }, [rec(), rec({ reportedCostUsd: 0.25 })]);
  recordUsage(db, { id: "run1", agent: "claude" }, [rec()]);
  const keys = db
    .query<{ dedupe_key: string }, []>("SELECT dedupe_key FROM events ORDER BY rowid")
    .all()
    .map((r) => r.dedupe_key);
  expect(keys).toEqual(["run:run1:0", "run:run1:1", "run:run1:2"]);
  const [row] = usageSummary(db, "run", 0);
  expect(row).toMatchObject({ key: "run1", events: 3, inputTokens: 30, reportedCostUsd: null });
});

test("usageEfficiency aggregates turns per run, tokens per run and cache hit rate", () => {
  recordUsage(db, { id: "r1", agent: "claude" }, [
    rec({ inputTokens: 80, outputTokens: 20, cacheReadTokens: 120, reportedCostUsd: 0.1 }),
    rec({ inputTokens: 40, outputTokens: 10, cacheReadTokens: 160, reportedCostUsd: 0.05 }),
  ]);
  recordUsage(db, { id: "r2", agent: "codex" }, [
    rec({ inputTokens: 100, outputTokens: 50, cacheReadTokens: 0, reportedCostUsd: 0.2 }),
  ]);
  const eff = usageEfficiencySchema.parse(usageEfficiency(db, 0));
  expect(eff.runs).toBe(2);
  expect(eff.turns).toBe(3);
  expect(eff.avgTurnsPerRun).toBe(1.5);
  expect(eff.avgTokensPerRun).toBe(150);
  expect(eff.cacheHitRate).toBe(0.56);
  expect(eff.reportedCostUsd).toBeCloseTo(0.35, 5);
  expect(eff.byAgent).toHaveLength(2);
  expect(eff.byAgent[0]).toMatchObject({ agent: "claude", runs: 1, turns: 2, cacheHitRate: 0.7 });
  expect(eff.byAgent[1]).toMatchObject({ agent: "codex", runs: 1, turns: 1, cacheHitRate: 0 });
});
