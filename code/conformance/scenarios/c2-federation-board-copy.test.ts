import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, type KeyObject, randomBytes, sign } from "node:crypto";
import { writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { MessageView } from "../../src/shared/chat";
import type { WsMessage } from "../../src/shared/realtime";
import { type Api, api, openWs, type Socket, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot, type Target } from "../kit/server";

const shares = "/api/federation/shares";
const project = "/api/projects/replica-project";
const parent = "/api/tasks/replica-parent";
const child = "/api/tasks/replica-child";
const messages = "/api/channels/replica-channel/messages";
const privateMessages = "/api/channels/private-channel/messages";
const unrelatedMessages = "/api/channels/unrelated-channel/messages";
const fillerCount = 4605;
const receiverId = "01903d40-0000-7000-8000-000000000001";
const unrelatedOrg = "01903d40-0000-7000-8000-000000000002";
type ChatNudge = Extract<WsMessage, { type: "chat" }>;
type ChatFrame = Extract<WsMessage, { type: "chat" | "chatChannels" }>;

function seedProject(db: Database, owner: SeededSession) {
  db.run(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('source-org', 'source-org', 'Source board', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('replica-project', 'source-org', 'SHARED', 'Shared board', 1),
      ('hidden-project', 'source-org', 'HIDDEN', 'Hidden board', 1);
    INSERT INTO channels (id, org_id, kind, name, project_id, created_at)
    VALUES ('replica-channel', 'source-org', 'project', 'project', 'replica-project', 1);
  `);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES ('source-member', 'source-org', 'human', ?, 'source', 'Source member', 'owner', 1)`,
    [owner.userId],
  );
}

function seedBoard(db: Database) {
  db.run(`
    INSERT INTO orgs (id, slug, name, created_at, home_instance)
    VALUES ('third-org', 'peer-third', 'Third grantee', 1, 'third');
    INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
    VALUES ('third-member', 'third-org', 'human', 'inert-third-fixture', 'third', 'Third member', 'member', 1);
    INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, assignee_id, created_by, created_at, updated_at) VALUES
      ('replica-parent', 'source-org', 'replica-project', 1, 'Parent', 'todo', 1, 'source-member', 'source-member', 1, 1),
      ('replica-child', 'source-org', 'replica-project', 2, 'Child', 'todo', 2, 'third-member', 'source-member', 1, 1),
      ('hidden-task', 'source-org', 'hidden-project', 3, 'Hidden', 'todo', 1, NULL, 'source-member', 1, 1);
    UPDATE tasks SET parent_id = 'replica-parent' WHERE id = 'replica-child';
    INSERT INTO task_deps (task_id, depends_on) VALUES ('replica-child', 'replica-parent');
  `);
  const comment = db.query(`INSERT INTO comments (id, task_id, author_id, body, created_at)
    VALUES (?, 'replica-child', 'source-member', 'Replicated comment', 1)`);
  for (let n = 0; n < fillerCount; n++) comment.run(`board-comment-${n}`);
}

function seedChat(db: Database, writer: SeededSession) {
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES
      ('snapshot-writer', 'source-org', 'human', 'inert-snapshot-fixture', 'snapshot', 'Snapshot writer', 'member', 1),
      ('chat-writer', 'source-org', 'human', ?, 'writer', 'Chat writer', 'member', 1)`,
    [writer.userId],
  );
  db.run(`
    INSERT INTO orgs (id, slug, name, created_at)
    VALUES ('former-org', 'former-org', 'Former grantee', 1);
    INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
    VALUES ('former-writer', 'former-org', 'human', 'inert-former-writer', 'former', 'Former writer', 'member', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
    VALUES ('former-grant', 'replica-project', 'former-org', 'write', 'source-member', 1);
    INSERT INTO channels (id, org_id, kind, name, created_at)
    VALUES ('private-channel', 'source-org', 'group', 'Private', 1);
    INSERT INTO channel_members (channel_id, member_id) VALUES ('private-channel', 'chat-writer');
    INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at) VALUES
      ('root-a', 'replica-channel', NULL, 'snapshot-writer', 'Snapshot root', 2),
      ('root-c', 'replica-channel', NULL, 'former-writer', 'Third root', 2),
      ('root-b', 'replica-channel', NULL, 'source-member', 'Second root', 2),
      ('reply-c', 'replica-channel', 'root-a', 'source-member', 'Third reply', 3),
      ('reply-b', 'replica-channel', 'root-a', 'source-member', 'Second reply', 3),
      ('reply-a', 'replica-channel', 'root-a', 'snapshot-writer', 'Snapshot reply', 3),
      ('private-snapshot', 'private-channel', NULL, 'chat-writer', 'Private snapshot', 4);
    DELETE FROM grants WHERE id = 'former-grant';
  `);
}

async function instance(
  target: Target,
  seed: (db: Database, owner: SeededSession) => void,
  pull = false,
  migrationVersion?: number,
) {
  let owner!: SeededSession;
  const server = await boot({
    target,
    migrationVersion,
    env: { HARNESS_TEST_FEDERATION_PULL: pull ? "1" : "0" },
    seed: (db) => {
      owner = seedSession(db, { admin: true, stepUp: true });
      seed(db, owner);
    },
  });
  return { server, owner, client: api(server, owner) };
}

function seedPeer(db: Database, id: string, url: string, key: string) {
  db.run("INSERT INTO peers (id, name, url, public_key, paired_at) VALUES (?, ?, ?, ?, 1)", [
    id,
    id,
    url,
    key,
  ]);
}

function seedStranger(db: Database) {
  const stranger = seedSession(db);
  db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, 'unrelated', 'Unrelated', 1)", [
    unrelatedOrg,
  ]);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES ('unrelated-member', ?, 'human', ?, 'stranger', 'Stranger', 'member', 1)`,
    [unrelatedOrg, stranger.userId],
  );
  db.run(
    `INSERT INTO channels (id, org_id, kind, name, created_at)
     VALUES ('unrelated-channel', ?, 'org', 'Unrelated chat', 1)`,
    [unrelatedOrg],
  );
  return stranger;
}

async function flushSource(home: Booted, sourceId: string, receiverKey: KeyObject) {
  const path = "/federation/changes?since=0&limit=1";
  const timestamp = String(Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const hash = createHash("sha256").update("").digest("hex");
  const message = ["GET", path, timestamp, nonce, hash, receiverId, sourceId].join("\n");
  await api(home).json("GET", path, {
    headers: {
      origin: null,
      "x-harness-instance": receiverId,
      "x-harness-timestamp": timestamp,
      "x-harness-nonce": nonce,
      "x-harness-signature": sign(null, Buffer.from(message), receiverKey).toString("base64url"),
    },
  });
}

function seedCopy(
  db: Database,
  home: Booted,
  sourceId: string,
  sourceKey: string,
  receiverKey: KeyObject,
  tail: number | undefined,
) {
  db.run("INSERT INTO instance (id, created_at) VALUES (?, 1)", [receiverId]);
  seedPeer(db, sourceId, home.origin, sourceKey);
  if (tail !== undefined) {
    db.run("INSERT INTO fed_state (key, value) VALUES (?, ?), (?, ?)", [
      `cursor:board-v1:${sourceId}`,
      String(tail),
      `cursor:board-v1:${sourceId}:lookahead`,
      String(tail),
    ]);
  }
  const key = receiverKey.export({ format: "der", type: "pkcs8" }).toString("base64");
  writeFileSync(
    join(dirname(db.filename), "secrets.json"),
    JSON.stringify({ "federation.key": key }),
    { mode: 0o600 },
  );
}

async function startHome(target: Target, viewerKey: KeyObject, withBoard: boolean) {
  let writer!: SeededSession;
  const home = await instance(target, (db, owner) => {
    seedProject(db, owner);
    if (withBoard) seedBoard(db);
    writer = seedSession(db);
    seedChat(db, writer);
    if (withBoard) {
      db.run(`
        INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
        VALUES ('third-grant', 'replica-project', 'third-org', 'write', 'source-member', 1)
      `);
    }
    seedPeer(
      db,
      receiverId,
      "http://127.0.0.1:1",
      viewerKey.export({ format: "der", type: "spki" }).toString("base64"),
    );
  });
  return { ...home, writer: api(home.server, writer) };
}

async function startCopy(
  target: Target,
  home: Booted,
  source: { instanceId: string; publicKey: string; tail?: number },
  viewerKey: KeyObject,
) {
  let stranger!: SeededSession;
  const copy = await instance(
    target,
    (db) => {
      seedCopy(db, home, source.instanceId, source.publicKey, viewerKey, source.tail);
      stranger = seedStranger(db);
    },
    true,
    source.tail === undefined ? undefined : 54,
  );
  return { ...copy, stranger };
}

async function checkImportedBoard(copy: Api, db: Database) {
  const tasks = await until(
    async () => {
      const response = await copy.call("GET", `${project}/tasks`);
      if (!response.ok) return null;
      const rows = (await response.json()) as { id: string }[];
      return rows.some((row) => row.id === "replica-child") ? rows : null;
    },
    "visible copy of the shared board",
    25_000,
  );
  expect(tasks).toEqual([
    expect.objectContaining({ id: "replica-parent", title: "Parent after share" }),
    expect.objectContaining({
      id: "replica-child",
      parentId: "replica-parent",
      assigneeId: "third-member",
    }),
  ]);
  const detail = await until(
    async () => {
      const data = await copy.json<{ comments: unknown[] }>("GET", child);
      return data.comments.length === fillerCount ? data : null;
    },
    "all comments after bounded lookahead",
    30_000,
  );
  expect(detail.comments).toHaveLength(fillerCount);
  expect((await copy.call("GET", "/api/projects/hidden-project/tasks")).status).toBe(404);
  expect(db.query("SELECT slug FROM orgs WHERE id = 'third-org'").get()).toMatchObject({
    slug: expect.not.stringMatching(/^peer-/),
  });
  expect(db.query("SELECT user_id FROM members WHERE id = 'third-member'").get()).toEqual({
    user_id: "remote:third-member",
  });
  expect(
    db.query("SELECT 1 FROM fed_changes WHERE row_id IN ('replica-child','replica-parent')").get(),
  ).toBeNull();
}

async function checkChatSnapshot(copy: Api, unrelated: Api, db: Database) {
  const all = await copy.json<MessageView[]>("GET", messages);
  expect(all.map(({ id }) => id)).toEqual(["root-a", "root-b", "root-c"]);
  expect(all[0]).toMatchObject({
    channelId: "replica-channel",
    threadRootId: null,
    body: "Snapshot root",
    replyCount: 3,
    authorId: "snapshot-writer",
    author: { handle: "snapshot", displayName: "Snapshot writer", kind: "human" },
  });
  const thread = await copy.json<MessageView[]>("GET", `${messages}?thread=root-a`);
  expect(thread.map(({ id, threadRootId }) => [id, threadRootId])).toEqual([
    ["reply-a", "root-a"],
    ["reply-b", "root-a"],
    ["reply-c", "root-a"],
  ]);
  expect(thread[0]).toMatchObject({ body: "Snapshot reply", authorId: "snapshot-writer" });
  expect(all.find(({ id }) => id === "root-c")).toMatchObject({
    body: "Third root",
    authorId: null,
    author: null,
  });
  expect(db.query("SELECT id FROM members WHERE id = 'former-writer'").get()).toBeNull();
  for (const [scope, latest, before, earlier] of [
    [`${messages}?`, ["root-b", "root-c"], "2:root-b", ["root-a"]],
    [`${messages}?thread=root-a&`, ["reply-b", "reply-c"], "3:reply-b", ["reply-a"]],
  ] as const) {
    const page = await copy.json<MessageView[]>("GET", `${scope}limit=2`);
    const older = await copy.json<MessageView[]>("GET", `${scope}limit=2&before=${before}`);
    expect(page.map(({ id }) => id)).toEqual([...latest]);
    expect(older.map(({ id }) => id)).toEqual([...earlier]);
  }
  expect(db.query("SELECT id FROM members WHERE id = 'chat-writer'").get()).toBeNull();
  const body = { body: "Unsent local message" };
  expect((await copy.call("PATCH", `${messages}/root-a`, { body })).status).toBe(403);
  expect((await unrelated.call("POST", messages, { body })).status).toBe(404);
}

async function checkChatReply(copy: Api, expected: MessageView) {
  const thread = await copy.json<MessageView[]>("GET", `${messages}?thread=root-a`);
  const imported = thread.find(({ id }) => id === expected.id);
  expect(imported).toEqual(expected);
  expect(imported).toMatchObject({
    authorId: "chat-writer",
    author: { handle: "writer", displayName: "Chat writer", kind: "human" },
    threadRootId: "root-a",
  });
}

function chatFrames(socket: Socket) {
  return socket.frames.filter(
    (frame) =>
      typeof frame === "object" &&
      frame !== null &&
      "type" in frame &&
      (frame.type === "chat" || frame.type === "chatChannels"),
  );
}

async function checkChatFrame(socket: Socket, index: number, expected: ChatFrame, what: string) {
  const frame = await until(() => chatFrames(socket)[index], what, 8_000);
  expect(frame).toEqual(expected);
}

async function checkChatIncremental(
  home: Booted,
  writer: Api,
  copy: Api,
  db: Database,
  socket: Socket,
) {
  const secret = await writer.json<MessageView>("POST", privateMessages, {
    body: { body: "Private incremental" },
  });
  const posted = await writer.json<MessageView>("POST", messages, {
    body: { body: "Reply after share", threadRootId: "root-a" },
  });
  expect(posted).toMatchObject({ body: "Reply after share", editedAt: null });
  const nudge: ChatNudge = {
    type: "chat",
    channelId: posted.channelId,
    messageId: posted.id,
    threadRootId: posted.threadRootId,
  };
  await checkChatFrame(socket, 0, nudge, "replica WebSocket nudge for the posted reply");
  await checkChatReply(copy, posted);
  const edited = await writer.json<MessageView>("PATCH", `${messages}/${posted.id}`, {
    body: { body: "Edited reply after share" },
  });
  expect(edited).toMatchObject({
    id: posted.id,
    body: "Edited reply after share",
  });
  expect(typeof edited.editedAt).toBe("number");
  await checkChatFrame(socket, 1, nudge, "replica WebSocket nudge for the edited reply");
  await checkChatReply(copy, edited);
  expect(db.query("SELECT user_id FROM members WHERE id = 'chat-writer'").get()).toEqual({
    user_id: "remote:chat-writer",
  });
  expect((await copy.call("GET", privateMessages)).status).toBe(404);
  expect(db.query("SELECT id FROM channels WHERE id = 'private-channel'").get()).toBeNull();
  expect(
    db.query("SELECT id FROM messages WHERE id IN ('private-snapshot', ?)").get(secret.id),
  ).toBeNull();
  using sourceDb = new Database(join(home.home, "harness.db"), { readonly: true });
  expect(
    sourceDb
      .query(
        "SELECT row_id FROM fed_changes WHERE row_id IN ('private-channel', 'private-snapshot', ?)",
      )
      .get(secret.id),
  ).toBeNull();
  expect(
    db.query("SELECT row_id FROM fed_changes WHERE table_name IN ('channels','messages')").get(),
  ).toBeNull();
  return nudge;
}

async function checkChatDeletion(
  home: Booted,
  copy: Api,
  db: Database,
  socket: Socket,
  nudge: ChatNudge,
  target: Target,
) {
  using sourceDb = new Database(join(home.home, "harness.db"));
  sourceDb.run("PRAGMA foreign_keys = ON");
  expect(sourceDb.run("DELETE FROM messages WHERE id = ?", [nudge.messageId]).changes).toBe(1);
  const deleted = { ...nudge, deleted: true } satisfies ChatNudge;
  await checkChatFrame(socket, 2, deleted, "replica WebSocket nudge for the deleted reply");
  const thread = await copy.json<MessageView[]>("GET", `${messages}?thread=root-a`);
  expect(thread.map(({ id }) => id)).toEqual(["reply-a", "reply-b", "reply-c"]);

  sourceDb.run("DELETE FROM channels WHERE id = 'replica-channel'");
  await checkChatFrame(
    socket,
    3,
    { type: "chatChannels" },
    "replica WebSocket channel deletion nudge",
  );
  expect((await copy.call("GET", messages)).status).toBe(404);
  const tombstones = target === "zig" ? "fed_copy_tombstones" : "fed_tombstones";
  expect(
    db
      .query(
        `SELECT 1 FROM ${tombstones} WHERE table_name = 'channels' AND row_id = 'replica-channel'`,
      )
      .get(),
  ).not.toBeNull();
  expect(db.query("SELECT id FROM channels WHERE id = 'replica-channel'").get()).toBeNull();
  expect(db.query("SELECT id FROM messages WHERE channel_id = 'replica-channel'").get()).toBeNull();
  expect(chatFrames(socket)).toEqual([nudge, nudge, deleted, { type: "chatChannels" }]);
}

async function checkLiveChat(
  home: Booted,
  writer: Api,
  copy: Awaited<ReturnType<typeof startCopy>>,
  copyDb: Database,
  target: Target,
) {
  const receiverOrg = copyDb
    .query<{ id: string }, [string, string]>(
      "SELECT o.id FROM members m JOIN orgs o ON o.id = m.org_id WHERE m.user_id = ? AND o.home_instance = ?",
    )
    .get(copy.owner.userId, receiverId);
  if (!receiverOrg) throw new Error("local receiver org membership missing");
  const topic = `org:${receiverOrg.id}`;
  const strangerApi = api(copy.server, copy.stranger);
  expect((await strangerApi.call("GET", messages)).status).toBe(404);
  await expect(openWs(copy.server, topic, copy.stranger)).rejects.toThrow("was refused");
  const sockets: Socket[] = [];
  try {
    const reader = await openWs(copy.server, topic, copy.owner);
    sockets.push(reader);
    const unrelated = await openWs(copy.server, `org:${unrelatedOrg}`, copy.stranger);
    sockets.push(unrelated);
    const nudge = await checkChatIncremental(home, writer, copy.client, copyDb, reader);
    await checkChatDeletion(home, copy.client, copyDb, reader, nudge, target);
    const localMessage = await strangerApi.json<MessageView>("POST", unrelatedMessages, {
      body: { body: "Unrelated local message" },
    });
    const localNudge: ChatNudge = {
      type: "chat",
      channelId: localMessage.channelId,
      messageId: localMessage.id,
      threadRootId: null,
    };
    await checkChatFrame(unrelated, 0, localNudge, "local chat nudge on the unrelated org topic");
    expect(chatFrames(unrelated)).toEqual([localNudge]);
  } finally {
    for (const socket of sockets) socket.close();
  }
}

async function checkIncremental(home: Api, copy: Api, db: Database) {
  const removal = await home.call("DELETE", `${child}/deps`, {
    body: { dependsOn: "replica-parent" },
  });
  expect(removal.status).toBe(200);
  await home.json("PATCH", child, { body: { title: "Updated by home" } });
  await until(
    () => {
      const task = db
        .query<{ title: string }, []>("SELECT title FROM tasks WHERE id = 'replica-child'")
        .get();
      const tombstone = db
        .query(
          "SELECT 1 FROM fed_copy_tombstones WHERE table_name = 'task_deps' AND row_id = 'replica-child:replica-parent'",
        )
        .get();
      return task?.title === "Updated by home" && tombstone != null;
    },
    "task update and dependency tombstone",
    25_000,
  );
  expect(await copy.json("GET", `${project}/deps`)).toEqual([]);
}

const homeTarget: Target = process.env.HARNESS_COPY_SOURCE === "zig" ? "zig" : "ts";

async function shareSource(home: Awaited<ReturnType<typeof startHome>>, key: KeyObject) {
  const identity = await home.client.json<{ instanceId: string; publicKey: string }>(
    "GET",
    "/api/federation/identity",
  );
  await home.client.json("POST", shares, {
    body: { projectId: "replica-project", peerId: receiverId, permission: "write" },
  });
  await flushSource(home.server, identity.instanceId, key);
  return identity;
}

async function prepareSource(home: Awaited<ReturnType<typeof startHome>>, key: KeyObject) {
  const identity = await shareSource(home, key);
  await home.client.json("PATCH", parent, { body: { title: "Parent after share" } });
  await flushSource(home.server, identity.instanceId, key);
  using db = new Database(join(home.server.home, "harness.db"), { readonly: true });
  const lastSeq = db.query<{ seq: number }, [string]>(
    "SELECT MAX(seq) AS seq FROM fed_changes WHERE row_id = ? AND table_name = 'tasks'",
  );
  const tail = lastSeq.get("replica-parent")?.seq ?? 0;
  expect(tail - (lastSeq.get("replica-child")?.seq ?? 0)).toBeGreaterThan(4096);
  return { ...identity, tail };
}

async function checkCursorReplay(db: Database, sourceId: string, tail: number) {
  expect(
    db.query<{ user_version: number }, []>("PRAGMA user_version").get()?.user_version,
  ).toBeGreaterThan(54);
  expect(db.query("SELECT 1 FROM fed_pending_copy WHERE peer_id = ?").get(sourceId)).toBeNull();
  const cursor = db.query<{ value: string }, [string]>("SELECT value FROM fed_state WHERE key = ?");
  const committed = await until(() => {
    const value = Number(cursor.get(`cursor:board-v1:${sourceId}`)?.value);
    return value >= tail ? value : null;
  }, "accepted cursor to finish replaying the lookahead pages");
  expect(committed).toBeGreaterThanOrEqual(tail);
  expect(cursor.get(`cursor:board-v1:${sourceId}:lookahead`)).toBeNull();
  expect(cursor.get(`cursor:${sourceId}`)).toBeNull();
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-federation-board-copy [phase:2] [slice:federation] reads a paired board and project chat through multiple feed pages",
  async () => {
    const viewer = generateKeyPairSync("ed25519");
    const home = await startHome(homeTarget, viewer.publicKey, true);
    try {
      const source = await prepareSource(home, viewer.privateKey);
      const copy = await startCopy("zig", home.server, source, viewer.privateKey);
      try {
        using copyDb = new Database(join(copy.server.home, "harness.db"), { readonly: true });
        await checkImportedBoard(copy.client, copyDb);
        const stranger = api(copy.server, copy.stranger);
        expect((await stranger.call("PATCH", child, { body: { title: "Refused" } })).status).toBe(
          404,
        );
        await checkCursorReplay(copyDb, source.instanceId, source.tail);
        await checkChatSnapshot(copy.client, stranger, copyDb);
        await checkIncremental(home.client, copy.client, copyDb);
        await checkLiveChat(home.server, home.writer, copy, copyDb, "zig");
      } finally {
        await copy.server.stop();
      }
    } finally {
      await home.server.stop();
    }
  },
);

test.skipIf(process.env.HARNESS_TARGET === "zig")(
  "C2-federation-board-copy [phase:2] [slice:federation] Bun replica nudges project chat subscribers",
  async () => {
    const viewer = generateKeyPairSync("ed25519");
    const home = await startHome(homeTarget, viewer.publicKey, false);
    try {
      const source = await shareSource(home, viewer.privateKey);
      const copy = await startCopy("ts", home.server, source, viewer.privateKey);
      try {
        await until(async () => {
          const response = await copy.client.call("GET", `${messages}?thread=root-a`);
          if (!response.ok) return false;
          const thread = (await response.json()) as MessageView[];
          return thread.length === 3;
        }, "visible project chat snapshot on the Bun replica");
        using copyDb = new Database(join(copy.server.home, "harness.db"), { readonly: true });
        await checkLiveChat(home.server, home.writer, copy, copyDb, "ts");
      } finally {
        await copy.server.stop();
      }
    } finally {
      await home.server.stop();
    }
  },
);
