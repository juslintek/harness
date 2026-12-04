import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { createSoftAuthenticator } from "../../../code/src/server/test-support/soft-authenticator";
import { openDb, migrate } from "../../../code/src/server/db/db";
import { migrations } from "../../../code/src/server/db/migrations";
import { firstRunEnrollment } from "../../../code/src/server/features/auth/api";
import { wireBoard } from "../../../code/src/server/features/board/api";
import { wireChat } from "../../../code/src/server/features/chat/api";
import { enrollLink } from "../../../code/scripts/enroll";
import { createApp } from "../../../code/src/server/http";
import { listenDeferred } from "../../../code/src/server/test-support/app-kit";
import { closeRealtimeSockets, wireRealtime } from "../../../code/src/server/realtime";
import { wireRuntimes } from "../../../code/src/server/features/runtimes/api";

const home = process.env.HARNESS_DESKTOP_FIXTURE_HOME;
if (!home) throw new Error("fixture home was not provided");
mkdirSync(home, { recursive: true });
const db = openDb(join(home, "harness.db"));
migrate(db, migrations);
wireBoard(db);
wireChat(db);
wireRuntimes();
const { server, port, attach } = listenDeferred();
let redirectCookieSeen = false;
let redirectTargetHits = 0;
const redirectTarget = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  fetch(request) {
    redirectCookieSeen ||= request.headers.has("cookie");
    redirectTargetHits++;
    return new Response("websocket redirect target", { status: 400 });
  },
});
const origin = `http://localhost:${port}`;
const rp = { id: "localhost", name: "Harness", origin };
const ownerAuthn = createSoftAuthenticator(rp);
const granteeAuthn = createSoftAuthenticator(rp);
let ownerCookie = "";
let ownerOrgId = "";
let ownerProjectId = "";
let ownerTaskId = "";
let blockerTaskId = "";
let subtaskTaskId = "";
let granteeOrgId = "";
let secondaryOrgId = "";
let projectReadCount = 0;
let taskDetailReadCount = 0;
let holdNextTaskRead = false;
let failHeldTaskRead = false;
let releaseHeldTaskRead: (() => void) | null = null;
let holdNextTaskDetailRead = false;
let releaseHeldTaskDetailRead: (() => void) | null = null;
let holdNextWorkspaceRead = false;
let releaseHeldWorkspaceRead: (() => void) | null = null;
let malformNextOrgList = false;
let rejectNextWebSocket = false;
let redirectNextWebSocket = false;
let revalidationOrgSlug = "";
let revalidationMemberId = "";
const deliverEmailCode = (email: string, code: string): void => {
  process.stdout.write(`${JSON.stringify({ type: "email", email, code })}\n`);
};
wireRealtime(db, server);
const app = createApp({
  db,
  home,
  port,
  rp,
  instanceId: "desktop-check",
  version: "fixture",
  deliverEmailCode,
});
const fetchApp = app.fetch.bind(app);
const wrappedApp = new Proxy(app, {
  get(target, property) {
    if (property === "fetch") return async (request: Request, environment: unknown) => {
      const url = new URL(request.url);
      if (request.headers.get("upgrade")?.toLowerCase() === "websocket") {
        if (rejectNextWebSocket) {
          rejectNextWebSocket = false;
          const authenticated = await verifyHandshakeSession(request.headers.get("cookie"));
          process.stdout.write(`${JSON.stringify({ type: "websocket-fault-served", fault: "reject", status: 403, authenticated })}\n`);
          return new Response(JSON.stringify({ error: "forbidden" }), {
            status: 403,
            headers: { "content-type": "application/json" },
          });
        }
        if (redirectNextWebSocket) {
          redirectNextWebSocket = false;
          const authenticated = await verifyHandshakeSession(request.headers.get("cookie"));
          process.stdout.write(`${JSON.stringify({ type: "websocket-fault-served", fault: "redirect", status: 307, authenticated })}\n`);
          return Response.redirect(`http://localhost:${redirectTarget.port}/capture`, 307);
        }
      }
      if (request.method === "POST" && url.pathname === "/api/auth/email/request") {
        const body = await request.clone().json() as { email?: string };
        process.stdout.write(`${JSON.stringify({ type: "email-request", email: body.email })}\n`);
        const response = await fetchApp(request, environment as never);
        const attempts = db.query<{ count: number }, [string]>("SELECT count(*) AS count FROM email_codes WHERE email = ?").get(body.email ?? "")?.count ?? 0;
        process.stdout.write(`${JSON.stringify({ type: "email-response", email: body.email, status: response.status, attempts })}\n`);
        return response;
      }
      if (request.method === "GET" && url.pathname === "/api/orgs" && malformNextOrgList) {
        malformNextOrgList = false;
        return new Response("{", { status: 200, headers: { "content-type": "application/json" } });
      }
      if (request.method === "GET" && /^\/api\/orgs\/[^/]+$/.test(url.pathname) && holdNextWorkspaceRead) {
        holdNextWorkspaceRead = false;
        process.stdout.write(`${JSON.stringify({ type: "held-workspace-read" })}\n`);
        await new Promise<void>((resolve) => { releaseHeldWorkspaceRead = resolve; });
        process.stdout.write(`${JSON.stringify({ type: "released-workspace-read" })}\n`);
        return fetchApp(request, environment as never);
      }
      if (request.method === "GET" && /^\/api\/tasks\/[^/]+$/.test(url.pathname)) {
        taskDetailReadCount++;
        let wasHeld = false;
        if (holdNextTaskDetailRead) {
          holdNextTaskDetailRead = false;
          wasHeld = true;
          process.stdout.write(`${JSON.stringify({ type: "held-task-detail-read" })}\n`);
          await new Promise<void>((resolve) => { releaseHeldTaskDetailRead = resolve; });
        }
        const response = await fetchApp(request, environment as never);
        if (wasHeld) process.stdout.write(`${JSON.stringify({ type: "released-task-detail-read" })}\n`);
        return response;
      }
      if (request.method === "GET" && /^\/api\/projects\/[^/]+\/tasks$/.test(url.pathname)) {
        projectReadCount++;
        let wasHeld = false;
        if (holdNextTaskRead) {
          holdNextTaskRead = false;
          wasHeld = true;
          process.stdout.write(`${JSON.stringify({ type: "held-task-read", projectReadCount })}\n`);
          await new Promise<void>((resolve) => { releaseHeldTaskRead = resolve; });
        }
        const response = failHeldTaskRead && wasHeld
          ? new Response(JSON.stringify({ error: "fixture_failure" }), { status: 503, headers: { "content-type": "application/json" } })
          : await fetchApp(request, environment as never);
        if (wasHeld) failHeldTaskRead = false;
        if (wasHeld) process.stdout.write(`${JSON.stringify({ type: "released-task-read" })}\n`);
        return response;
      }
      return fetchApp(request, environment as never);
    };
    const value = Reflect.get(target, property, target) as unknown;
    return typeof value === "function" ? value.bind(target) : value;
  },
});
attach(wrappedApp);

const host = `localhost:${port}`;
type EnrollmentOptions = Parameters<ReturnType<typeof createSoftAuthenticator>["create"]>[0] & { challengeId: string; userId: string };
type StepUpOptions = Parameters<ReturnType<typeof createSoftAuthenticator>["get"]>[0] & { challengeId: string };

async function request(path: string, method: string, body?: unknown, cookie?: string): Promise<Response> {
  return fetch(`http://127.0.0.1:${port}${path}`, {
    method,
    headers: {
      host,
      origin,
      ...(body === undefined ? {} : { "content-type": "application/json" }),
      ...(cookie ? { cookie } : {}),
    },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

async function verifyHandshakeSession(cookie: string | null): Promise<boolean> {
  if (!cookie) return false;
  const response = await request("/api/auth/me", "GET", undefined, cookie);
  return response.status === 200;
}

async function checkedJson<T>(response: Response, expected: number): Promise<T> {
  if (response.status !== expected) throw new Error(`fixture request returned ${response.status}`);
  return (await response.json()) as T;
}

async function enroll(authn: ReturnType<typeof createSoftAuthenticator>, code: string, email: string, name: string): Promise<string> {
  const options = await checkedJson<EnrollmentOptions>(
    await request(`/api/auth/enroll/${encodeURIComponent(code)}/options`, "POST", { email, name }), 200);
  const response = await authn.create(options);
  const verified = await request(`/api/auth/enroll/${encodeURIComponent(code)}/verify`, "POST", {
    challengeId: options.challengeId,
    userId: options.userId,
    response,
    name: "Desktop check",
  });
  await checkedJson(verified, 200);
  const cookie = (verified.headers.get("set-cookie") ?? "").split(";")[0] ?? "";
  if (!cookie.startsWith("harness_session=")) throw new Error("fixture enrollment did not open a session");
  return cookie;
}

async function stepUp(authn: ReturnType<typeof createSoftAuthenticator>, cookie: string): Promise<void> {
  const options = await checkedJson<StepUpOptions>(
    await request("/api/auth/step-up/options", "POST", {}, cookie), 200);
  const response = await authn.get(options);
  await checkedJson(await request("/api/auth/step-up/verify", "POST", {
    challengeId: options.challengeId,
    response,
  }, cookie), 200);
}

async function postJson<T>(cookie: string, path: string, body: unknown): Promise<T> {
  return checkedJson<T>(await request(path, "POST", body, cookie), 201);
}

function releaseHeld(release: (() => void) | null): void {
  if (release !== null) release();
}

try {
  const firstRun = firstRunEnrollment(db, 24 * 60 * 60 * 1000);
  if (!firstRun) throw new Error("fixture bootstrap enrollment was unavailable");
  ownerCookie = await enroll(ownerAuthn, firstRun, "owner@desktop-check.example", "Owner");
  const otherCookie = await enroll(granteeAuthn, enrollLink(db, origin, { email: "grantee@desktop-check.example", name: "Grantee" }).split("/").at(-1) ?? "",
    "grantee@desktop-check.example", "Grantee");
  const ownerMe = await checkedJson<{ user: { id: string; email: string }; session: { method: string } }>(
    await request("/api/auth/me", "GET", undefined, ownerCookie), 200);
  const granteeMe = await checkedJson<{ user: { id: string; email: string }; session: { method: string } }>(
    await request("/api/auth/me", "GET", undefined, otherCookie), 200);
  if (ownerMe.user.email !== "owner@desktop-check.example" || ownerMe.session.method !== "enroll" ||
      granteeMe.user.email !== "grantee@desktop-check.example" || granteeMe.session.method !== "enroll" ||
      ownerMe.user.id === granteeMe.user.id) throw new Error("fixture sessions did not identify two distinct enrolled users");

  const ownerOrg = await postJson<{ id: string; slug: string }>(ownerCookie, "/api/orgs", { name: "Owner", slug: "owner" });
  ownerOrgId = ownerOrg.id;
  const ownerProject = await postJson<{ id: string }>(ownerCookie, "/api/orgs/owner/projects", { key: "OWN", name: "Owner project" });
  ownerProjectId = ownerProject.id;
  const granteeOrg = await postJson<{ id: string }>(otherCookie, "/api/orgs", { name: "Grantee", slug: "grantee" });
  granteeOrgId = granteeOrg.id;
  const secondaryOrg = await postJson<{ id: string }>(otherCookie, "/api/orgs", { name: "Secondary", slug: "secondary" });
  secondaryOrgId = secondaryOrg.id;
  const granteeProject = await postJson<{ id: string }>(otherCookie, "/api/orgs/grantee/projects", { key: "GR", name: "Grantee project" });
  await stepUp(ownerAuthn, ownerCookie);
  await checkedJson(await request(`/api/projects/${ownerProject.id}/grants`, "POST", { orgId: granteeOrg.id, permission: "write" }, ownerCookie), 200);
  await checkedJson(await request(`/api/projects/${ownerProject.id}/grants`, "POST", { orgId: secondaryOrg.id, permission: "write" }, ownerCookie), 200);

  const parent = await postJson<{ id: string; number: number }>(ownerCookie, `/api/projects/${ownerProject.id}/tasks`, { title: "Seeded parent task", description: "Task detail from the TS backend." });
  ownerTaskId = parent.id;
  const child = await postJson<{ id: string; number: number }>(ownerCookie, `/api/projects/${ownerProject.id}/tasks`, { title: "Seeded subtask", parentId: parent.id });
  subtaskTaskId = child.id;
  const blocker = await postJson<{ id: string; number: number }>(ownerCookie, `/api/projects/${ownerProject.id}/tasks`, { title: "Seeded blocker" });
  blockerTaskId = blocker.id;
  await checkedJson(await request(`/api/tasks/${parent.id}/deps`, "POST", { dependsOn: blocker.id }, ownerCookie), 200);
  await checkedJson(await request(`/api/tasks/${parent.id}/comments`, "POST", { body: "Fixture comment visible" }, ownerCookie), 201);
  const ownTask = await postJson<{ id: string }>(otherCookie, `/api/projects/${granteeProject.id}/tasks`, { title: "Grantee task" });
  void child;
  void ownTask;
  const originProject = await fetch(`http://127.0.0.1:${port}/api/projects/${ownerProject.id}/tasks`, {
    headers: { host, origin, cookie: otherCookie },
  });
  if (originProject.status !== 200) throw new Error("grantee could not read the granted project");

  process.stdout.write(`${JSON.stringify({
    type: "ready",
    port,
    redirectPort: redirectTarget.port,
    ownerEmail: "owner@desktop-check.example",
    granteeEmail: "grantee@desktop-check.example",
    ownerSlug: ownerOrg.slug,
    granteeSlug: "grantee",
    secondarySlug: "secondary",
    ownerProjectId: ownerProject.id,
    ownerTaskId: parent.id,
    ownerTaskNumber: parent.number,
    ownerTaskTitle: "Seeded parent task",
    blockerTaskNumber: blocker.number,
    subtaskNumber: child.number,
    granteeProjectId: granteeProject.id,
  })}\n`);
} catch (error) {
  const detail = error instanceof Error ? error.message.replaceAll(/\/enroll\/[^/\s]+/g, "/enroll/[redacted]") : "unknown error";
  process.stderr.write(`fixture setup failed: ${detail}\n`);
  server.stop(true);
  redirectTarget.stop(true);
  db.close();
  process.exit(1);
}

for await (const line of createInterface({ input: process.stdin })) {
  let command: { action?: string };
  try { command = JSON.parse(line) as { action?: string }; }
  catch {
    process.stderr.write("fixture received malformed control data\n");
    break;
  }
  if (command.action === "revoke-owner-project") {
    for (const orgId of [granteeOrgId, secondaryOrgId]) {
      const response = await request(`/api/projects/${ownerProjectId}/grants`, "DELETE", { orgId }, ownerCookie);
      if (response.status !== 200) throw new Error("fixture grant revocation failed");
    }
    process.stdout.write(`${JSON.stringify({ type: "project-revoked" })}\n`);
  } else if (command.action === "comment-owner-parent") {
    const comment = await checkedJson<{ id: string }>(
      await request(`/api/tasks/${ownerTaskId}/comments`, "POST", { body: "Owner realtime comment" }, ownerCookie), 201);
    process.stdout.write(`${JSON.stringify({ type: "owner-commented", commentId: comment.id })}\n`);
  } else if (command.action === "reject-next-websocket") {
    rejectNextWebSocket = true;
    process.stdout.write(`${JSON.stringify({ type: "websocket-fault-armed", fault: "reject" })}\n`);
  } else if (command.action === "redirect-next-websocket") {
    redirectNextWebSocket = true;
    process.stdout.write(`${JSON.stringify({ type: "websocket-fault-armed", fault: "redirect" })}\n`);
  } else if (command.action === "redirect-target-state") {
    process.stdout.write(`${JSON.stringify({ type: "redirect-target-state", hits: redirectTargetHits, cookieSeen: redirectCookieSeen })}\n`);
  } else if (command.action === "close-realtime-connections") {
    closeRealtimeSockets();
    process.stdout.write(`${JSON.stringify({ type: "realtime-connections-closed" })}\n`);
  } else if (command.action === "prepare-membership-revalidation") {
    revalidationOrgSlug = "revalidation";
    const org = await postJson<{ id: string; slug: string }>(ownerCookie, "/api/orgs", {
      name: "Revalidation",
      slug: revalidationOrgSlug,
    });
    const added = await checkedJson<{ member: { id: string } }>(await request(
      `/api/orgs/${org.slug}/members/humans`,
      "POST",
      { email: "grantee@desktop-check.example", role: "member" },
      ownerCookie,
    ), 201);
    revalidationMemberId = added.member.id;
    await stepUp(ownerAuthn, ownerCookie);
    await checkedJson(await request(`/api/projects/${ownerProjectId}/grants`, "POST", {
      orgId: org.id,
      permission: "write",
    }, ownerCookie), 200);
    process.stdout.write(`${JSON.stringify({ type: "membership-revalidation-ready", orgId: org.id, slug: org.slug })}\n`);
  } else if (command.action === "remove-revalidation-member") {
    const response = await request(`/api/orgs/${revalidationOrgSlug}/members/${revalidationMemberId}`, "DELETE", undefined, ownerCookie);
    if (response.status !== 200) throw new Error("fixture membership revocation failed");
    process.stdout.write(`${JSON.stringify({ type: "membership-revoked" })}\n`);
  } else if (command.action === "remove-seeded-blocker") {
    db.query("DELETE FROM tasks WHERE id = ?").run(blockerTaskId);
    process.stdout.write(`${JSON.stringify({ type: "blocker-removed" })}\n`);
  } else if (command.action === "remove-seeded-subtask") {
    db.query("DELETE FROM tasks WHERE id = ?").run(subtaskTaskId);
    process.stdout.write(`${JSON.stringify({ type: "subtask-removed" })}\n`);
  } else if (command.action === "hold-next-task-read") {
    holdNextTaskRead = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-read" })}\n`);
  } else if (command.action === "release-task-read") {
    releaseHeld(releaseHeldTaskRead);
    releaseHeldTaskRead = null;
  } else if (command.action === "hold-next-task-detail-read") {
    holdNextTaskDetailRead = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-detail-read" })}\n`);
  } else if (command.action === "release-task-detail-read") {
    releaseHeld(releaseHeldTaskDetailRead);
    releaseHeldTaskDetailRead = null;
  } else if (command.action === "hold-next-workspace-read") {
    holdNextWorkspaceRead = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-workspace-read" })}\n`);
  } else if (command.action === "release-workspace-read") {
    releaseHeld(releaseHeldWorkspaceRead);
    releaseHeldWorkspaceRead = null;
  } else if (command.action === "malform-next-org-list") {
    malformNextOrgList = true;
  } else if (command.action === "fail-held-task-read") {
    failHeldTaskRead = true;
  } else if (command.action === "snapshot") {
    process.stdout.write(`${JSON.stringify({ type: "snapshot", projectReadCount, taskDetailReadCount })}\n`);
  } else if (command.action === "stop") {
    server.stop(true);
    redirectTarget.stop(true);
    db.close();
    break;
  }
}
