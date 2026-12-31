import type { Database } from "bun:sqlite";
import { type Context, Hono } from "hono";
import { z } from "zod";
import { readBoundedJson } from "../../bounded-json";
import { postDurableToolJobCallback, verifyDurableToolJobCallback } from "./jobs";

const callbackBody = z.object({
  sequence: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  leaseGeneration: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  idempotencyKey: z.string().min(1).max(200),
  kind: z.enum(["progress", "result", "error"]),
  payload: z.unknown(),
});
const BODY_CAP = 64 * 1024;

function bearer(header: string | undefined): string | null {
  return /^Bearer (\S+)$/.exec(header ?? "")?.[1] ?? null;
}

async function parseCallback(
  c: Context,
): Promise<{ body: z.infer<typeof callbackBody> } | { error: string; status: 400 | 413 }> {
  const parsed = await readBoundedJson(c.req.raw, BODY_CAP);
  if ("error" in parsed) {
    return parsed.error === "too_large"
      ? { error: "callback too large", status: 413 }
      : { error: "invalid body", status: 400 };
  }
  const body = callbackBody.safeParse(parsed.body);
  return body.success && body.data.payload !== undefined
    ? { body: body.data }
    : { error: "invalid body", status: 400 };
}

function callbackResult(
  c: Context,
  result: ReturnType<typeof postDurableToolJobCallback>,
): Response {
  if (result === "unauthorized") return c.json({ error: "unauthorized" }, 401);
  if (result === "expired") return c.json({ error: "callback expired" }, 410);
  if (result === "sequence_conflict") return c.json({ error: "sequence conflict" }, 409);
  if (result === "stale") return c.json({ error: "stale job lease" }, 409);
  if (result === "terminal") return c.json({ error: "job is terminal" }, 409);
  return c.json({ accepted: result === "accepted", replay: result === "replay" });
}

export function toolJobCallbackRoutes(db: Database): Hono {
  const app = new Hono();
  app.post("/:id/callback", async (c) => {
    const id = c.req.param("id");
    const callbackToken = bearer(c.req.header("authorization")) ?? "";
    const verification = verifyDurableToolJobCallback(db, { id, callbackToken });
    if (verification) return callbackResult(c, verification);
    const parsed = await parseCallback(c);
    if ("error" in parsed) return c.json({ error: parsed.error }, parsed.status);
    const result = postDurableToolJobCallback(db, {
      id,
      callbackToken,
      ...parsed.body,
    });
    return callbackResult(c, result);
  });
  return app;
}
