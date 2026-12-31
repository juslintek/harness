import { afterAll, expect, test } from "bun:test";
import { type WsMessage, wsMessageSchema } from "../shared/realtime";
import { createSession } from "./features/auth/api";
import { createGroup, postMessage } from "./features/chat/api";
import { checkAction, decideApproval, listApprovals } from "./features/guard/api";
import { createOrg, memberForUser } from "./features/orgs/api";
import { killRun, startRun, waitForRun } from "./features/runtimes/api";
import {
  agentPid,
  cleanup,
  type Fixture,
  fakeDeps,
  fixture,
  gone,
  transcript,
} from "./features/runtimes/manager-kit";
import { createApp } from "./http";
import { closeRealtimeSockets, websocket, wireRealtime } from "./realtime";
import { listenDeferred, openSocket, sessionHeaders, until } from "./test-support/app-kit";

afterAll(cleanup);

test("shutdown closes tracked WebSockets so the server drain resolves", async () => {
  const { db } = fixture();
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: (request, srv) => {
      srv.upgrade(request, {
        data: { db, topic: "runs", sessionId: "s", userId: "u", expiresAt: 0 },
      });
      return new Response(null);
    },
    websocket,
  });
  const socket = new WebSocket(`ws://127.0.0.1:${server.port}`);
  const opened = new Promise<void>((resolve, reject) => {
    socket.onopen = () => resolve();
    socket.onerror = () => reject(new Error("WebSocket failed to open"));
  });
  const closed = new Promise<CloseEvent>((resolve) => {
    socket.onclose = resolve;
  });
  try {
    await opened;
    const drain = server.stop();
    closeRealtimeSockets();
    await drain;
    expect((await closed).code).toBe(1001);
  } finally {
    socket.close();
    await server.stop(true);
  }
});

function collect(ws: WebSocket): WsMessage[] {
  const seen: WsMessage[] = [];
  ws.onmessage = (e) => seen.push(wsMessageSchema.parse(JSON.parse(String(e.data))));
  return seen;
}

async function boot(x: Fixture): Promise<{
  port: number;
  deps: ReturnType<typeof fakeDeps>;
  headers: Record<string, string>;
  stop: () => Promise<void>;
}> {
  const { server, port, attach } = listenDeferred();
  const deps = fakeDeps(x, [{ say: "working" }, { hang: true }], { port });
  const app = createApp({
    db: x.db,
    home: x.home,
    port,
    rp: { id: "localhost", name: "Harness", origin: `http://localhost:${port}` },
    instanceId: "i",
    version: "1",
    runDeps: deps,
  });
  attach(app);
  const off = wireRealtime(x.db, server);
  const { headers } = await sessionHeaders(x.db, {
    admin: true,
    stepUp: true,
    origin: `http://localhost:${port}`,
  });
  return {
    port,
    deps,
    headers,
    stop: async () => {
      off();
      await server.stop(true);
    },
  };
}

// The guard asks, the human denies: both sockets must hear about it via the real listeners.
async function askAndDeny(x: Fixture, runId: string): Promise<void> {
  const scope = { root: x.repo, home: "/home/u", defaultBranch: "main" };
  const outcome = checkAction(
    x.db,
    { id: runId, prompt: "go", scope },
    { kind: "fetch", paths: [] },
    { approvalTimeoutMs: 60_000 },
  );
  await until(() => listApprovals(x.db, "pending").length === 1);
  const [row] = listApprovals(x.db, "pending");
  expect(decideApproval(x.db, row?.id ?? "", "deny", "admin")).toBe(true);
  expect((await outcome).verdict).toBe("deny");
}

test("approval changes and run events reach authenticated sockets through the real listeners", async () => {
  const x = fixture();
  const app = await boot(x);
  try {
    const runId = await startRun(x.db, app.deps, { agentId: "fake", repo: x.repo, prompt: "go" });
    const base = `ws://127.0.0.1:${app.port}/ws?topic=`;
    const approvals = collect(await openSocket(`${base}approvals`, app.headers));
    const runTopic = collect(await openSocket(`${base}run:${runId}`, app.headers));
    const runs = collect(await openSocket(`${base}runs`, app.headers));

    await until(() => transcript(x, runId).includes("working"));
    await askAndDeny(x, runId);
    const statuses = (): string[] =>
      approvals.flatMap((m) => (m.type === "approval" ? [m.approval.status] : []));
    await until(() => statuses().includes("pending") && statuses().includes("denied"));
    await until(() => runTopic.some((m) => m.type === "event" && m.event.kind === "approval"));

    killRun(x.db, runId);
    await until(() => runTopic.some((m) => m.type === "event" && m.event.kind === "run"));
    await until(() => runs.some((m) => m.type === "run" && m.run.state === "killed"));
    await waitForRun(runId);
    expect(gone(agentPid(x, runId))).toBe(true);
  } finally {
    await app.stop();
  }
});

test("private chat edits reach only sockets on their own home", async () => {
  const homes = await Promise.all(
    [fixture(), fixture()].map(async (home) => ({ db: home.db, app: await boot(home) })),
  );
  const userId = Bun.randomUUIDv7();
  try {
    const fixtures = homes.map(({ db, app }) => {
      db.run("INSERT INTO users (id, email, name, created_at) VALUES (?, ?, 'Writer', 1)", [
        userId,
        "writer@example.test",
      ]);
      const { token } = createSession(db, userId, "passkey", null);
      const headers = { ...app.headers, cookie: `harness_session=${token}` };
      const org = createOrg(db, {
        name: "Acme",
        slug: "acme",
        ownerUserId: userId,
        ownerName: "Writer",
        ownerHandle: "writer",
      });
      const authorId = memberForUser(db, org.id, userId)?.id as string;
      const channel = createGroup(db, org.id, "Ops", [], authorId);
      const message = postMessage(db, { channelId: channel.id, authorId, body: "before" });
      return { app, headers, org, channel, message };
    });
    const sockets = await Promise.all(
      fixtures.map(async ({ app, headers, org }) =>
        collect(await openSocket(`ws://127.0.0.1:${app.port}/ws?topic=org:${org.id}`, headers)),
      ),
    );
    for (const { app, headers, channel, message } of fixtures) {
      const response = await fetch(
        `http://127.0.0.1:${app.port}/api/channels/${channel.id}/messages/${message.id}`,
        { method: "PATCH", headers, body: JSON.stringify({ body: "after" }) },
      );
      expect(response.status).toBe(200);
      await response.text();
    }
    await until(() =>
      fixtures.every(({ message }, index) =>
        sockets[index]?.some((event) => event.type === "chat" && event.messageId === message.id),
      ),
    );
    expect(sockets).toEqual(
      fixtures.map(({ channel, message }) => [
        { type: "chat", channelId: channel.id, messageId: message.id, threadRootId: null },
      ]),
    );
  } finally {
    await Promise.all(homes.map(({ app }) => app.stop()));
  }
});
