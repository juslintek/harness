import { missingRunAgent, runAgent } from "./workspace-run-agents";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { createSoftAuthenticator } from "../../../code/src/server/test-support/soft-authenticator";
import { openDb, migrate } from "../../../code/src/server/db/db";
import { migrations } from "../../../code/src/server/db/migrations";
import { firstRunEnrollment } from "../../../code/src/server/features/auth/api";
import { wireBoard } from "../../../code/src/server/features/board/api";
import { wireChat } from "../../../code/src/server/features/chat/api";
import { insertMessage } from "../../../code/src/server/features/chat/repo";
import { enrollLink } from "../../../code/scripts/enroll";
import { createApp } from "../../../code/src/server/http";
import { listenDeferred } from "../../../code/src/server/test-support/app-kit";
import { closeRealtimeSockets, wireRealtime } from "../../../code/src/server/realtime";
import { getRun, startRun, waitForRun, wireRuntimes } from "../../../code/src/server/features/runtimes/api";
import { saveModels, setLinked } from "../../../code/src/server/features/agents/api";

const home = process.env.HARNESS_DESKTOP_FIXTURE_HOME;
if (!home) throw new Error("fixture home was not provided");
mkdirSync(home, { recursive: true });
const db = openDb(join(home, "harness.db"));
migrate(db, migrations);
wireBoard(db);
wireChat(db);
wireRuntimes();
setLinked(db, runAgent, true);
setLinked(db, missingRunAgent, true);
saveModels(db, runAgent, [{ id: "fixture-model", name: "Fixture model" }]);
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
let granteeCookie = "";
let ownerOrgId = "";
let ownerProjectId = "";
let ownerTaskId = "";
let blockerTaskId = "";
let subtaskTaskId = "";
let granteeOrgId = "";
let secondaryOrgId = "";
let projectReadCount = 0;
let taskDetailReadCount = 0;
let unauthorizedNextTaskDetailRead = false;
let writeRequestCount = 0;
let chatPostCount = 0;
let chatChannelReadCount = 0;
let chatMemberReadId = 0;
let holdNextChatMemberResponse = false;
const heldChatMemberResponses = new Map<number, () => void>();
let holdNextChatHistoryResponse = false;
let holdNextChatHistoryChannelId: string | null = null;
let failNextChatHistoryResponse = false;
let chatHistorySeedSequence = 0;
let chatHistoryResponseId = 0;
const heldChatHistoryResponses = new Map<number, () => void>();
let holdNextTaskRead = false;
let failHeldTaskRead = false;
let releaseHeldTaskRead: (() => void) | null = null;
let holdNextTaskListResponse = false;
let nextTaskListResponseId = 0;
const heldTaskListResponses = new Map<number, () => void>();
let holdNextTaskDetailRead = false;
let releaseHeldTaskDetailRead: (() => void) | null = null;
let failNextTaskDetailRead = false;
let holdTaskDetailReadsAfterFailure = false;
let nextTaskEditHashMode: "omit" | "malformed" | "wrong-type" | null = null;
let omitTaskEditHashesUntilRestored = false;
let failNextProjectWritersRead = false;
let holdNextTaskDetailResponse = false;
let nextTaskDetailResponseId = 0;
let holdTaskDetailResponsesFor: string | null = null;
const heldTaskDetailResponses = new Map<number, { path: string; release: () => void }>();
let holdTaskDetailReads = false;
const heldTaskDetailReads: (() => void)[] = [];
let holdNextCommentWrite = false;
let releaseHeldCommentWrite: (() => void) | null = null;
let unauthorizedNextCommentWrite = false;
let holdNextCommentResponse = false;
let releaseHeldCommentResponse: (() => void) | null = null;
let holdNextChatResponse = false;
let holdNextChatUnauthorizedResponse = false;
let releaseHeldChatResponse: (() => void) | null = null;
let corruptNextCommentResponse = false;
let corruptNextTaskResponse = false;
let refuseNextCommentForStepUp = false;
let holdNextTaskPatch = false;
let releaseHeldTaskPatch: (() => void) | null = null;
let corruptNextTaskPatchResponse = false;
let omitNextTaskEditHashAfterPatch = false;
let holdNextWorkspaceRead = false;
let releaseHeldWorkspaceRead: (() => void) | null = null;
let holdNextWorkspaceResponse = false;
let releaseHeldWorkspaceResponse: (() => void) | null = null;
let failNextWorkspaceRead = false;
let workspaceReadSequence = 0;
let failWorkspaceReadAfterId: number | null = null;
let malformNextOrgList = false;
let rejectNextWebSocket = false;
let redirectNextWebSocket = false;
let staleNextDesktopConfirmation = false;
let unauthorizedNextMe = false;
let holdNextRuns = false;
let releaseRuns: (() => void) | null = null;
let holdNextRunDetail = false;
let releaseRunDetail: (() => void) | null = null;
let desktopRunId: string | null = null;
let desktopRunKillCount = 0;
let desktopRunCreateCount = 0;
let failNextRuns = false;
let failNextRunDetail = false;
let holdNextRunCreation = false;
let releaseRunCreation: (() => void) | null = null;
let revalidationOrgSlug = "";
let revalidationOrgId = "";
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
  runDeps: {
    home,
    port,
    lane: async (context) => {
      context.emit({ kind: "run", body: "Disposable fixture run executed." });
      return { stopReason: "end_turn", text: "", usage: [], error: null, sessionId: null };
    },
  },
});
const fetchApp = app.fetch.bind(app);
const wrappedApp = new Proxy(app, {
  get(target, property) {
    if (property === "fetch") return async (request: Request, environment: unknown) => {
      const url = new URL(request.url);
      const peerEdit = ownerCookie.length > 0 && request.headers.get("cookie") === ownerCookie;
      if (request.method === "GET" && (failNextRuns && url.pathname === "/api/runs" ||
          failNextRunDetail && /^\/api\/runs\/[^/]+$/.test(url.pathname))) {
        if (url.pathname === "/api/runs") failNextRuns = false;
        else failNextRunDetail = false;
        const response = await fetchApp(request, environment);
        return response.ok ? Response.json({ error: "fixture temporarily unavailable" }, { status: 503 }) : response;
      }
      if (request.method === "POST" && url.pathname === "/api/runs") {
        const hold = holdNextRunCreation;
        holdNextRunCreation = false;
        const response = await fetchApp(request, environment);
        const body = await response.clone().json() as { id?: string };
        const held = hold ? new Promise<void>((resolve) => { releaseRunCreation = resolve; }) : null;
        process.stdout.write(`${JSON.stringify({ type: "desktop-run-created", id: body.id, status: response.status,
          requests: ++desktopRunCreateCount })}\n`);
        if (held) await held;
        return response;
      }
      if (holdNextRuns && request.method === "GET" && url.pathname === "/api/runs") {
        holdNextRuns = false;
        const response = await fetchApp(request, environment);
        const held = new Promise<void>((resolve) => { releaseRuns = resolve; });
        process.stdout.write(`${JSON.stringify({ type: "runs-held", status: response.status })}\n`);
        await held;
        return response;
      }
      if (holdNextRunDetail && request.method === "GET" && /^\/api\/runs\/[^/]+$/.test(url.pathname)) {
        holdNextRunDetail = false;
        const response = await fetchApp(request, environment);
        const held = new Promise<void>((resolve) => { releaseRunDetail = resolve; });
        process.stdout.write(`${JSON.stringify({ type: "run-detail-held", status: response.status })}\n`);
        await held;
        return response;
      }
      if (desktopRunId && request.method === "POST" && url.pathname === `/api/runs/${desktopRunId}/kill`) {
        const response = await fetchApp(request, environment);
        desktopRunKillCount++;
        process.stdout.write(`${JSON.stringify({ type: "desktop-run-kill", id: desktopRunId, status: response.status })}\n`);
        return response;
      }
      const workspaceReadId = request.method === "GET" && /^\/api\/orgs\/[^/]+$/.test(url.pathname)
        ? ++workspaceReadSequence
        : null;
      if (unauthorizedNextMe && request.method === "GET" && url.pathname === "/api/auth/me") {
        unauthorizedNextMe = false;
        process.stdout.write(`${JSON.stringify({ type: "unauthorized-me-served", status: 401 })}\n`);
        return Response.json({ error: "unauthorized" }, { status: 401 });
      }
      if (staleNextDesktopConfirmation && request.method === "GET" && url.pathname === "/api/auth/me") {
        staleNextDesktopConfirmation = false;
        const response = await fetchApp(request, environment as never);
        if (!response.ok) return response;
        const account = await response.json() as { session: { stepUpFresh: boolean } };
        account.session.stepUpFresh = false;
        return Response.json(account);
      }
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
      if (request.method === "GET" && /^\/api\/orgs\/[^/]+\/channels$/.test(url.pathname)) {
        const readId = ++chatChannelReadCount;
        const response = await fetchApp(request, environment as never);
        process.stdout.write(`${JSON.stringify({ type: "chat-channel-list-served", path: url.pathname, status: response.status, readId })}\n`);
        return response;
      }
      if (request.method === "GET" && /^\/api\/channels\/[^/]+\/members$/.test(url.pathname)) {
        const response = await fetchApp(request, environment as never);
        const requestId = ++chatMemberReadId;
        process.stdout.write(`${JSON.stringify({ type: "chat-members-read-served", path: url.pathname, status: response.status, requestId })}\n`);
        if (holdNextChatMemberResponse) {
          holdNextChatMemberResponse = false;
          process.stdout.write(`${JSON.stringify({ type: "held-chat-members-response", path: url.pathname, requestId })}\n`);
          await new Promise<void>((resolve) => { heldChatMemberResponses.set(requestId, resolve); });
          heldChatMemberResponses.delete(requestId);
          process.stdout.write(`${JSON.stringify({ type: "released-chat-members-response", requestId })}\n`);
        }
        return response;
      }
      if (request.method === "GET" && /^\/api\/channels\/[^/]+\/messages$/.test(url.pathname)) {
        let response = await fetchApp(request, environment as never);
        if (failNextChatHistoryResponse) {
          failNextChatHistoryResponse = false;
          response = Response.json({ error: "not_found" }, { status: 404 });
        }
        const historyBody = await response.clone().arrayBuffer();
        response = new Response(historyBody, {
          status: response.status,
          statusText: response.statusText,
          headers: response.headers,
        });
        const requestId = ++chatHistoryResponseId;
        process.stdout.write(`${JSON.stringify({ type: "chat-history-read-served", path: `${url.pathname}${url.search}`, status: response.status, requestId })}\n`);
        if (holdNextChatHistoryResponse &&
            (holdNextChatHistoryChannelId === null || url.pathname === `/api/channels/${holdNextChatHistoryChannelId}/messages`)) {
          holdNextChatHistoryResponse = false;
          holdNextChatHistoryChannelId = null;
          process.stdout.write(`${JSON.stringify({ type: "held-chat-history-response", path: `${url.pathname}${url.search}`, status: response.status, requestId })}\n`);
          await new Promise<void>((resolve) => { heldChatHistoryResponses.set(requestId, resolve); });
          heldChatHistoryResponses.delete(requestId);
          process.stdout.write(`${JSON.stringify({ type: "released-chat-history-response", requestId })}\n`);
        }
        return response;
      }
      if (workspaceReadId !== null)
        process.stdout.write(`${JSON.stringify({ type: "workspace-read-started", path: url.pathname, readId: workspaceReadId })}\n`);
      if (request.method !== "GET" && /^\/api\/(?:projects\/[^/]+\/tasks|tasks\/[^/]+(?:\/(?:comments|move|checkout|release|deps))?)$/.test(url.pathname))
        writeRequestCount++;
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
      if (workspaceReadId !== null && failWorkspaceReadAfterId !== null && workspaceReadId > failWorkspaceReadAfterId) {
        failWorkspaceReadAfterId = null;
        process.stdout.write(`${JSON.stringify({ type: "workspace-read-failed", path: url.pathname, readId: workspaceReadId })}\n`);
        return Response.json({ error: "fixture_failure" }, { status: 503 });
      }
      if (request.method === "GET" && /^\/api\/orgs\/[^/]+$/.test(url.pathname) && failNextWorkspaceRead) {
        failNextWorkspaceRead = false;
        process.stdout.write(`${JSON.stringify({ type: "workspace-read-failed", path: url.pathname })}\n`);
        return Response.json({ error: "fixture_failure" }, { status: 503 });
      }
      if (request.method === "GET" && /^\/api\/orgs\/[^/]+$/.test(url.pathname) && holdNextWorkspaceResponse) {
        holdNextWorkspaceResponse = false;
        const response = await fetchApp(request, environment as never);
        process.stdout.write(`${JSON.stringify({ type: "held-workspace-response", path: url.pathname, status: response.status, readId: workspaceReadId })}\n`);
        await new Promise<void>((resolve) => { releaseHeldWorkspaceResponse = resolve; });
        process.stdout.write(`${JSON.stringify({ type: "released-workspace-response", path: url.pathname })}\n`);
        return response;
      }
      if (request.method === "GET" && /^\/api\/tasks\/[^/]+$/.test(url.pathname)) {
        const readId = ++taskDetailReadCount;
        if (peerEdit) return fetchApp(request, environment as never);
        if (failNextTaskDetailRead) {
          failNextTaskDetailRead = false;
          if (holdTaskDetailReadsAfterFailure) {
            holdTaskDetailReadsAfterFailure = false;
            holdTaskDetailReads = true;
          }
          process.stdout.write(`${JSON.stringify({ type: "task-detail-read-failed", path: url.pathname, status: 503 })}\n`);
          return Response.json({ error: "fixture_failure" }, { status: 503 });
        }
        if (unauthorizedNextTaskDetailRead) {
          unauthorizedNextTaskDetailRead = false;
          process.stdout.write(`${JSON.stringify({ type: "task-detail-unauthorized-served", path: url.pathname, status: 401 })}\n`);
          return Response.json({ error: "unauthorized" }, { status: 401 });
        }
        let wasHeld = false;
        if (holdNextTaskDetailRead || holdTaskDetailReads) {
          holdNextTaskDetailRead = false;
          wasHeld = true;
          process.stdout.write(`${JSON.stringify({ type: "held-task-detail-read", path: url.pathname, readId })}\n`);
          await new Promise<void>((resolve) => {
            if (holdTaskDetailReads) heldTaskDetailReads.push(resolve);
            else releaseHeldTaskDetailRead = resolve;
          });
        }
        const response = await fetchApp(request, environment as never);
        if ((nextTaskEditHashMode !== null || omitTaskEditHashesUntilRestored) && response.ok) {
          const mode = omitTaskEditHashesUntilRestored ? "omit" : nextTaskEditHashMode!;
          nextTaskEditHashMode = null;
          const detail = await response.clone().json() as Record<string, unknown>;
          if (mode === "omit") delete detail.editHash;
          else detail.editHash = mode === "wrong-type" ? 42 : "not-a-sha256-hash";
          process.stdout.write(`${JSON.stringify({ type: "task-edit-hash-modified", path: url.pathname, mode, readId })}\n`);
          return Response.json(detail, { status: response.status });
        }
        if (holdNextTaskDetailResponse || holdTaskDetailResponsesFor === url.pathname) {
          holdNextTaskDetailResponse = false;
          const requestId = ++nextTaskDetailResponseId;
          const detail = response.ok ? await response.clone().json() as Record<string, unknown> : null;
          process.stdout.write(`${JSON.stringify({ type: "held-task-detail-response", path: url.pathname, requestId, readId, readCount: taskDetailReadCount, status: response.status, hasValidEditHash: detail !== null && typeof detail.editHash === "string" && /^[a-f0-9]{64}$/i.test(detail.editHash) })}\n`);
          await new Promise<void>((resolve) => { heldTaskDetailResponses.set(requestId, { path: url.pathname, release: resolve }); });
          process.stdout.write(`${JSON.stringify({ type: "released-task-detail-response", path: url.pathname, requestId })}\n`);
        }
        if (wasHeld) process.stdout.write(`${JSON.stringify({ type: "released-task-detail-read" })}\n`);
        return response;
      }
      if (request.method === "PATCH" && /^\/api\/tasks\/[^/]+$/.test(url.pathname)) {
        const requestBody = await request.clone().json() as Record<string, unknown>;
        process.stdout.write(`${JSON.stringify({ type: "task-patch-received", path: url.pathname,
          keys: Object.keys(requestBody).sort() })}\n`);
        if (!peerEdit && holdNextTaskPatch) {
          holdNextTaskPatch = false;
          process.stdout.write(`${JSON.stringify({ type: "held-task-patch", path: url.pathname })}\n`);
          await new Promise<void>((resolve) => { releaseHeldTaskPatch = resolve; });
          process.stdout.write(`${JSON.stringify({ type: "released-task-patch", path: url.pathname })}\n`);
        }
        const response = await fetchApp(request, environment as never);
        process.stdout.write(`${JSON.stringify({ type: "task-patch-responded", path: url.pathname,
          title: requestBody.title, status: response.status })}\n`);
        if (!peerEdit && omitNextTaskEditHashAfterPatch) {
          omitNextTaskEditHashAfterPatch = false;
          omitTaskEditHashesUntilRestored = true;
        }
        if (!peerEdit && corruptNextTaskPatchResponse && response.ok) {
          corruptNextTaskPatchResponse = false;
          process.stdout.write(`${JSON.stringify({ type: "task-patch-response-corrupted", path: url.pathname })}\n`);
          return new Response("{", { status: response.status, headers: { "content-type": "application/json" } });
        }
        return response;
      }
      if (request.method === "GET" && /^\/api\/projects\/[^/]+\/members$/.test(url.pathname) && failNextProjectWritersRead) {
        failNextProjectWritersRead = false;
        process.stdout.write(`${JSON.stringify({ type: "project-writers-read-failed", path: url.pathname, status: 503 })}\n`);
        return Response.json({ error: "fixture_failure" }, { status: 503 });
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
        let response = failHeldTaskRead && wasHeld
          ? new Response(JSON.stringify({ error: "fixture_failure" }), { status: 503, headers: { "content-type": "application/json" } })
          : await fetchApp(request, environment as never);
        if (holdNextTaskListResponse) {
          holdNextTaskListResponse = false;
          const requestId = ++nextTaskListResponseId;
          process.stdout.write(`${JSON.stringify({ type: "held-task-list-response", path: url.pathname, requestId })}\n`);
          await new Promise<void>((resolve) => { heldTaskListResponses.set(requestId, resolve); });
          process.stdout.write(`${JSON.stringify({ type: "released-task-list-response", path: url.pathname, requestId })}\n`);
        }
        if (wasHeld) failHeldTaskRead = false;
        if (wasHeld) process.stdout.write(`${JSON.stringify({ type: "released-task-read" })}\n`);
        return response;
      }
      if (request.method === "POST" && /^\/api\/tasks\/[^/]+\/release$/.test(url.pathname)) {
        const response = await fetchApp(request, environment as never);
        const body = await response.clone().json() as { reason?: string; holderId?: string };
        process.stdout.write(`${JSON.stringify({
          type: "task-release-served",
          path: url.pathname,
          status: response.status,
          reason: body.reason ?? null,
          holderId: body.holderId ?? null,
        })}\n`);
        return response;
      }
      if (request.method === "POST" && /^\/api\/tasks\/[^/]+\/comments$/.test(url.pathname)) {
        const commentInput = await request.clone().json() as { body?: string };
        let wasHeld = false;
        if (holdNextCommentWrite) {
          holdNextCommentWrite = false;
          wasHeld = true;
          process.stdout.write(`${JSON.stringify({ type: "held-comment-write", path: url.pathname })}\n`);
          await new Promise<void>((resolve) => { releaseHeldCommentWrite = resolve; });
        }
        if (unauthorizedNextCommentWrite) {
          unauthorizedNextCommentWrite = false;
          process.stdout.write(`${JSON.stringify({ type: "unauthorized-comment-write-served", path: url.pathname, status: 401 })}\n`);
          if (wasHeld) process.stdout.write(`${JSON.stringify({ type: "released-comment-write", path: url.pathname })}\n`);
          return Response.json({ error: "unauthorized" }, { status: 401 });
        }
        if (refuseNextCommentForStepUp) {
          refuseNextCommentForStepUp = false;
          process.stdout.write(`${JSON.stringify({ type: "step-up-write-refused", path: url.pathname })}\n`);
          return Response.json({ error: "step_up_required" }, { status: 403 });
        }
        const response = await fetchApp(request, environment as never);
        if (response.status === 201)
          process.stdout.write(`${JSON.stringify({ type: "comment-write-served", path: url.pathname, status: response.status })}\n`);
        if (response.status === 404)
          process.stdout.write(`${JSON.stringify({ type: "comment-write-404", path: url.pathname })}\n`);
        if (holdNextCommentResponse && response.ok) {
          holdNextCommentResponse = false;
          process.stdout.write(`${JSON.stringify({ type: "held-comment-response", path: url.pathname })}\n`);
          await new Promise<void>((resolve) => { releaseHeldCommentResponse = resolve; });
          process.stdout.write(`${JSON.stringify({ type: "released-comment-response", path: url.pathname })}\n`);
        }
        if (wasHeld) process.stdout.write(`${JSON.stringify({ type: "released-comment-write", path: url.pathname })}\n`);
        if (corruptNextCommentResponse && response.ok) {
          corruptNextCommentResponse = false;
          const comment = await response.clone().json() as { id?: string };
          process.stdout.write(`${JSON.stringify({ type: "comment-response-corrupted", path: url.pathname, body: commentInput.body ?? null, commentId: comment.id, readFloor: taskDetailReadCount })}\n`);
          return new Response("{", { status: response.status, headers: { "content-type": "application/json" } });
        }
        return response;
      }
      if (request.method === "POST" && /^\/api\/channels\/[^/]+\/messages$/.test(url.pathname)) {
        chatPostCount++;
        const chatInput = await request.clone().json() as { body?: string };
        const response = await fetchApp(request, environment as never);
        const chatResult = await response.clone().json() as { id?: string; threadRootId?: string | null; message?: string; error?: string };
        process.stdout.write(`${JSON.stringify({ type: "chat-post-served", channelId: url.pathname.split("/")[3], body: chatInput.body ?? null, status: response.status, id: chatResult.id ?? null, threadRootId: chatResult.threadRootId ?? null, message: chatResult.message ?? null, error: chatResult.error ?? null })}\n`);
        if ((holdNextChatResponse || holdNextChatUnauthorizedResponse) && response.status === 201) {
          holdNextChatResponse = false;
          const injectUnauthorized = holdNextChatUnauthorizedResponse;
          holdNextChatUnauthorizedResponse = false;
          const message = chatResult as { id: string; threadRootId: string | null };
          process.stdout.write(`${JSON.stringify({ type: "held-chat-response", id: message.id, channelId: url.pathname.split("/")[3], threadRootId: message.threadRootId, body: chatInput.body ?? null })}\n`);
          await new Promise<void>((resolve) => { releaseHeldChatResponse = resolve; });
          process.stdout.write(`${JSON.stringify({ type: "released-chat-response", id: message.id })}\n`);
          if (injectUnauthorized) {
            process.stdout.write(`${JSON.stringify({ type: "chat-unauthorized-response-served", channelId: url.pathname.split("/")[3], body: chatInput.body ?? null, status: 401 })}\n`);
            return Response.json({ error: "unauthorized" }, { status: 401 });
          }
        }
        return response;
      }
      if (request.method === "POST" && /^\/api\/projects\/[^/]+\/tasks$/.test(url.pathname)) {
        const requestBody = await request.clone().json() as { title?: string };
        const response = await fetchApp(request, environment as never);
        const task = response.ok ? await response.clone().json() as { id?: string } : null;
        process.stdout.write(`${JSON.stringify({ type: "task-create-served", path: url.pathname, status: response.status, taskId: task?.id ?? null, title: requestBody.title ?? null })}\n`);
        if (corruptNextTaskResponse && response.ok) {
          corruptNextTaskResponse = false;
          process.stdout.write(`${JSON.stringify({ type: "task-response-corrupted", path: url.pathname })}\n`);
          return new Response("{", { status: response.status, headers: { "content-type": "application/json" } });
        }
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
  // Keep the bootstrap enrollment in its own rate-limit bucket so it does not count against the desktop's socket.
  const enrollRequest = (operation: "options" | "verify", body: object) =>
    app.request(`${origin}/api/auth/enroll/${encodeURIComponent(code)}/${operation}`, {
      method: "POST",
      headers: { host, origin, "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  const options = await checkedJson<EnrollmentOptions>(await enrollRequest("options", { email, name }), 200);
  const response = await authn.create(options);
  const verified = await enrollRequest("verify", {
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
  granteeCookie = otherCookie;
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
  await checkedJson(await request("/api/orgs/grantee/members/humans", "POST", {
    email: "owner@desktop-check.example",
    role: "member",
  }, otherCookie), 201);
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
  const ownerAlternateProject = await postJson<{ id: string }>(ownerCookie, "/api/orgs/owner/projects", {
    key: "ALT",
    name: "Owner alternate project",
  });
  await postJson<{ id: string }>(ownerCookie, `/api/projects/${ownerAlternateProject.id}/tasks`, {
    title: "Owner alternate task",
  });

  process.stdout.write(`${JSON.stringify({
    type: "ready",
    port,
    runRepo: home.startsWith("/") ? home : "/fixture/desktop-repo",
    redirectPort: redirectTarget.port,
    ownerEmail: "owner@desktop-check.example",
    granteeEmail: "grantee@desktop-check.example",
    ownerSlug: ownerOrg.slug,
    granteeSlug: "grantee",
    secondarySlug: "secondary",
    ownerProjectId: ownerProject.id,
    ownerAlternateProjectId: ownerAlternateProject.id,
    ownerAlternateTaskTitle: "Owner alternate task",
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
  let command: { action?: string; taskId?: string; requestId?: number; desktopRequestId?: string; staleConfirmation?: boolean; title?: string; channelId?: string; memberId?: string; displayName?: string; body?: string; threadRootId?: string; rootCount?: number; replyCount?: number };
  try { command = JSON.parse(line) as typeof command; }
  catch {
    process.stderr.write("fixture received malformed control data\n");
    break;
  }
  if (command.action === "seed-runs") {
    db.query("INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES (?, ?, ?, ?, ?, ?)").run(
      "desktop-check-run", "local-fixture", "/fixture/desktop-repo", "Fixture run", "completed", Date.now());
    process.stdout.write(`${JSON.stringify({ type: "runs-seeded" })}\n`);
  } else if (command.action === "start-desktop-run") {
    desktopRunId = await startRun(db, {
      home,
      port,
      lane: async (context) => {
        context.emit({ kind: "run", body: "Disposable fixture run is waiting." });
        if (!context.signal.aborted) {
          await new Promise<void>((resolve) => context.signal.addEventListener("abort", () => resolve(), { once: true }));
        }
        return { stopReason: "cancelled", text: "", usage: [], error: null, sessionId: null };
      },
    }, { agentId: runAgent, repo: home, prompt: "Disposable cancellation check" });
    desktopRunKillCount = 0;
    process.stdout.write(`${JSON.stringify({ type: "desktop-run-started", id: desktopRunId, state: getRun(db, desktopRunId)?.state })}\n`);
  } else if ((command.action === "desktop-run-status" || command.action === "wait-desktop-run-end") && desktopRunId) {
    const run = command.action === "wait-desktop-run-end"
      ? await waitForRun(desktopRunId)
      : getRun(db, desktopRunId);
    process.stdout.write(`${JSON.stringify({ type: "desktop-run-status", id: desktopRunId, state: run?.state,
      reason: run?.reason, killRequests: desktopRunKillCount })}\n`);
  } else if (command.action === "hold-run-detail") {
    holdNextRunDetail = true;
    process.stdout.write(`${JSON.stringify({ type: "run-detail-armed" })}\n`);
  } else if (command.action === "release-run-detail" && releaseRunDetail) {
    releaseRunDetail();
    releaseRunDetail = null;
    process.stdout.write(`${JSON.stringify({ type: "run-detail-released" })}\n`);
  } else if (command.action === "desktop-run-create-count") {
    process.stdout.write(`${JSON.stringify({ type: "desktop-run-create-count", requests: desktopRunCreateCount })}\n`);
  } else if (command.action === "fail-next-runs" || command.action === "fail-next-run-detail") {
    if (command.action === "fail-next-runs") failNextRuns = true;
    else failNextRunDetail = true;
    process.stdout.write(`${JSON.stringify({ type: "run-read-failure-armed" })}\n`);
  } else if (command.action === "halt-desktop-starts" || command.action === "resume-desktop-starts") {
    await stepUp(ownerAuthn, ownerCookie);
    await checkedJson(await request("/api/halt", "POST", { halted: command.action === "halt-desktop-starts" }, ownerCookie), 200);
    process.stdout.write(`${JSON.stringify({ type: "desktop-starts-updated" })}\n`);
  } else if (command.action === "hold-run-creation") {
    holdNextRunCreation = true;
    process.stdout.write(`${JSON.stringify({ type: "run-creation-armed" })}\n`);
  } else if (command.action === "release-run-creation" && releaseRunCreation) {
    releaseRunCreation();
    releaseRunCreation = null;
    process.stdout.write(`${JSON.stringify({ type: "run-creation-released" })}\n`);
  } else if (command.action === "seed-approvals") {
    const now = Date.now();
    const granteeMember = db.query<{ id: string }, [string]>("SELECT id FROM members WHERE org_id = ? AND role = 'owner'").get(granteeOrgId);
    if (!granteeMember) throw new Error("seeded approval org has no owner membership");
    const seedRun = db.query("INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, member_id, project_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)");
    seedRun.run("native-approval-run", "local-fixture", "/fixture/desktop-repo", "Synthetic approval", "completed", now, granteeMember.id, null);
    seedRun.run("native-granted-approval-run", "local-fixture", "/fixture/desktop-repo", "Synthetic granted approval", "completed", now, granteeMember.id, ownerProjectId);
    const seedApproval = db.query("INSERT INTO approvals (id, run_id, action, l1, status, created_at, expires_at) VALUES (?, ?, ?, ?, 'pending', ?, ?)");
    for (const [label, run, category] of [
      ["approve", "native-approval-run", "shell"],
      ["deny", "native-approval-run", "shell"],
      ["race", "native-approval-run", "shell"],
      ["admin", "native-approval-run", "network"],
      ["unavailable", "native-granted-approval-run", "shell"],
    ]) {
      seedApproval.run(`fixture-${label}`, run, JSON.stringify({ kind: "execute", command: `printf fixture-${label}`, paths: [] }),
        JSON.stringify({ verdict: "ask", rule: "fixture.guard", reason: "Synthetic command awaiting a decision.", category }),
        now, now + 15 * 60 * 1000);
    }
    process.stdout.write(`${JSON.stringify({ type: "approvals-seeded" })}\n`);
  } else if (command.action === "decide-competing-approval") {
    await stepUp(ownerAuthn, ownerCookie);
    await checkedJson(await request("/api/approvals/fixture-race", "POST", { decision: "deny" }, ownerCookie), 200);
    process.stdout.write(`${JSON.stringify({ type: "competing-approval-decided" })}\n`);
  } else if (command.action === "revoke-runs" || command.action === "restore-runs") {
    db.query("UPDATE users SET instance_admin = ? WHERE email = ?").run(
      command.action === "restore-runs" ? 1 : 0, "owner@desktop-check.example");
    process.stdout.write(`${JSON.stringify({ type: "runs-permission-updated" })}\n`);
  } else if (command.action === "hold-runs") {
    holdNextRuns = true;
    process.stdout.write(`${JSON.stringify({ type: "runs-armed" })}\n`);
  } else if (command.action === "release-runs" && releaseRuns) {
    releaseRuns();
    releaseRuns = null;
    process.stdout.write(`${JSON.stringify({ type: "runs-released" })}\n`);
  } else if ((command.action === "approve-desktop-step-up" || command.action === "approve-grantee-desktop-step-up") && command.desktopRequestId) {
    const forGrantee = command.action === "approve-grantee-desktop-step-up";
    const browserCookie = forGrantee ? granteeCookie : ownerCookie;
    const authenticator = forGrantee ? granteeAuthn : ownerAuthn;
    const path = `/api/auth/desktop/requests/${encodeURIComponent(command.desktopRequestId)}`;
    const options = await checkedJson<StepUpOptions>(await request(`${path}/passkey-options`, "POST", {}, browserCookie), 200);
    const response = await authenticator.get(options, { userVerified: true });
    const approval = await fetch(`${origin}${path}/approve`, {
      method: "POST",
      redirect: "manual",
      headers: { origin, cookie: browserCookie, "content-type": "application/json" },
      body: JSON.stringify({ challengeId: options.challengeId, response }),
    });
    const redirect = approval.headers.get("location");
    if (approval.status !== 302 || !redirect) throw new Error(`desktop step-up approval returned ${approval.status}`);
    staleNextDesktopConfirmation = command.staleConfirmation === true;
    process.stdout.write(`${JSON.stringify({ type: "desktop-step-up-approved", redirect })}\n`);
  } else if (command.action === "revoke-owner-project") {
    for (const orgId of [granteeOrgId, secondaryOrgId, revalidationOrgId].filter(Boolean)) {
      const response = await request(`/api/projects/${ownerProjectId}/grants`, "DELETE", { orgId }, ownerCookie);
      if (response.status !== 200) throw new Error("fixture grant revocation failed");
    }
    process.stdout.write(`${JSON.stringify({ type: "project-revoked" })}\n`);
  } else if (command.action === "owner-edit-task" && command.taskId && command.title) {
    const current = await checkedJson<{ editHash: string; task: { description: string; estimateMinutes: number | null; assigneeId: string | null } }>(
      await request(`/api/tasks/${command.taskId}`, "GET", undefined, ownerCookie), 200);
    const response = await request(`/api/tasks/${command.taskId}`, "PATCH", {
      baseHash: current.editHash,
      title: command.title,
      description: current.task.description,
      estimateMinutes: current.task.estimateMinutes,
      assigneeId: current.task.assigneeId,
    }, ownerCookie);
    process.stdout.write(`${JSON.stringify({ type: "owner-edit-result", status: response.status })}\n`);
  } else if (command.action === "comment-owner-parent") {
    const comment = await checkedJson<{ id: string }>(
      await request(`/api/tasks/${ownerTaskId}/comments`, "POST", { body: "Owner realtime comment" }, ownerCookie), 201);
    process.stdout.write(`${JSON.stringify({ type: "owner-commented", commentId: comment.id })}\n`);
  } else if (command.action === "comment-owner-parent-ui") {
    const comment = await checkedJson<{ id: string }>(
      await request(`/api/tasks/${ownerTaskId}/comments`, "POST", { body: "Owner UI realtime comment" }, ownerCookie), 201);
    process.stdout.write(`${JSON.stringify({ type: "owner-commented", commentId: comment.id })}\n`);
  } else if (command.action === "comment-owner-parent-ui-reconnect") {
    const comment = await checkedJson<{ id: string }>(
      await request(`/api/tasks/${ownerTaskId}/comments`, "POST", { body: "Owner reconnect catch-up" }, ownerCookie), 201);
    process.stdout.write(`${JSON.stringify({ type: "owner-commented", commentId: comment.id })}\n`);
  } else if (command.action === "owner-checkout-task" && command.taskId) {
    const response = await request(`/api/tasks/${command.taskId}/checkout`, "POST", undefined, ownerCookie);
    const body = await response.json() as { reason?: string };
    process.stdout.write(`${JSON.stringify({ type: "owner-checkout-result", status: response.status, reason: body.reason })}\n`);
  } else if (command.action === "make-grantee-readonly" || command.action === "restore-grantee-write") {
    const permission = command.action === "make-grantee-readonly" ? "read" : "write";
    db.query("UPDATE grants SET permission = ? WHERE project_id = ? AND org_id IN (?, ?)")
      .run(permission, ownerProjectId, granteeOrgId, secondaryOrgId);
    process.stdout.write(`${JSON.stringify({ type: command.action })}\n`);
  } else if (command.action === "seed-chat-history" && command.channelId) {
    const seedSequence = ++chatHistorySeedSequence;
    const rootCount = Number.isInteger(command.rootCount) ? Math.max(0, Math.min(100, command.rootCount as number)) : 0;
    const replyCount = Number.isInteger(command.replyCount) ? Math.max(0, Math.min(100, command.replyCount as number)) : 0;
    const createdAt = Date.now() - 10_000;
    const roots = Array.from({ length: rootCount }, (_, index) => insertMessage(db, {
      channelId: command.channelId as string, authorId: command.memberId ?? null, body: `fixture-chat-root-${seedSequence}-${index}`,
      threadRootId: null, mentions: [], taskIds: [],
    }));
    const selectedRoot = roots.at(-1);
    const replies = selectedRoot ? Array.from({ length: replyCount }, (_, index) => insertMessage(db, {
      channelId: command.channelId as string, authorId: command.memberId ?? null, body: `fixture-chat-reply-${seedSequence}-${index}`,
      threadRootId: selectedRoot.id, mentions: [], taskIds: [],
    })) : [];
    const messageIds = [...roots, ...replies].map(message => message.id);
    if (messageIds.length) db.query(`UPDATE messages SET created_at = ? WHERE id IN (${messageIds.map(() => "?").join(",")})`)
      .run(createdAt, ...messageIds);
    process.stdout.write(`${JSON.stringify({ type: "chat-history-seeded", createdAt, rootIds: roots.map(message => message.id), replyIds: replies.map(message => message.id) })}\n`);
  } else if (command.action === "hold-next-chat-history-response") {
    holdNextChatHistoryResponse = true;
    holdNextChatHistoryChannelId = command.channelId ?? null;
    process.stdout.write(`${JSON.stringify({ type: "armed-chat-history-response", channelId: holdNextChatHistoryChannelId })}\n`);
  } else if (command.action === "fail-next-chat-history-response") {
    failNextChatHistoryResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "chat-history-failure-armed", status: 404 })}\n`);
  } else if (command.action === "release-chat-history-response") {
    const requestId = Number.isInteger(command.requestId) ? command.requestId as number : Math.min(...heldChatHistoryResponses.keys());
    heldChatHistoryResponses.get(requestId)?.();
    heldChatHistoryResponses.delete(requestId);
  } else if (command.action === "hold-next-chat-members-response") {
    holdNextChatMemberResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-chat-members-response" })}\n`);
  } else if (command.action === "release-chat-members-response") {
    const requestId = Number.isInteger(command.requestId) ? command.requestId as number : Math.min(...heldChatMemberResponses.keys());
    heldChatMemberResponses.get(requestId)?.();
    heldChatMemberResponses.delete(requestId);
  } else if (command.action === "set-chat-member-display-name" && command.memberId && command.displayName) {
    const update = db.query("UPDATE members SET display_name = ? WHERE id = ?").run(command.displayName, command.memberId);
    if (update.changes !== 1) throw new Error("fixture chat member name update failed");
    process.stdout.write(`${JSON.stringify({ type: "chat-member-display-name-set", memberId: command.memberId, displayName: command.displayName })}\n`);
  } else if (command.action === "post-chat-as-owner" && command.channelId && command.body) {
    const response = await request(`/api/channels/${command.channelId}/messages`, "POST", {
      body: command.body,
      ...(command.threadRootId ? { threadRootId: command.threadRootId } : {}),
    }, ownerCookie);
    const message = await response.json() as { id?: string; error?: string };
    process.stdout.write(`${JSON.stringify({ type: "chat-peer-posted", status: response.status, channelId: command.channelId, body: command.body, id: message.id ?? null, error: message.error ?? null })}\n`);
  } else if (command.action === "revoke-grantee-project") {
    for (const orgId of [granteeOrgId, secondaryOrgId]) {
      const response = await request(`/api/projects/${ownerProjectId}/grants`, "DELETE", { orgId }, ownerCookie);
      if (response.status !== 200) throw new Error("fixture project grant revocation failed");
    }
    process.stdout.write(`${JSON.stringify({ type: "grantee-project-revoked" })}\n`);
  } else if (command.action === "restore-grantee-project") {
    await stepUp(ownerAuthn, ownerCookie);
    for (const orgId of [granteeOrgId, secondaryOrgId])
      await checkedJson(await request(`/api/projects/${ownerProjectId}/grants`, "POST", { orgId, permission: "write" }, ownerCookie), 200);
    process.stdout.write(`${JSON.stringify({ type: "grantee-project-restored" })}\n`);
  } else if (command.action === "chat-post-count") {
    process.stdout.write(`${JSON.stringify({ type: "chat-post-count", count: chatPostCount })}\n`);
  } else if (command.action === "remove-chat-group-member" && command.channelId && command.memberId) {
    const membership = db.query("SELECT 1 FROM channel_members WHERE channel_id = ? AND member_id = ?")
      .get(command.channelId, command.memberId);
    if (!membership) throw new Error("fixture chat group membership was missing");
    db.query("DELETE FROM channel_members WHERE channel_id = ? AND member_id = ?")
      .run(command.channelId, command.memberId);
    process.stdout.write(`${JSON.stringify({ type: "chat-group-member-removed", channelId: command.channelId, memberId: command.memberId, channelReadCount: chatChannelReadCount })}\n`);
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
    revalidationOrgId = org.id;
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
  } else if (command.action === "remove-task" && command.taskId) {
    db.query("DELETE FROM tasks WHERE id = ? AND project_id = ?").run(command.taskId, ownerProjectId);
    process.stdout.write(`${JSON.stringify({ type: "task-removed", taskId: command.taskId })}\n`);
  } else if (command.action === "add-activation-dependency") {
    db.query("INSERT OR IGNORE INTO task_deps (task_id, depends_on) VALUES (?, ?)").run(ownerTaskId, subtaskTaskId);
    process.stdout.write(`${JSON.stringify({ type: "activation-dependency-added" })}\n`);
  } else if (command.action === "remove-seeded-subtask") {
    db.query("DELETE FROM tasks WHERE id = ?").run(subtaskTaskId);
    process.stdout.write(`${JSON.stringify({ type: "subtask-removed" })}\n`);
  } else if (command.action === "hold-next-task-read") {
    holdNextTaskRead = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-read" })}\n`);
  } else if (command.action === "release-task-read") {
    releaseHeld(releaseHeldTaskRead);
    releaseHeldTaskRead = null;
  } else if (command.action === "hold-next-task-list-response") {
    holdNextTaskListResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-list-response" })}\n`);
  } else if (command.action === "release-task-list-response") {
    const requestId = Number.isInteger(command.requestId) ? command.requestId as number : Math.min(...heldTaskListResponses.keys());
    const release = heldTaskListResponses.get(requestId);
    if (release) {
      heldTaskListResponses.delete(requestId);
      release();
    }
  } else if (command.action === "hold-next-task-detail-read") {
    holdNextTaskDetailRead = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-detail-read" })}\n`);
  } else if (command.action === "hold-next-task-detail-response") {
    holdNextTaskDetailResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-detail-response" })}\n`);
  } else if (command.action === "hold-task-detail-responses" && command.taskId) {
    holdTaskDetailResponsesFor = `/api/tasks/${command.taskId}`;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-detail-responses", path: holdTaskDetailResponsesFor })}\n`);
  } else if (command.action === "release-task-detail-responses") {
    const path = command.taskId ? `/api/tasks/${command.taskId}` : holdTaskDetailResponsesFor;
    holdTaskDetailResponsesFor = null;
    let count = 0;
    for (const [requestId, held] of heldTaskDetailResponses) {
      if (held.path !== path) continue;
      heldTaskDetailResponses.delete(requestId);
      held.release();
      count++;
    }
    process.stdout.write(`${JSON.stringify({ type: "released-task-detail-responses", path, count })}\n`);
  } else if (command.action === "hold-next-comment-write") {
    holdNextCommentWrite = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-comment-write" })}\n`);
  } else if (command.action === "hold-next-task-patch") {
    holdNextTaskPatch = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-patch" })}\n`);
  } else if (command.action === "corrupt-next-task-patch-response") {
    corruptNextTaskPatchResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "task-patch-response-corruption-armed" })}\n`);
  } else if (command.action === "omit-next-task-edit-hash-after-next-patch") {
    omitNextTaskEditHashAfterPatch = true;
    process.stdout.write(`${JSON.stringify({ type: "task-edit-hash-after-patch-armed" })}\n`);
  } else if (command.action === "restore-task-edit-hash") {
    omitTaskEditHashesUntilRestored = false;
    process.stdout.write(`${JSON.stringify({ type: "task-edit-hash-restored" })}\n`);
  } else if (command.action === "fail-next-task-detail-read-and-hold-retry") {
    failNextTaskDetailRead = true;
    holdTaskDetailReadsAfterFailure = true;
    process.stdout.write(`${JSON.stringify({ type: "task-detail-read-failure-armed" })}\n`);
  } else if (command.action === "omit-next-task-edit-hash" || command.action === "malform-next-task-edit-hash" ||
      command.action === "wrong-type-next-task-edit-hash") {
    nextTaskEditHashMode = command.action === "omit-next-task-edit-hash" ? "omit" :
      command.action === "wrong-type-next-task-edit-hash" ? "wrong-type" : "malformed";
    process.stdout.write(`${JSON.stringify({ type: "task-edit-hash-modification-armed", mode: nextTaskEditHashMode })}\n`);
  } else if (command.action === "fail-next-project-writers-read") {
    failNextProjectWritersRead = true;
    process.stdout.write(`${JSON.stringify({ type: "project-writers-read-failure-armed" })}\n`);
  } else if (command.action === "release-task-patch") {
    releaseHeld(releaseHeldTaskPatch);
    releaseHeldTaskPatch = null;
  } else if (command.action === "unauthorized-next-comment-write") {
    unauthorizedNextCommentWrite = true;
    process.stdout.write(`${JSON.stringify({ type: "unauthorized-comment-write-armed" })}\n`);
  } else if (command.action === "unauthorized-next-task-detail-read") {
    unauthorizedNextTaskDetailRead = true;
    process.stdout.write(`${JSON.stringify({ type: "unauthorized-task-detail-read-armed" })}\n`);
  } else if (command.action === "release-comment-write") {
    releaseHeld(releaseHeldCommentWrite);
    releaseHeldCommentWrite = null;
  } else if (command.action === "hold-next-comment-response") {
    holdNextCommentResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-comment-response" })}\n`);
  } else if (command.action === "release-comment-response") {
    releaseHeld(releaseHeldCommentResponse);
    releaseHeldCommentResponse = null;
  } else if (command.action === "hold-next-chat-response") {
    holdNextChatResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-chat-response" })}\n`);
  } else if (command.action === "hold-next-chat-unauthorized-response") {
    holdNextChatUnauthorizedResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-chat-unauthorized-response" })}\n`);
  } else if (command.action === "release-chat-response") {
    releaseHeld(releaseHeldChatResponse);
    releaseHeldChatResponse = null;
  } else if (command.action === "corrupt-next-comment-response") {
    corruptNextCommentResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "comment-response-corruption-armed" })}\n`);
  } else if (command.action === "corrupt-next-task-response") {
    corruptNextTaskResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "task-response-corruption-armed" })}\n`);
  } else if (command.action === "unauthorized-next-me") {
    unauthorizedNextMe = true;
    process.stdout.write(`${JSON.stringify({ type: "unauthorized-me-armed" })}\n`);
  } else if (command.action === "refuse-next-comment-for-step-up") {
    refuseNextCommentForStepUp = true;
    process.stdout.write(`${JSON.stringify({ type: "step-up-write-refusal-armed" })}\n`);
  } else if (command.action === "release-task-detail-read") {
    releaseHeld(releaseHeldTaskDetailRead);
    releaseHeldTaskDetailRead = null;
  } else if (command.action === "release-task-detail-response") {
    const requestId = Number.isInteger(command.requestId) ? command.requestId as number : Math.min(...heldTaskDetailResponses.keys());
    const held = heldTaskDetailResponses.get(requestId);
    if (held) {
      heldTaskDetailResponses.delete(requestId);
      held.release();
    }
  } else if (command.action === "hold-task-detail-reads") {
    holdTaskDetailReads = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-task-detail-reads" })}\n`);
  } else if (command.action === "release-task-detail-reads") {
    holdTaskDetailReads = false;
    for (const release of heldTaskDetailReads.splice(0)) release();
  } else if (command.action === "hold-next-workspace-read") {
    holdNextWorkspaceRead = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-workspace-read" })}\n`);
  } else if (command.action === "workspace-read-sequence") {
    process.stdout.write(`${JSON.stringify({ type: "workspace-read-sequence", readId: workspaceReadSequence })}\n`);
  } else if (command.action === "fail-next-workspace-read") {
    failNextWorkspaceRead = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-workspace-read-failure" })}\n`);
  } else if (command.action === "fail-workspace-read-after-current") {
    failWorkspaceReadAfterId = workspaceReadSequence;
    process.stdout.write(`${JSON.stringify({ type: "armed-workspace-read-failure", afterReadId: workspaceReadSequence })}\n`);
  } else if (command.action === "release-workspace-read") {
    releaseHeld(releaseHeldWorkspaceRead);
    releaseHeldWorkspaceRead = null;
  } else if (command.action === "hold-next-workspace-response") {
    holdNextWorkspaceResponse = true;
    process.stdout.write(`${JSON.stringify({ type: "armed-workspace-response" })}\n`);
  } else if (command.action === "release-workspace-response") {
    releaseHeld(releaseHeldWorkspaceResponse);
    releaseHeldWorkspaceResponse = null;
  } else if (command.action === "malform-next-org-list") {
    malformNextOrgList = true;
  } else if (command.action === "fail-held-task-read") {
    failHeldTaskRead = true;
  } else if (command.action === "snapshot") {
    process.stdout.write(`${JSON.stringify({ type: "snapshot", projectReadCount, taskDetailReadCount, writeRequestCount })}\n`);
  } else if (command.action === "stop") {
    server.stop(true);
    redirectTarget.stop(true);
    db.close();
    break;
  }
}
