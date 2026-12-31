import type { Database } from "bun:sqlite";
import { type Context, Hono } from "hono";
import { z } from "zod";
import { haltBody, type RunDetail, type RunView, startRunBody } from "../../../shared/runs";
import { readBoundedJson } from "../../bounded-json";
import { type AuthEnv, requireInstanceAdmin, requireStepUp } from "../auth/api";
import { listRunEvents, readBody } from "../logs/api";
import { usageSummary } from "../usage/api";
import {
  AccountUnavailable,
  getRun,
  HaltedError,
  isHalted,
  killRun,
  listRuns,
  type RunDeps,
  type RunRow,
  setHalted,
  startRun,
  UnknownAgent,
} from "./api";
import {
  cancelOwnedToolJob,
  createDurableToolJob,
  getOwnedToolJob,
  listOwnedToolJobs,
  listToolJobEvents,
} from "./jobs";

const BODY_CAP = 8000;
const afterQuery = z.coerce.number().int().min(0).default(0);
const jobBody = z.object({ tool: z.string().min(1).max(128), input: z.unknown() });
const JOB_BODY_CAP = 64 * 1024;

type JobCreateResponse =
  | {
      status: 201;
      body: { job: ReturnType<typeof createDurableToolJob>["job"]; callbackToken: string };
    }
  | { status: 400 | 404 | 413; body: { error: string } };

type ParsedJobBody =
  | { body: unknown }
  | { error: "invalid body" | "job input too large"; status: 400 | 413 };

async function parseJobBody(c: Context): Promise<ParsedJobBody> {
  const parsed = await readBoundedJson(c.req.raw, JOB_BODY_CAP);
  if ("error" in parsed) {
    return parsed.error === "too_large"
      ? { error: "job input too large", status: 413 }
      : { error: "invalid body", status: 400 };
  }
  return parsed;
}

async function createJobResponse(
  db: Database,
  runId: string,
  raw: unknown,
  actorId: string,
): Promise<JobCreateResponse> {
  const run = getRun(db, runId);
  if (!run) return { status: 404, body: { error: "unknown run" } };
  const body = jobBody.safeParse(raw);
  if (!body.success || body.data.input === undefined) {
    return { status: 400, body: { error: "invalid body" } };
  }
  const inputJson = JSON.stringify(body.data.input);
  if (inputJson === undefined || Buffer.byteLength(inputJson) > JOB_BODY_CAP) {
    return { status: 413, body: { error: "job input too large" } };
  }
  const orgId =
    db
      .query<{ org_id: string | null }, [string]>("SELECT org_id FROM runs WHERE id = ?")
      .get(run.id)?.org_id ?? null;
  const created = createDurableToolJob(db, {
    id: Bun.randomUUIDv7(),
    runId: run.id,
    actorId,
    orgId,
    tool: body.data.tool,
    input: body.data.input,
  });
  return { status: 201, body: { job: created.job, callbackToken: created.callbackToken } };
}

function toolJobRoutes(db: Database): Hono<AuthEnv> {
  const app = new Hono<AuthEnv>();
  app.get("/:id/jobs", (c) => {
    const run = getRun(db, c.req.param("id"));
    if (!run) return c.json({ error: "unknown run" }, 404);
    return c.json(listOwnedToolJobs(db, c.get("actor").userId, run.id));
  });
  app.post("/:id/jobs", requireStepUp, requireInstanceAdmin, async (c) => {
    const parsed = await parseJobBody(c);
    if ("error" in parsed) return c.json({ error: parsed.error }, parsed.status);
    const result = await createJobResponse(
      db,
      c.req.param("id"),
      parsed.body,
      c.get("actor").userId,
    );
    return c.json(result.body, result.status);
  });
  app.get("/:id/jobs/:jobId", (c) => {
    const job = getOwnedToolJob(db, c.req.param("jobId"), c.get("actor").userId);
    if (!job || job.runId !== c.req.param("id")) return c.json({ error: "unknown job" }, 404);
    return c.json(job);
  });
  app.get("/:id/jobs/:jobId/events", (c) => {
    const job = getOwnedToolJob(db, c.req.param("jobId"), c.get("actor").userId);
    if (!job || job.runId !== c.req.param("id")) return c.json({ error: "unknown job" }, 404);
    const after = afterQuery.safeParse(c.req.query("after"));
    if (!after.success) return c.json({ error: "invalid after" }, 400);
    return c.json(listToolJobEvents(db, job.id, after.data));
  });
  app.post("/:id/jobs/:jobId/cancel", requireStepUp, requireInstanceAdmin, (c) => {
    const cancelled = cancelOwnedToolJob(
      db,
      c.req.param("jobId"),
      c.get("actor").userId,
      undefined,
      c.req.param("id"),
    );
    return cancelled
      ? c.json({ cancelled: true })
      : c.json({ error: "unknown or terminal job" }, 404);
  });
  return app;
}

type Tokens = { input: number; output: number };

function runView(row: RunRow, tokens: Tokens): RunView {
  return {
    id: row.id,
    memberId: row.memberId,
    agentId: row.agentId,
    model: row.model,
    repo: row.repo,
    branch: row.branch,
    prompt: row.prompt,
    state: row.state,
    reason: row.reason,
    createdAt: row.createdAt,
    startedAt: row.startedAt,
    endedAt: row.endedAt,
    inputTokens: tokens.input,
    outputTokens: tokens.output,
  };
}

function tokensFor(db: Database, runId: string): Tokens {
  const hit = usageSummary(db, "run", 0).find((u) => u.key === runId);
  return { input: hit?.inputTokens ?? 0, output: hit?.outputTokens ?? 0 };
}

export function viewRun(db: Database, row: RunRow): RunView {
  return runView(row, tokensFor(db, row.id));
}

function detail(db: Database, row: RunRow, after: number): RunDetail {
  const events = listRunEvents(db, row.id, after).map((e) => ({
    rowid: e.rowid,
    ts: e.ts,
    kind: e.kind,
    toolName: e.toolName,
    command: e.command,
    exitCode: e.exitCode,
    guardLayer: e.guardLayer,
    guardVerdict: e.guardVerdict,
    guardRule: e.guardRule,
    body: readBody(db, e.rowid)?.slice(0, BODY_CAP) ?? null,
  }));
  return { run: viewRun(db, row), events };
}

function accountErrorStatus(err: AccountUnavailable): 404 | 409 {
  return err.message === "account unavailable: unknown" ? 404 : 409;
}

async function handleStartRun(
  db: Database,
  deps: RunDeps,
  raw: unknown,
): Promise<{ status: 201 | 400 | 404 | 409; body: { id: string } | { error: string } }> {
  const body = startRunBody.safeParse(raw);
  if (!body.success) return { status: 400, body: { error: "invalid body" } };
  const { model, accountId, ...rest } = body.data;
  try {
    const id = await startRun(db, deps, {
      ...rest,
      ...(model === undefined ? {} : { model }),
      ...(accountId === undefined ? {} : { accountId }),
    });
    return { status: 201, body: { id } };
  } catch (err) {
    if (err instanceof HaltedError) return { status: 409, body: { error: err.message } };
    if (err instanceof UnknownAgent) return { status: 404, body: { error: "unknown agent" } };
    if (err instanceof AccountUnavailable) {
      return { status: accountErrorStatus(err), body: { error: err.message } };
    }
    throw err;
  }
}

export function runRoutes(db: Database, deps: RunDeps): Hono<AuthEnv> {
  const app = new Hono<AuthEnv>();
  app.get("/", (c) => {
    const totals = new Map(usageSummary(db, "run", 0).map((u) => [u.key, u]));
    return c.json(
      listRuns(db).map((row) =>
        runView(row, {
          input: totals.get(row.id)?.inputTokens ?? 0,
          output: totals.get(row.id)?.outputTokens ?? 0,
        }),
      ),
    );
  });
  app.post("/", requireStepUp, async (c) => {
    const res = await handleStartRun(db, deps, await c.req.json().catch(() => null));
    return c.json(res.body, res.status);
  });
  app.route("/", toolJobRoutes(db));
  app.get("/:id", (c) => {
    const after = afterQuery.safeParse(c.req.query("after"));
    if (!after.success) return c.json({ error: "invalid after" }, 400);
    const row = getRun(db, c.req.param("id"));
    if (!row) return c.json({ error: "unknown run" }, 404);
    return c.json(detail(db, row, after.data));
  });
  app.post("/:id/kill", requireStepUp, (c) =>
    killRun(db, c.req.param("id")) ? c.json({ ok: true }) : c.json({ error: "no live run" }, 404),
  );
  return app;
}

export function haltRoutes(db: Database): Hono<AuthEnv> {
  const app = new Hono<AuthEnv>();
  app.get("/", (c) => c.json({ halted: isHalted(db) }));
  app.post("/", requireStepUp, async (c) => {
    const body = haltBody.safeParse(await c.req.json().catch(() => null));
    if (!body.success) return c.json({ error: "invalid body" }, 400);
    setHalted(db, body.data.halted);
    return c.json({ halted: body.data.halted });
  });
  return app;
}
