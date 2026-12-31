import type { Database } from "bun:sqlite";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { migrate, openDb } from "../src/server/db/db";
import { migrations } from "../src/server/db/migrations";
import {
  claimToolJob,
  createDurableToolJob,
  yieldToolJob,
} from "../src/server/features/runtimes/jobs";

export const DEFAULT_POPULATIONS = [0, 250, 500, 750, 1000] as const;
export const DEFAULT_RUNS = 3;
export const DEFAULT_STABILIZE_SECONDS = 30;
export const DEFAULT_SAMPLE_SECONDS = 60;
export const DEFAULT_SAMPLE_INTERVAL_MS = 1000;
export const MAX_SLOPE_KIB_PER_SESSION = 256;

export function median(values: number[]): number {
  if (values.length === 0) throw new Error("median requires at least one sample");
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  if (sorted.length % 2) return sorted[mid] ?? 0;
  const lower = sorted[mid - 1];
  const upper = sorted[mid];
  if (lower === undefined || upper === undefined) throw new Error("median sample missing");
  return (lower + upper) / 2;
}

export function slopePerSession(points: Array<{ sessions: number; rssBytes: number }>): number {
  if (points.length < 2) throw new Error("slope requires at least two population points");
  const meanX = points.reduce((sum, p) => sum + p.sessions, 0) / points.length;
  const meanY = points.reduce((sum, p) => sum + p.rssBytes, 0) / points.length;
  const denominator = points.reduce((sum, p) => sum + (p.sessions - meanX) ** 2, 0);
  if (denominator === 0) throw new Error("slope requires distinct population points");
  const slopeBytes =
    points.reduce((sum, p) => sum + (p.sessions - meanX) * (p.rssBytes - meanY), 0) / denominator;
  return slopeBytes / 1024;
}

type Options = {
  output: string;
  runs: number;
  populations: number[];
  stabilizeSeconds: number;
  sampleSeconds: number;
  intervalMs: number;
  active: number;
};

function parseArgs(args: string[]): Options & { child: boolean } {
  const result: Options & { child: boolean } = {
    output: "",
    runs: DEFAULT_RUNS,
    populations: [...DEFAULT_POPULATIONS],
    stabilizeSeconds: DEFAULT_STABILIZE_SECONDS,
    sampleSeconds: DEFAULT_SAMPLE_SECONDS,
    intervalMs: DEFAULT_SAMPLE_INTERVAL_MS,
    active: 64,
    child: false,
  };
  const handlers: Record<string, (value: string | undefined) => void> = {
    child: () => {
      result.child = true;
    },
    output: (value) => {
      if (value) result.output = value;
    },
    runs: (value) => {
      if (value) result.runs = Number(value);
    },
    populations: (value) => {
      if (value) result.populations = value.split(",").map(Number);
    },
    "stabilize-seconds": (value) => {
      if (value) result.stabilizeSeconds = Number(value);
    },
    "sample-seconds": (value) => {
      if (value) result.sampleSeconds = Number(value);
    },
    "interval-ms": (value) => {
      if (value) result.intervalMs = Number(value);
    },
    active: (value) => {
      if (value) result.active = Number(value);
    },
  };
  for (const arg of args) {
    const [key, value] = arg.replace(/^--/, "").split("=", 2);
    const handler = key ? handlers[key] : undefined;
    if (!handler) throw new Error(`unknown benchmark argument: ${arg}`);
    handler(value);
  }
  if (!Number.isInteger(result.runs) || result.runs < 1) throw new Error("runs must be positive");
  if (
    result.populations.length < 2 ||
    result.populations.some((n) => !Number.isInteger(n) || n < 0) ||
    new Set(result.populations).size !== result.populations.length
  ) {
    throw new Error("populations must contain distinct non-negative integers");
  }
  if (
    !Number.isFinite(result.stabilizeSeconds) ||
    result.stabilizeSeconds < 0 ||
    !Number.isFinite(result.sampleSeconds) ||
    result.sampleSeconds < 1 ||
    !Number.isFinite(result.intervalMs) ||
    result.intervalMs < 1
  ) {
    throw new Error("invalid sampling window");
  }
  if (!Number.isInteger(result.active) || result.active < 0)
    throw new Error("invalid active count");
  return result;
}

function makeToolHistory(): Array<{ request: string; result: string }> {
  return Array.from({ length: 20 }, (_, i) => ({
    request: `tool-call-${i + 1}: run build step ${i + 1}`,
    result: `tool-result-${i + 1}: waiting for callback`,
  }));
}

function createPendingSession(db: Database, index: number, now: number): string {
  const actorId = "rss-benchmark-actor";
  const runId = `rss-benchmark-run-${index}`;
  db.query(
    "INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES (?, 'benchmark', '/tmp/harness-rss-benchmark', 'pending callback', 'running', ?)",
  ).run(runId, now);
  const created = createDurableToolJob(db, {
    id: `rss-benchmark-job-${index}`,
    runId,
    actorId,
    orgId: null,
    tool: "build",
    input: { history: makeToolHistory() },
    now,
    expiresAt: now + 24 * 60 * 60 * 1000,
  });
  const claimed = claimToolJob(db, created.job.id, `rss-benchmark-worker-${index}`, 60_000, now);
  if (!claimed?.leaseOwner) throw new Error(`could not claim callback-pending session ${index}`);
  if (!yieldToolJob(db, created.job.id, claimed.leaseOwner, claimed.leaseGeneration, now))
    throw new Error(`could not yield callback-pending session ${index}`);
  return created.job.id;
}

async function sleep(ms: number): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, ms));
}

async function sampleRss(options: Options): Promise<number[]> {
  if (options.stabilizeSeconds) await sleep(options.stabilizeSeconds * 1000);
  const samples: number[] = [];
  const count = Math.ceil((options.sampleSeconds * 1000) / options.intervalMs);
  for (let i = 0; i < count; i++) {
    await sleep(options.intervalMs);
    samples.push(process.memoryUsage.rss());
  }
  return samples;
}

async function samplePopulations(
  db: Database,
  options: Options,
): Promise<Array<{ sessions: number; samplesBytes: number[]; medianBytes: number }>> {
  const results: Array<{ sessions: number; samplesBytes: number[]; medianBytes: number }> = [];
  let count = 0;
  for (const population of options.populations) {
    while (count < population) createPendingSession(db, count++, Date.now());
    if (count > population) throw new Error("populations must be sorted ascending");
    const samplesBytes = await sampleRss(options);
    results.push({ sessions: population, samplesBytes, medianBytes: median(samplesBytes) });
  }
  return results;
}

async function sampleActiveLeases(
  db: Database,
  options: Options,
  sessionCount: number,
): Promise<{ leased: number; samplesBytes: number[] }> {
  const leased = Math.min(options.active, sessionCount);
  const waiting = db
    .query<{ id: string }, [number]>(
      "SELECT id FROM tool_jobs WHERE status = 'waiting' ORDER BY id LIMIT ?",
    )
    .all(leased);
  for (const [i, row] of waiting.entries())
    claimToolJob(db, row.id, `rss-active-${i}`, 60_000, Date.now());
  return { leased: waiting.length, samplesBytes: await sampleRss(options) };
}

async function child(options: Options): Promise<void> {
  if (!options.output) throw new Error("child requires --output");
  const root = mkdtempSync(join(tmpdir(), "harness-rss-run-"));
  const db = openDb(join(root, "harness.db"));
  try {
    migrate(db, migrations);
    db.query(
      "INSERT INTO users (id, email, name, instance_admin, created_at) VALUES (?, ?, ?, 1, ?)",
    ).run("rss-benchmark-actor", "rss-benchmark@example.invalid", "RSS benchmark", Date.now());
    const populationRuns = await samplePopulations(db, options);
    const active = await sampleActiveLeases(db, options, populationRuns.at(-1)?.sessions ?? 0);
    const points = populationRuns.map((p) => ({ sessions: p.sessions, rssBytes: p.medianBytes }));
    const slopeKiBPerSession = slopePerSession(points);
    const result = {
      pid: process.pid,
      bun: Bun.version,
      os: `${process.platform}/${process.arch}`,
      benchmarkScope:
        "durable callback-pending Harness tool jobs; not a full agent/server workload",
      memoryMethod: "process.memoryUsage().rss; one sample per interval after stabilization",
      payload:
        "20 persisted tool-call/result pairs in each waiting job input; callback token hash only",
      idleSessions: populationRuns,
      idleSlopeKiBPerSession: slopeKiBPerSession,
      withinIdleSlopeThreshold: slopeKiBPerSession <= MAX_SLOPE_KIB_PER_SESSION,
      activeLeaseCount: active.leased,
      activeSamplesBytes: active.samplesBytes,
      activePeakRssBytes: Math.max(...active.samplesBytes),
      activeScenario: "leased tool jobs; no execution worker is launched",
      activeIsAcceptanceProof: false,
    };
    writeFileSync(options.output, `${JSON.stringify(result)}\n`, { mode: 0o600 });
  } finally {
    db.close();
    rmSync(root, { recursive: true, force: true });
  }
}

async function parent(options: Options): Promise<void> {
  const evidenceDir = mkdtempSync(join(tmpdir(), "harness-rss-evidence-"));
  const runs: unknown[] = [];
  try {
    for (let i = 0; i < options.runs; i++) {
      const output = join(evidenceDir, `run-${i + 1}.json`);
      const args = [
        import.meta.path,
        "--child",
        `--output=${output}`,
        `--runs=1`,
        `--populations=${options.populations.join(",")}`,
        `--stabilize-seconds=${options.stabilizeSeconds}`,
        `--sample-seconds=${options.sampleSeconds}`,
        `--interval-ms=${options.intervalMs}`,
        `--active=${options.active}`,
      ];
      const proc = Bun.spawnSync([process.execPath, ...args], {
        stdout: "ignore",
        stderr: "inherit",
      });
      if (proc.exitCode !== 0) throw new Error(`benchmark child ${i + 1} exited ${proc.exitCode}`);
      runs.push(JSON.parse(readFileSync(output, "utf8")) as unknown);
    }
    const modifiedGate =
      options.runs !== DEFAULT_RUNS ||
      options.stabilizeSeconds !== DEFAULT_STABILIZE_SECONDS ||
      options.sampleSeconds !== DEFAULT_SAMPLE_SECONDS ||
      options.intervalMs !== DEFAULT_SAMPLE_INTERVAL_MS ||
      options.active !== 64 ||
      options.populations.join(",") !== DEFAULT_POPULATIONS.join(",");
    const result = {
      gate: "<=256 KiB/session process RSS slope; 3 independent runs",
      samplingMatchesAcceptanceProfile: !modifiedGate,
      acceptanceEligible: false,
      evidenceDir,
      options,
      runs,
    };
    console.log(JSON.stringify(result, null, 2));
    if (modifiedGate) console.error("NON-ACCEPTANCE RUN: altered sampling/population parameters");
  } catch (error) {
    rmSync(evidenceDir, { recursive: true, force: true });
    throw error;
  }
}

if (import.meta.main) {
  const options = parseArgs(Bun.argv.slice(2));
  if (options.child) await child(options);
  else await parent(options);
}
