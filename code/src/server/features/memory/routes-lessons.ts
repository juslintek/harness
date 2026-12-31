import type { Database } from "bun:sqlite";
import type { Hono } from "hono";
import { z } from "zod";
import type { NoteWriteFeedItem } from "../../../shared/memory";
import { parseQuery } from "../../route-kit";
import type { AuthEnv } from "../auth/api";
import { getTask } from "../board/api";
import { redact } from "../logs/api";
import { getWrite, listWrites } from "./index-log";
import { listLessons } from "./lessons";
import { decideLesson } from "./lessons-decide";
import { canRead, canWrite, diskToLocated, type Viewer } from "./paths";
import { memoryBody, memoryCtx } from "./routes-kit";
import { MemoryError } from "./store-kit";
import { revertWrite } from "./store-revert";

const base = "/orgs/:org/memory";

const writesQuery = z.object({
  agentsOnly: z.enum(["0", "1"]).optional(),
  limit: z.coerce.number().int().min(1).max(200).optional(),
});
const lessonsQuery = z.object({ status: z.enum(["pending", "accepted", "rejected"]).optional() });
const decideBody = z.object({
  decision: z.enum(["accept", "reject"]),
  reason: z.string().max(500),
  body: z.string().optional(),
});

function redactDiff(text: string | null | undefined): string | null {
  return typeof text === "string" ? redact(text) : null;
}

function feed(
  db: Database,
  orgId: string,
  viewer: Viewer,
  opts: { limit: number; agentsOnly: boolean },
): NoteWriteFeedItem[] {
  const rows = listWrites(db, orgId, { ...opts, includeGlobal: viewer.canWriteGlobal, viewer });
  const out: NoteWriteFeedItem[] = [];
  for (const w of rows) {
    const loc = diskToLocated(w.path);
    if (loc === null || !canRead(viewer, loc)) continue;
    const full = getWrite(db, orgId, w.id, viewer.canWriteGlobal);
    out.push({
      ...w,
      before: redactDiff(full?.beforeText),
      after: redactDiff(full?.afterText),
      canRevert: w.op !== "rename" && w.op !== "outside" && canWrite(viewer, loc),
    });
  }
  return out;
}

export function writeAndLessonRoutes(db: Database, home: string, app: Hono<AuthEnv>): void {
  // The feed is for human org members; a write the viewer cannot read is left out, so a project
  // they lack access to does not leak through its history. Text columns are already redacted.
  app.get(`${base}/writes`, (c) => {
    const m = memoryCtx(db, c, "member");
    if (m instanceof Response) return m;
    const q = parseQuery(c, writesQuery);
    if (q instanceof Response) return q;
    return c.json(
      feed(db, m.orgId, m.viewer, { limit: q.limit ?? 50, agentsOnly: q.agentsOnly === "1" }),
    );
  });
  app.post(`${base}/writes/:id/revert`, (c) => {
    const m = memoryCtx(db, c, "member");
    return m instanceof Response ? m : c.json(revertWrite(db, home, m.write, c.req.param("id")));
  });
  app.get(`${base}/lessons`, (c) => {
    const m = memoryCtx(db, c, "member");
    if (m instanceof Response) return m;
    const q = parseQuery(c, lessonsQuery);
    if (q instanceof Response) return q;
    const visible = listLessons(db, m.orgId, q.status).filter(
      (l) => l.projectId === null || m.viewer.projectIds.includes(l.projectId),
    );
    return c.json(
      visible.map((l) => {
        const t = getTask(db, l.taskId);
        return { ...l, task: t && { number: t.number, projectId: t.projectId, title: t.title } };
      }),
    );
  });
  app.post(`${base}/lessons/:id`, async (c) => {
    const r = await memoryBody(db, c, "admin", decideBody);
    if (r instanceof Response) return r;
    const { m, b } = r;
    const id = c.req.param("id");
    // The lesson must belong to this org, or an admin of org A could decide org B's.
    if (!listLessons(db, m.orgId).some((l) => l.id === id)) {
      throw new MemoryError("not_found", "no such lesson");
    }
    const by = { memberId: null, userId: m.userId };
    return c.json(await decideLesson(db, home, id, by, b.decision, b.reason, b.body));
  });
}
