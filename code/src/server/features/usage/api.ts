import type { Database } from "bun:sqlite";
import { homedir } from "node:os";
import { join } from "node:path";
import type { UsageEfficiencyAgentRow, UsageEfficiencyView } from "../../../shared/usage";
import { appendEvent, type NewEvent } from "../logs/api";
import {
  type CodexProbeLauncher,
  type CodexProbeOpts,
  type CodexProbeResult,
  probeCandidateCodexAccounts,
  probeCodexAccount,
  startCodexQuotaProbe,
} from "./codex-probe";
import {
  insertSnapshot,
  latestQuota,
  onQuotaRecorded,
  pruneQuota,
  type QuotaInput,
  type QuotaView as QuotaViewRow,
} from "./quota";
import { type TailSource as TailSourceRow, tailSources } from "./tail";

export interface UsageRecord {
  model: string | null;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  reasoningTokens: number;
  reportedCostUsd: number | null;
  source: "acp" | "agy" | "api" | "tail";
}

const PRUNE_EVERY_MS = 24 * 60 * 60 * 1000;

export type { QuotaInput } from "./quota";
export type { CodexProbeLauncher, CodexProbeOpts, CodexProbeResult };
export { onQuotaRecorded, probeCandidateCodexAccounts, startCodexQuotaProbe };
export type TailSource = TailSourceRow;
export type QuotaView = QuotaViewRow;

export function probeAccountQuota(
  db: Database,
  accountId: string,
  opts: CodexProbeOpts,
): Promise<CodexProbeResult> {
  return probeCodexAccount(db, accountId, opts);
}

export interface UsageSummaryRow {
  key: string;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  reportedCostUsd: number | null;
  events: number;
}

const usageListeners = new Set<(runId: string | null) => void>();

export function onUsageRecorded(listener: (runId: string | null) => void): () => void {
  usageListeners.add(listener);
  return () => usageListeners.delete(listener);
}

export function recordUsage(
  db: Database,
  run: { id: string; agent: string; conversationId?: string; accountId?: string },
  records: UsageRecord[],
): void {
  // Turns arrive in separate calls; continue numbering so dedupe keys never collide.
  const base =
    db
      .query<{ n: number }, [string]>(
        "SELECT count(*) AS n FROM events WHERE run_id = ? AND kind = 'usage' AND dedupe_key LIKE 'run:%'",
      )
      .get(run.id)?.n ?? 0;
  records.forEach((r, i) => {
    const event: NewEvent = {
      kind: "usage",
      runId: run.id,
      agent: run.agent,
      ...(run.conversationId === undefined ? {} : { conversationId: run.conversationId }),
      ...(run.accountId === undefined ? {} : { accountId: run.accountId }),
      operation: "chat",
      inputTokens: r.inputTokens,
      outputTokens: r.outputTokens,
      cacheReadTokens: r.cacheReadTokens,
      cacheWriteTokens: r.cacheWriteTokens,
      reasoningTokens: r.reasoningTokens,
      source: r.source,
      dedupeKey: `run:${run.id}:${base + i}`,
      ...(r.model === null ? {} : { model: r.model }),
      ...(r.reportedCostUsd === null ? {} : { reportedCostUsd: r.reportedCostUsd }),
    };
    appendEvent(db, event);
  });
  for (const listener of usageListeners) {
    try {
      listener(run.id);
    } catch (err) {
      console.error("usage listener failed", err);
    }
  }
}

// usedPercent is 0..100; callers holding a 0..1 fraction multiply first.
export function recordQuota(db: Database, s: QuotaInput): void {
  insertSnapshot(db, s);
}

export function accountQuota(db: Database, accountId: string): QuotaView[] {
  return latestQuota(db, accountId);
}

export function defaultTailSources(harnessWorktrees?: string): TailSource[] {
  return [
    {
      name: "claude",
      glob: "*/*.jsonl",
      root: join(homedir(), ".claude", "projects"),
      ...(harnessWorktrees === undefined ? {} : { excludeCwdUnder: harnessWorktrees }),
    },
    { name: "codex", glob: "**/rollout-*.jsonl", root: join(homedir(), ".codex", "sessions") },
  ];
}

export function tailOnce(
  db: Database,
  sources: TailSource[] = defaultTailSources(),
): Promise<number> {
  return tailSources(db, sources);
}

export function startTailers(
  db: Database,
  intervalMs = 60000,
  sources: TailSource[] = defaultTailSources(),
): () => void {
  // tailSources ignores a tick while the previous sweep is still running.
  let prunedAt = 0;
  const timer = setInterval(() => {
    // The snapshot table only grows, so trim it once a day from the tick that already runs.
    if (Date.now() - prunedAt > PRUNE_EVERY_MS) {
      try {
        pruneQuota(db);
        prunedAt = Date.now();
      } catch (err) {
        console.error("quota prune failed", err);
      }
    }
    tailOnce(db, sources).catch((err: unknown) => console.error("usage tail failed", err));
  }, intervalMs);
  return () => clearInterval(timer);
}

// Codex limits come from the tailer's snapshots; no provider is probed live yet.
export function probeQuota(db: Database): Promise<QuotaView[]> {
  return Promise.resolve(latestQuota(db));
}

const GROUP_COLUMN = {
  agent: "agent",
  model: "gen_ai_request_model",
  run: "run_id",
  account: "COALESCE(account_id, 'default:' || agent)",
} as const;

interface SummaryDbRow {
  key: string | null;
  input: number;
  output: number;
  cache_read: number;
  cache_write: number;
  cost: number | null;
  events: number;
}

export function usageSummary(
  db: Database,
  by: "agent" | "model" | "run" | "account",
  sinceMs: number,
): UsageSummaryRow[] {
  const col = GROUP_COLUMN[by];
  const rows = db
    .query<SummaryDbRow, [number]>(
      `SELECT ${col} AS key,
         COALESCE(sum(gen_ai_usage_input_tokens), 0) AS input,
         COALESCE(sum(gen_ai_usage_output_tokens), 0) AS output,
         COALESCE(sum(cache_read_tokens), 0) AS cache_read,
         COALESCE(sum(cache_write_tokens), 0) AS cache_write,
         CASE WHEN count(reported_cost_usd) = count(*) THEN sum(reported_cost_usd) END AS cost,
         count(*) AS events
       FROM events WHERE kind = 'usage' AND ts >= ?
       GROUP BY ${col} ORDER BY ${col}`,
    )
    .all(sinceMs);
  return rows.map((r) => ({
    key: r.key ?? "unknown",
    inputTokens: r.input,
    outputTokens: r.output,
    cacheReadTokens: r.cache_read,
    cacheWriteTokens: r.cache_write,
    reportedCostUsd: r.cost,
    events: r.events,
  }));
}

interface EfficiencyDbRow {
  agent: string;
  runs: number;
  turns: number;
  input: number;
  output: number;
  cache_read: number;
  cache_write: number;
  cost: number | null;
}

const efficiencyMetrics = (
  runs: number,
  turns: number,
  input: number,
  output: number,
  cacheRead: number,
) => {
  const denom = input + cacheRead;
  return {
    cacheHitRate: denom > 0 ? Number((cacheRead / denom).toFixed(4)) : 0,
    avgTokensPerRun: runs > 0 ? Math.round((input + output) / runs) : 0,
    avgTurnsPerRun: runs > 0 ? Number((turns / runs).toFixed(2)) : 0,
  };
};

export function usageEfficiency(db: Database, sinceMs: number): UsageEfficiencyView {
  const agentRows = db
    .query<EfficiencyDbRow, [number]>(
      `SELECT COALESCE(agent, 'unknown') AS agent,
         COUNT(DISTINCT run_id) AS runs,
         COUNT(*) AS turns,
         COALESCE(SUM(gen_ai_usage_input_tokens), 0) AS input,
         COALESCE(SUM(gen_ai_usage_output_tokens), 0) AS output,
         COALESCE(SUM(cache_read_tokens), 0) AS cache_read,
         COALESCE(SUM(cache_write_tokens), 0) AS cache_write,
         CASE WHEN COUNT(reported_cost_usd) = COUNT(*) THEN SUM(reported_cost_usd) END AS cost
       FROM events WHERE kind = 'usage' AND ts >= ?
       GROUP BY COALESCE(agent, 'unknown') ORDER BY agent`,
    )
    .all(sinceMs);
  const byAgent: UsageEfficiencyAgentRow[] = agentRows.map((r) => ({
    agent: r.agent,
    runs: r.runs,
    turns: r.turns,
    inputTokens: r.input,
    outputTokens: r.output,
    cacheReadTokens: r.cache_read,
    cacheWriteTokens: r.cache_write,
    reportedCostUsd: r.cost,
    ...efficiencyMetrics(r.runs, r.turns, r.input, r.output, r.cache_read),
  }));
  const tot = db
    .query<Omit<EfficiencyDbRow, "agent">, [number]>(
      `SELECT COUNT(DISTINCT run_id) AS runs,
         COUNT(*) AS turns,
         COALESCE(SUM(gen_ai_usage_input_tokens), 0) AS input,
         COALESCE(SUM(gen_ai_usage_output_tokens), 0) AS output,
         COALESCE(SUM(cache_read_tokens), 0) AS cache_read,
         COALESCE(SUM(cache_write_tokens), 0) AS cache_write,
         CASE WHEN COUNT(*) > 0 AND COUNT(reported_cost_usd) = COUNT(*) THEN SUM(reported_cost_usd) END AS cost
       FROM events WHERE kind = 'usage' AND ts >= ?`,
    )
    .get(sinceMs) ?? {
    runs: 0,
    turns: 0,
    input: 0,
    output: 0,
    cache_read: 0,
    cache_write: 0,
    cost: null,
  };
  return {
    since: sinceMs,
    runs: tot.runs,
    turns: tot.turns,
    inputTokens: tot.input,
    outputTokens: tot.output,
    cacheReadTokens: tot.cache_read,
    cacheWriteTokens: tot.cache_write,
    reportedCostUsd: tot.cost,
    ...efficiencyMetrics(tot.runs, tot.turns, tot.input, tot.output, tot.cache_read),
    byAgent,
  };
}
