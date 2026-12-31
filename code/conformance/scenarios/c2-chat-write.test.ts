import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { MessageView } from "../../src/shared/chat";
import { api, openWs, type Socket, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const orgA = "00000000-0000-7000-8000-000000000001";
const orgB = "00000000-0000-7000-8000-000000000002";
const actors = ["owner", "outsider", "grantee", "duplicate"] as const;
type Actor = (typeof actors)[number];

type Sessions = Record<Actor, SeededSession>;
type Api = ReturnType<typeof api>;
const channel = "/api/channels/project-chat/messages";
const privateChannel = "/api/channels/private-chat/messages";

function seedChat(db: Database, sessions: Sessions): void {
  for (const actor of actors) sessions[actor] = seedSession(db);
  db.query(
    "INSERT INTO orgs (id, slug, name, created_at) VALUES (?, 'alpha', 'Alpha', 1), (?, 'beta', 'Beta', 1)",
  ).run(orgA, orgB);
  for (const [member, org, handle] of [
    ["owner", orgA, "double"],
    ["outsider", orgA, "outsider"],
    ["grantee", orgB, "grantee"],
    ["duplicate", orgB, "double"],
  ] as const) {
    db.query(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, 'member', 1)",
    ).run(member, org, sessions[member].userId, handle, member);
  }
  db.query(
    "INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project', ?, 'PROJ', 'Project', 1), ('other', ?, 'OTHER', 'Other', 1)",
  ).run(orgA, orgA);
  db.query(
    "INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES ('read-grant', 'project', ?, 'read', 'owner', 1)",
  ).run(orgB);
  db.query(
    "INSERT INTO channels (id, org_id, kind, name, project_id, created_at) VALUES ('project-chat', ?, 'project', 'Project', 'project', 1), ('private-chat', ?, 'group', 'Private', NULL, 1)",
  ).run(orgA, orgA);
  db.query(
    "INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES ('helper', ?, 'agent', 'fixture-helper', 'helper', 'Helper', 'member', 1)",
  ).run(orgA);
  db.exec(
    "INSERT INTO channel_members (channel_id, member_id) VALUES ('private-chat', 'owner'), ('private-chat', 'helper'); INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES ('helper-cap', 'agent', 'helper', 'heartbeat.maxRunsPerHour', '1', 'owner', 1)",
  );
  db.query(
    "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('prior-run', 'helper', 'assignment', 'done', 'run-prior', 1, ?)",
  ).run(Date.now());
  db.query(
    "INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES ('task-one', ?, 'project', 5, 'Visible', '', 'todo', 1, 'owner', 1, 1), ('task-other', ?, 'other', 6, 'Other', '', 'todo', 2, 'owner', 1, 1)",
  ).run(orgA, orgA);
  db.exec(
    "CREATE TRIGGER reject_fixture_task BEFORE INSERT ON message_tasks WHEN (SELECT body FROM messages WHERE id = NEW.message_id) = 'rollback @grantee @helper #5' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END",
  );
}

async function checkPostAccess(server: Booted, sessions: Sessions, owner: Api): Promise<void> {
  expect((await api(server, sessions.outsider).call("POST", privateChannel)).status).toBe(404);
  const denied = await api(server, sessions.grantee).call("POST", channel);
  expect([denied.status, await denied.json()]).toEqual([403, { error: "forbidden" }]);
  for (const body of [
    { body: "" },
    { body: "🚀".repeat(8001) },
    { body: "valid", threadRootId: null },
    { body: "valid", threadRootId: "" },
    { body: "valid", extra: true },
  ]) {
    const bad = await owner.call("POST", channel, { body });
    expect([bad.status, await bad.json()]).toEqual([400, { error: "invalid body" }]);
  }
}

async function postThread(
  owner: Api,
): Promise<{ rootId: string; secretId: string; replyId: string }> {
  const posted = await owner.call("POST", channel, {
    body: { body: " @double @grantee #5 #6 `#99` " },
  });
  expect(posted.status).toBe(201);
  const root = (await posted.json()) as MessageView;
  expect(root).toEqual({
    id: expect.any(String),
    createdAt: expect.any(Number),
    channelId: "project-chat",
    authorId: "owner",
    author: { handle: "double", displayName: "owner", kind: "human" },
    threadRootId: null,
    body: " @double @grantee #5 #6 `#99` ",
    editedAt: null,
    replyCount: 0,
    mentions: ["grantee"],
    taskIds: ["task-one"],
    tasks: [{ number: 5, projectId: "project" }],
  });

  const secret = await owner.json<{ id: string }>("POST", privateChannel, {
    body: { body: "secret @helper" },
  });
  const reply = await owner.json<{ id: string; threadRootId: string }>("POST", channel, {
    body: { body: "reply", threadRootId: root.id },
  });
  expect(reply.threadRootId).toBe(root.id);
  for (const [threadRootId, message] of [
    [secret.id, "bad thread root"],
    ["absent", "bad thread root"],
    [reply.id, "cannot reply to a reply"],
  ]) {
    const bad = await owner.call("POST", channel, { body: { body: "bad", threadRootId } });
    expect([bad.status, await bad.json()]).toEqual([400, { error: "invalid", message }]);
  }
  const rolledBack = await owner.call("POST", channel, {
    body: { body: "rollback @grantee @helper #5" },
  });
  expect([rolledBack.status, await rolledBack.json()]).toEqual([400, { error: "invalid" }]);
  expect(await owner.json("GET", channel)).toEqual([{ ...root, replyCount: 1 }]);
  expect(await owner.json("GET", `${channel}?thread=${root.id}`)).toEqual([reply]);
  return { rootId: root.id, secretId: secret.id, replyId: reply.id };
}

function checkMentionWake(server: Booted, messageId: string): void {
  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    expect(
      db
        .query(
          "SELECT member_id, channel_id, message_id, caused_by, status FROM wakeups WHERE reason = 'mention'",
        )
        .all(),
    ).toEqual([
      {
        member_id: "helper",
        channel_id: "private-chat",
        message_id: messageId,
        caused_by: "owner",
        status: "skipped",
      },
    ]);
  } finally {
    db.close();
  }
}

async function checkNudges(
  ownerWs: Socket,
  outsiderWs: Socket,
  granteeWs: Socket,
  { rootId, secretId, replyId }: Awaited<ReturnType<typeof postThread>>,
): Promise<void> {
  const nudge = (channelId: string, messageId: string, threadRootId: string | null) => ({
    type: "chat",
    channelId,
    messageId,
    threadRootId,
  });
  const projectFrames = [
    nudge("project-chat", rootId, null),
    nudge("project-chat", replyId, rootId),
  ];
  await until(
    () =>
      ownerWs.frames.length >= 3 && outsiderWs.frames.length >= 2 && granteeWs.frames.length >= 2,
    "chat nudges",
  );
  expect(ownerWs.frames).toEqual([
    projectFrames[0],
    nudge("private-chat", secretId, null),
    projectFrames[1],
  ]);
  expect(outsiderWs.frames).toEqual(projectFrames);
  expect(granteeWs.frames).toEqual(projectFrames);
}

test("chat posts threads and references atomically, nudging only the visible audience", async () => {
  const sessions = {} as Sessions;
  const server = await boot({ seed: (db) => seedChat(db, sessions) });
  const owner = api(server, sessions.owner);
  const sockets: Socket[] = [];
  try {
    await checkPostAccess(server, sessions, owner);
    for (const [org, actor] of [
      [orgA, "owner"],
      [orgA, "outsider"],
      [orgB, "grantee"],
    ] as const) {
      sockets.push(await openWs(server, `org:${org}`, sessions[actor]));
    }
    const [ownerWs, outsiderWs, granteeWs] = sockets;
    if (!ownerWs || !outsiderWs || !granteeWs) throw new Error("chat sockets missing");
    const thread = await postThread(owner);
    await checkNudges(ownerWs, outsiderWs, granteeWs, thread);
    checkMentionWake(server, thread.secretId);
  } finally {
    for (const socket of sockets) socket.close();
    await server.stop();
  }
});

async function checkInvalidEditBodies(owner: Api, path: string, body: string, rootId: string) {
  for (const invalid of [
    { body: "" },
    { body: "🚀".repeat(8001) },
    { body, threadRootId: rootId },
  ]) {
    const bad = await owner.call("PATCH", path, { body: invalid });
    expect([bad.status, await bad.json()]).toEqual([400, { error: "invalid body" }]);
  }
}

async function checkRemoteEditDenied(server: Booted, owner: Api, replyId: string, body: string) {
  const db = new Database(`${server.home}/harness.db`);
  try {
    db.query("UPDATE messages SET origin_instance = 'remote' WHERE id = ?").run(replyId);
    const refused = await owner.call("PATCH", `${channel}/${replyId}`, { body: { body } });
    expect(refused.status).toBe(403);
  } finally {
    db.close();
  }
}

test("chat edits keep the original message and replace its references", async () => {
  const sessions = {} as Sessions;
  const server = await boot({ seed: (db) => seedChat(db, sessions) });
  const owner = api(server, sessions.owner);
  const sockets: Socket[] = [];
  try {
    const { rootId, secretId, replyId } = await postThread(owner);
    const path = `${channel}/${replyId}`;
    const body = "  @grantee @helper #5  ";
    const original = (await owner.json<MessageView[]>("GET", `${channel}?thread=${rootId}`))[0];
    if (!original) throw new Error("original chat reply missing");
    const outsider = api(server, sessions.outsider);
    const grantee = api(server, sessions.grantee);
    expect((await outsider.call("PATCH", `${privateChannel}/${secretId}`)).status).toBe(404);
    expect((await grantee.call("PATCH", path, { body: { body } })).status).toBe(403);
    expect(
      (await owner.call("PATCH", `${privateChannel}/${replyId}`, { body: { body } })).status,
    ).toBe(404);
    await checkInvalidEditBodies(owner, path, body, rootId);

    const ownerWs = await openWs(server, `org:${orgA}`, sessions.owner);
    sockets.push(ownerWs);
    const outsiderWs = await openWs(server, `org:${orgA}`, sessions.outsider);
    sockets.push(outsiderWs);
    const edited = await owner.json<MessageView>("PATCH", path, { body: { body } });
    expect(edited).toEqual({
      ...original,
      body,
      editedAt: expect.any(Number),
      mentions: ["grantee", "helper"],
      taskIds: ["task-one"],
      tasks: [{ number: 5, projectId: "project" }],
    });
    const rollback = await owner.call("PATCH", path, {
      body: { body: "rollback @grantee @helper #5" },
    });
    expect(rollback.status).toBeGreaterThanOrEqual(400);
    expect(await owner.json("GET", `${channel}?thread=${rootId}`)).toEqual([edited]);
    const privateEdit = await owner.json<MessageView>("PATCH", `${privateChannel}/${secretId}`, {
      body: { body: "private revision" },
    });
    expect(privateEdit.body).toBe("private revision");
    expect(privateEdit.mentions).toEqual([]);
    await until(() => ownerWs.frames.length >= 2 && outsiderWs.frames.length >= 1, "edit nudges");
    expect(ownerWs.frames).toEqual([
      { type: "chat", channelId: "project-chat", messageId: replyId, threadRootId: rootId },
      { type: "chat", channelId: "private-chat", messageId: secretId, threadRootId: null },
    ]);
    expect(outsiderWs.frames).toEqual([ownerWs.frames[0]]);
    checkMentionWake(server, secretId);

    await checkRemoteEditDenied(server, owner, replyId, body);
  } finally {
    for (const socket of sockets) socket.close();
    await server.stop();
  }
});
