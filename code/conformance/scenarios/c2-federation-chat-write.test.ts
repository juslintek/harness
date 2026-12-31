import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import type { MessageView } from "../../src/shared/chat";
import { api, openWs, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot, type Target } from "../kit/server";

const projectId = "write-chat";
const readProjectId = "read-chat";
const ownerOrg = "01903d40-0000-7000-8000-000000000003";
const homeRoot = "chat-home-root";
const messages = `/api/channels/${projectId}/messages`;
const thread = `${messages}?thread=${homeRoot}`;

function seedHome(db: Database, userId: string) {
  db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, ?, 'Chat home', 1)", [
    ownerOrg,
    "chat-home",
  ]);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES ('chat-owner', ?, 'human', ?, 'owner', 'Owner', 'owner', 1)`,
    [ownerOrg, userId],
  );
  for (const project of [projectId, readProjectId]) {
    db.run("INSERT INTO projects (id, org_id, key, name, created_at) VALUES (?, ?, ?, ?, 1)", [
      project,
      ownerOrg,
      project,
      project,
    ]);
    db.run(
      `INSERT INTO channels (id, org_id, kind, name, project_id, created_at)
       VALUES (?, ?, 'project', 'Chat', ?, 1)`,
      [project, ownerOrg, project],
    );
  }
  db.run(
    `INSERT INTO messages (id, channel_id, author_id, body, created_at)
     VALUES (?, ?, 'chat-owner', 'Home root', 2)`,
    [homeRoot, projectId],
  );
}

async function node(target: Target, home = false) {
  let session!: SeededSession;
  const server = await boot({
    target,
    env: { HARNESS_TEST_FEDERATION_PULL: "1" },
    seed(db) {
      session = seedSession(db, { admin: true, stepUp: true });
      if (home) seedHome(db, session.userId);
    },
  });
  return { server, session, client: api(server, session) };
}

type Node = Awaited<ReturnType<typeof node>>;

async function pairAndShare(home: Node, copy: Node) {
  const { token } = await home.client.json<{ token: string }>("POST", "/api/federation/invites");
  await copy.client.json("POST", "/api/federation/peers/pair", {
    body: { url: home.server.origin, token },
  });
  const { instanceId } = await copy.client.json<{ instanceId: string }>(
    "GET",
    "/api/federation/identity",
  );
  for (const [id, permission] of [
    [readProjectId, "read"],
    [projectId, "write"],
  ]) {
    await home.client.json("POST", "/api/federation/shares", {
      body: { peerId: instanceId, projectId: id, permission },
    });
  }
  await until(async () => {
    const root = await copy.client.call("GET", messages);
    const readChannel = await copy.client.call("GET", `/api/channels/${readProjectId}/messages`);
    return (
      readChannel.ok &&
      root.ok &&
      ((await root.json()) as MessageView[]).some((message) => message.id === homeRoot)
    );
  }, "the shared project channels and home root to be visible");
  return instanceId;
}

async function reshare(home: Node, copyId: string, db: Database, messageId: string) {
  const { instanceId } = await home.client.json<{ instanceId: string }>(
    "GET",
    "/api/federation/identity",
  );
  await home.client.json("POST", "/api/federation/shares", {
    body: { peerId: copyId, projectId, permission: "write" },
  });
  const row = db.query<{ origin_instance: string }, [string]>(
    "SELECT origin_instance FROM messages WHERE id = ?",
  );
  await until(() => row.get(messageId)?.origin_instance === instanceId, "the refreshed snapshot");
}

async function checkReverseChat(home: Node, copy: Node, copyId: string) {
  const socket = await openWs(home.server, `org:${ownerOrg}`, home.session);
  try {
    const reply = await copy.client.json<MessageView>("POST", messages, {
      body: { threadRootId: homeRoot, body: "Reply from copy" },
    });
    await until(
      () => socket.frames.some((frame) => (frame as { messageId?: string }).messageId === reply.id),
      "home subscribers to observe the new replica reply",
    );
    expect(await home.client.json<MessageView[]>("GET", thread)).toMatchObject([
      { id: reply.id, authorId: reply.authorId, threadRootId: homeRoot, body: "Reply from copy" },
    ]);
    using homeDb = new Database(join(home.server.home, "harness.db"), { readonly: true });
    expect(homeDb.query("SELECT origin_instance FROM messages WHERE id = ?").get(reply.id)).toEqual(
      {
        origin_instance: copyId,
      },
    );
    if (copyTarget === "zig") await reshare(home, copyId, homeDb, reply.id);
    await copy.client.json("PATCH", `${messages}/${reply.id}`, {
      body: { body: "Edited on copy" },
    });
    await until(async () => {
      const replies = await home.client.json<MessageView[]>("GET", thread);
      return replies.find(
        (message) => message.id === reply.id && message.body === "Edited on copy",
      );
    }, "the edited reply to reach the home");

    using copyDb = new Database(join(copy.server.home, "harness.db"));
    copyDb.run("PRAGMA busy_timeout = 1000");
    expect(copyDb.run("DELETE FROM messages WHERE id = ?", [reply.id]).changes).toBe(1);
    await until(
      () =>
        socket.frames.some((frame) => {
          const nudge = frame as { messageId?: string; deleted?: boolean };
          return nudge.messageId === reply.id && nudge.deleted === true;
        }),
      "the committed reply deletion to reach home subscribers",
    );
    expect(await home.client.json("GET", thread)).toEqual([]);
    expect(await home.client.json("GET", messages)).toMatchObject([{ id: homeRoot }]);
  } finally {
    socket.close();
  }
}

const copyTarget: Target = process.env.HARNESS_TARGET === "zig" ? "zig" : "ts";
const homeTargets: Target[] = copyTarget === "zig" ? ["ts", "zig"] : ["ts"];

for (const homeTarget of homeTargets) {
  test.skipIf(
    process.env.HARNESS_COPY_SOURCE !== undefined && process.env.HARNESS_COPY_SOURCE !== homeTarget,
  )(
    `C2-federation-chat-write [phase:2] [slice:federation] ${copyTarget} sends chat changes to its ${homeTarget} home`,
    async () => {
      const home = await node(homeTarget, true);
      try {
        const copy = await node(copyTarget);
        try {
          const copyId = await pairAndShare(home, copy);
          const refused = await copy.client.call(
            "POST",
            `/api/channels/${readProjectId}/messages`,
            {
              body: { body: "Read-only access" },
            },
          );
          expect(refused.status).toBe(403);
          await checkReverseChat(home, copy, copyId);
        } finally {
          await copy.server.stop();
        }
      } finally {
        await home.server.stop();
      }
    },
    60_000,
  );
}
