import { expect, test } from "bun:test";
import { rmSync } from "node:fs";
import { type WsMessage, wsMessageSchema } from "../../../shared/realtime";
import { openSocket, until } from "../../test-support/app-kit";
import { ensureProjectChannel, onMessage } from "../chat/api";
import { createOrg, grantProject } from "../orgs/api";
import {
  bootNode,
  cursorOf,
  type Node,
  pairNodes,
  pull,
  seedProject,
  shareTo,
  stubMemberOf,
} from "./sync-kit";

async function orgSocket(node: Node, orgId: string): Promise<{ ws: WebSocket; seen: WsMessage[] }> {
  const url = new URL("/ws", node.origin);
  url.protocol = "ws:";
  url.searchParams.set("topic", `org:${orgId}`);
  const ws = await openSocket(url.toString(), node.admin.headers);
  const seen: WsMessage[] = [];
  ws.onmessage = (event) => {
    const message = wsMessageSchema.parse(JSON.parse(String(event.data)));
    if (message.type === "chat" || message.type === "chatChannels") seen.push(message);
  };
  return { ws, seen };
}

function localOrg(node: Node, slug: string): string {
  return createOrg(node.db, {
    name: slug,
    slug,
    ownerUserId: node.admin.userId,
    ownerName: "Ann",
    ownerHandle: "ann",
  }).id;
}

function stopNodes(...nodes: Node[]): void {
  for (const node of nodes) {
    node.stop();
    node.db.close();
    rmSync(node.home, { recursive: true, force: true });
  }
}

function seedThread(a: Node, seed: ReturnType<typeof seedProject>, now: number): string {
  const channel = ensureProjectChannel(a.db, seed.projectId);
  const insert = a.db.query(
    `INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
  );
  insert.run("root", channel.id, null, seed.memberId, "root", now);
  insert.run("reply", channel.id, "root", seed.memberId, "reply", now);
  return channel.id;
}

async function checkRollback(a: Node, b: Node, seen: WsMessage[]): Promise<void> {
  const before = cursorOf(b, a);
  b.db.exec(`CREATE TEMP TRIGGER fail_cursor BEFORE INSERT ON fed_state
      WHEN NEW.key = 'cursor:${a.instanceId}'
      BEGIN SELECT RAISE(ABORT, 'cursor failed'); END`);
  await expect(pull(b, a)).rejects.toThrow("cursor failed");
  expect(cursorOf(b, a)).toBe(before);
  expect(b.db.query("SELECT id FROM messages WHERE id = 'reply'").get()).toBeNull();
  await Bun.sleep(30);
  expect(seen).toEqual([]);
  b.db.exec("DROP TRIGGER fail_cursor");
}

async function checkUpdates(
  a: Node,
  b: Node,
  projectId: string,
  sharedOrg: string,
  channelId: string,
  seen: WsMessage[],
  now: number,
): Promise<void> {
  const reply: WsMessage = { type: "chat", channelId, messageId: "reply", threadRootId: "root" };
  b.db.exec(`CREATE TEMP TRIGGER revoke_grant AFTER INSERT ON fed_state
      WHEN NEW.key = 'cursor:${a.instanceId}'
      BEGIN DELETE FROM grants WHERE project_id = '${projectId}' AND org_id = '${sharedOrg}'; END`);
  a.db.run("UPDATE messages SET body = 'edited', edited_at = ? WHERE id = 'reply'", [now + 1]);
  expect((await pull(b, a)).rejected).toBe(0);
  await until(() => seen.length >= 4);
  expect(seen.at(-1)).toEqual(reply);
  expect(b.db.query("SELECT body FROM messages WHERE id = 'reply'").get()).toEqual({
    body: "edited",
  });
  b.db.exec("DROP TRIGGER revoke_grant");

  a.db.run(
    "INSERT INTO messages (id, channel_id, body, created_at) VALUES ('unseen', ?, 'unseen', ?)",
    [channelId, now],
  );
  a.db.run("DELETE FROM messages WHERE id IN ('reply', 'unseen')");
  expect((await pull(b, a)).rejected).toBe(0);
  await until(() => seen.length >= 5);
  expect(seen.at(-1)).toEqual({ ...reply, deleted: true });
  expect(b.db.query("SELECT id FROM messages WHERE id = 'reply'").get()).toBeNull();

  a.db.run("UPDATE channels SET name = 'renamed' WHERE id = ?", [channelId]);
  expect((await pull(b, a)).rejected).toBe(0);
  await until(() => seen.length >= 6);
  expect(seen.at(-1)).toEqual({ type: "chatChannels" });
  a.db.run("DELETE FROM channels WHERE id = ?", [channelId]);
  expect((await pull(b, a)).rejected).toBe(0);
  await until(() => seen.length >= 7);
  expect(seen.at(-1)).toEqual({ type: "chatChannels" });
  expect(b.db.query("SELECT id FROM channels WHERE id = ?").get(channelId)).toBeNull();
}

async function listen(b: Node, projectId: string, sockets: WebSocket[]) {
  const bOrg = b.db
    .query<{ org_id: string }, [string]>("SELECT org_id FROM members WHERE id = ?")
    .get(stubMemberOf(b, b.admin.userId))?.org_id;
  if (!bOrg) throw new Error("replica org is missing");
  const sharedOrg = localOrg(b, "shared");
  grantProject(b.db, projectId, sharedOrg, "read", stubMemberOf(b, b.admin.userId));
  const owner = await orgSocket(b, bOrg);
  const granted = await orgSocket(b, sharedOrg);
  const unrelated = await orgSocket(b, localOrg(b, "unrelated"));
  sockets.push(owner.ws, granted.ws, unrelated.ws);
  return { owner, granted, unrelated, sharedOrg };
}

test("committed signed project chat updates reach only eligible open org sockets", async () => {
  const [a, b] = await Promise.all([bootNode(), bootNode({ realtime: true })]);
  const sockets: WebSocket[] = [];
  const localPosts: string[] = [];
  const off = onMessage(({ message }) => localPosts.push(message.id));
  try {
    await pairNodes(a, b);
    const seed = seedProject(a);
    a.db.run("DELETE FROM channels WHERE project_id = ?", [seed.projectId]);
    expect((await shareTo(a, seed, b, "read")).status).toBe(201);
    expect((await pull(b, a)).rejected).toBe(0);
    const { owner, granted, unrelated, sharedOrg } = await listen(b, seed.projectId, sockets);
    const now = Date.now();
    const channelId = seedThread(a, seed, now);
    await checkRollback(a, b, owner.seen);

    const chat = (messageId: string, threadRootId: string | null): WsMessage => ({
      type: "chat",
      channelId: channelId,
      messageId,
      threadRootId,
    });
    const first: WsMessage[] = [
      { type: "chatChannels" },
      chat("root", null),
      chat("reply", "root"),
    ];
    expect((await pull(b, a)).rejected).toBe(0);
    await until(() => owner.seen.length >= first.length && granted.seen.length >= first.length);
    expect(owner.seen).toEqual(first);
    expect(granted.seen).toEqual(first);
    expect(unrelated.seen).toEqual([]);

    await checkUpdates(a, b, seed.projectId, sharedOrg, channelId, owner.seen, now);
    expect(owner.seen).toHaveLength(7);
    expect(granted.seen).toEqual(first);
    expect(unrelated.seen).toEqual([]);
    expect(localPosts).toEqual([]);
  } finally {
    off();
    for (const ws of sockets) ws.close();
    stopNodes(a, b);
  }
});
