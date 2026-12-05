import type { Database } from "bun:sqlite";
import { type Context, Hono } from "hono";
import {
  commentBody,
  createTaskBody,
  depBody,
  moveBody,
  type ProjectMemberView,
  type TaskView,
  taskListQuery,
  taskPatchBody,
} from "../../../shared/board";
import { defined, forbidden, notFound, parseBody, parseQuery, routeError } from "../../route-kit";
import type { AuthEnv } from "../auth/api";
import {
  type Access,
  getOrg,
  getProject,
  listGrantOrgIds,
  listMembers,
  type MemberRow,
  projectAccess,
  projectMember,
} from "../orgs/api";
import {
  addComment,
  addDependency,
  checkoutTask,
  createTask,
  emitTaskChange,
  getTask,
  listDeps,
  listTasks,
  type MoveResult,
  moveTask,
  releaseTask,
  removeDependency,
  taskDetail,
  taskEditHash,
  updateTaskWithChange,
} from "./api";

interface Scope {
  member: MemberRow;
  access: Access;
}

// No access at all is a 404 so ids do not leak; read-only callers get 403 on writes.
function scope(
  db: Database,
  c: Context<AuthEnv>,
  projectId: string | undefined,
  need: "read" | "write",
): Scope | Response {
  const acting = projectId ? projectMember(db, c.get("actor").userId, projectId) : null;
  if (!acting) return notFound(c);
  return need === "write" && acting.access === "read" ? forbidden(c) : acting;
}

function taskScope(
  db: Database,
  c: Context<AuthEnv>,
  need: "read" | "write",
): (Scope & { task: TaskView }) | Response {
  const task = getTask(db, c.req.param("id") ?? "");
  if (!task) return notFound(c);
  const found = scope(db, c, task.projectId, need);
  return found instanceof Response ? found : { ...found, task };
}

// An assignee must be someone who can change the project, whichever org they sit in; a reader
// would be woken for work they cannot do.
function assignable(db: Database, projectId: string, memberId: string | null | undefined): boolean {
  if (!memberId) return true;
  const access = projectAccess(db, { memberId }, projectId);
  return access === "write" || access === "admin";
}

// Everyone `assignable` would accept: write or admin access in the owning org or a grantee org.
function projectWriters(db: Database, projectId: string): ProjectMemberView[] {
  const project = getProject(db, projectId);
  if (!project) return [];
  return [project.orgId, ...listGrantOrgIds(db, projectId)].flatMap((orgId) => {
    const orgName = getOrg(db, orgId)?.name ?? "";
    return listMembers(db, orgId)
      .filter((m) => assignable(db, projectId, m.id))
      .map((m) => ({
        id: m.id,
        handle: m.handle,
        displayName: m.displayName,
        kind: m.kind,
        orgName,
      }));
  });
}

function projectTaskRoutes(db: Database, app: Hono<AuthEnv>): void {
  app.get("/projects/:id/tasks", (c) => {
    const found = scope(db, c, c.req.param("id"), "read");
    if (found instanceof Response) return found;
    const query = parseQuery(c, taskListQuery);
    if (query instanceof Response) return query;
    return c.json(listTasks(db, c.req.param("id"), defined(query)));
  });
  app.get("/projects/:id/members", (c) => {
    const found = scope(db, c, c.req.param("id"), "read");
    return found instanceof Response ? found : c.json(projectWriters(db, c.req.param("id")));
  });
  app.get("/projects/:id/deps", (c) => {
    const found = scope(db, c, c.req.param("id"), "read");
    return found instanceof Response ? found : c.json(listDeps(db, c.req.param("id")));
  });
  app.post("/projects/:id/tasks", async (c) => {
    const found = scope(db, c, c.req.param("id"), "write");
    if (found instanceof Response) return found;
    const body = await parseBody(c, createTaskBody);
    if (body instanceof Response) return body;
    const projectId = c.req.param("id");
    if (!assignable(db, projectId, body.assigneeId))
      return c.json({ error: "invalid assignee" }, 400);
    return c.json(createTask(db, { ...defined(body), projectId, createdBy: found.member.id }), 201);
  });
}

function taskRoutes(db: Database, app: Hono<AuthEnv>): void {
  app.get("/tasks/:id", (c) => {
    const found = taskScope(db, c, "read");
    return found instanceof Response ? found : c.json(taskDetail(db, found.task.id));
  });
  app.patch("/tasks/:id", async (c) => {
    const initial = taskScope(db, c, "write");
    if (initial instanceof Response) return initial;
    const body = await parseBody(c, taskPatchBody);
    if (body instanceof Response) return body;
    const updated = db
      .transaction((): ReturnType<typeof updateTaskWithChange> | Response => {
        const found = taskScope(db, c, "write");
        if (found instanceof Response) return found;
        // An assignee who lost write access stays assigned unless the patch changes them.
        const changed = body.assigneeId !== undefined && body.assigneeId !== found.task.assigneeId;
        if (changed && !assignable(db, found.task.projectId, body.assigneeId)) {
          return c.json({ error: "invalid assignee" }, 400);
        }
        const { baseHash, ...patch } = body;
        if (baseHash !== undefined && baseHash !== taskEditHash(found.task)) {
          return c.json({ error: "stale_edit" }, 409);
        }
        return updateTaskWithChange(db, found.task.id, defined(patch), found.member.id);
      })
      .immediate();
    if (updated instanceof Response) return updated;
    emitTaskChange(updated);
    return c.json(updated.task);
  });
  app.post("/tasks/:id/comments", async (c) => {
    const found = taskScope(db, c, "write");
    if (found instanceof Response) return found;
    const body = await parseBody(c, commentBody);
    if (body instanceof Response) return body;
    return c.json(addComment(db, found.task.id, found.member.id, body.body), 201);
  });
}

const answer = (c: Context, r: MoveResult): Response =>
  r.ok ? c.json(r.task) : c.json(r, r.reason === "not_found" ? 404 : 409);

function moveRoutes(db: Database, app: Hono<AuthEnv>): void {
  app.post("/tasks/:id/move", async (c) => {
    const found = taskScope(db, c, "write");
    if (found instanceof Response) return found;
    const body = await parseBody(c, moveBody);
    if (body instanceof Response) return body;
    return answer(
      c,
      moveTask(db, found.task.id, body.to, found.member.id, defined({ beforeId: body.beforeId })),
    );
  });
  app.post("/tasks/:id/checkout", async (c) => {
    const found = taskScope(db, c, "write");
    return found instanceof Response
      ? found
      : answer(c, await checkoutTask(db, found.task.id, found.member.id));
  });
  app.post("/tasks/:id/release", async (c) => {
    const found = taskScope(db, c, "write");
    return found instanceof Response
      ? found
      : answer(c, await releaseTask(db, found.task.id, found.member.id));
  });
}

function depRoutes(db: Database, app: Hono<AuthEnv>): void {
  for (const method of ["post", "delete"] as const) {
    app[method]("/tasks/:id/deps", async (c) => {
      const found = taskScope(db, c, "write");
      if (found instanceof Response) return found;
      const body = await parseBody(c, depBody);
      if (body instanceof Response) return body;
      const other = getTask(db, body.dependsOn);
      if (other?.projectId !== found.task.projectId)
        return c.json({ error: "invalid dependency" }, 400);
      if (method === "post") addDependency(db, found.task.id, other.id);
      else removeDependency(db, found.task.id, other.id);
      return c.json({ ok: true });
    });
  }
}

export function boardRoutes(db: Database): Hono<AuthEnv> {
  const app = new Hono<AuthEnv>();
  app.onError(routeError);
  projectTaskRoutes(db, app);
  taskRoutes(db, app);
  moveRoutes(db, app);
  depRoutes(db, app);
  return app;
}
