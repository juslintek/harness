import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { api, headersFor } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot, lazyBoot } from "../kit/server";

const actors = [
  "owner",
  "viewer",
  "reader",
  "multi",
  "stranger",
  "admin",
  "expired",
  "revoked",
] as const;
type Actor = (typeof actors)[number];
const sessions = {} as Record<Actor, SeededSession>;
const lazy = lazyBoot({ seed: seedChat });
const isolatedServers: Booted[] = [];

function seedChat(db: Database): void {
  seedChatWithSessions(db, sessions);
}

function seedChatWithSessions(db: Database, actorSessions: Record<Actor, SeededSession>): void {
  db.exec("PRAGMA foreign_keys = ON");
  for (const actor of actors)
    actorSessions[actor] = seedSession(db, {
      admin: actor === "admin",
      stepUp: actor === "owner",
      expired: actor === "expired",
      revoked: actor === "revoked",
    });
  seedOrgs(db, actorSessions);
  seedChannels(db);
  seedMessages(db);
}

async function isolatedChat(): Promise<{ server: Booted; sessions: Record<Actor, SeededSession> }> {
  const actorSessions = {} as Record<Actor, SeededSession>;
  const server = await boot({ seed: (db) => seedChatWithSessions(db, actorSessions) });
  isolatedServers.push(server);
  return { server, sessions: actorSessions };
}

function seedOrgs(db: Database, actorSessions: Record<Actor, SeededSession>): void {
  db.query(
    "INSERT INTO orgs (id, slug, name, created_at) VALUES ('org_a', 'org-a', 'Org A', 1), ('org_b', 'org-b', 'Org B', 2)",
  ).run();
  db.query(
    "INSERT INTO teams (id, org_id, name, created_at) VALUES ('team_core', 'org_a', 'Core', 1), ('team_a', 'org_a', 'Research', 2)",
  ).run();
  db.query(
    "INSERT INTO teams (id, org_id, name, created_at) VALUES ('team_paging', 'org_a', 'Paging', 3)",
  ).run();
  const members = [
    ["m_owner", "org_a", "owner", "owner", "Owner"],
    ["m_viewer", "org_a", "viewer", "viewer", "Viewer"],
    ["m_reader", "org_b", "reader", "owner", "Reader"],
    ["m_multi_grant", "org_b", "multi", "multi", "Multi Grant"],
    ["m_multi_writer", "org_a", "multi", "multi", "Multi Writer"],
    ["m_deleted", "org_a", "stranger", "deleted", "Deleted"],
  ] as const;
  for (const [id, org, actor, handle, display] of members)
    db.query(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    ).run(
      id,
      org,
      actorSessions[actor].userId,
      handle,
      display,
      actor === "viewer" ? "viewer" : actor === "owner" ? "owner" : "member",
    );
  db.query(
    "INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project_a', 'org_a', 'A', 'Project A', 3), ('project_legacy', 'org_a', 'OLD', 'Legacy Project', 4), ('project_b_private', 'org_b', 'B', 'Private Project', 5)",
  ).run();
  db.query(
    "INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES ('grant_a', 'project_a', 'org_b', 'read', 'm_owner', 1)",
  ).run();
}

function seedChannels(db: Database): void {
  db.query(
    "INSERT INTO channels (id, org_id, kind, name, team_id, project_id, dm_key, created_at) VALUES ('ch_org', 'org_a', 'org', 'general', NULL, NULL, NULL, 3), ('ch_team', 'org_a', 'team', 'Research', 'team_a', NULL, NULL, 4), ('ch_project', 'org_a', 'project', 'Project A', NULL, 'project_a', NULL, 5), ('ch_group', 'org_a', 'group', 'Private', NULL, NULL, NULL, 6), ('ch_dm', 'org_a', 'dm', 'Direct', NULL, NULL, 'm_multi_writer:m_owner', 7)",
  ).run();
  db.query(
    "INSERT INTO channels (id, org_id, kind, name, team_id, created_at) VALUES ('ch_paging', 'org_a', 'team', 'Paging', 'team_paging', 8)",
  ).run();
  db.query(
    "INSERT INTO channel_members (channel_id, member_id, last_read_at) VALUES ('ch_group', 'm_owner', 100), ('ch_group', 'm_viewer', 100), ('ch_dm', 'm_owner', 100), ('ch_dm', 'm_multi_writer', 100), ('ch_project', 'm_reader', 100)",
  ).run();
}

function seedMessages(db: Database): void {
  db.query(
    "INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at) VALUES ('msg_001', 'ch_org', NULL, 'm_owner', 'own', 101), ('msg_002', 'ch_org', NULL, 'm_viewer', 'root', 102), ('msg_003', 'ch_org', 'msg_002', 'm_owner', 'reply', 102), ('msg_004', 'ch_org', NULL, NULL, 'system', 103), ('msg_deleted', 'ch_org', NULL, 'm_deleted', 'deleted author', 103), ('msg_005', 'ch_org', NULL, 'm_viewer', 'tie-a', 104), ('msg_006', 'ch_org', NULL, 'm_owner', 'tie-b', 104), ('msg_007', 'ch_org', NULL, 'm_viewer', 'tie-c', 104), ('msg_008', 'ch_org', NULL, 'm_owner', 'tie-d', 104)",
  ).run();
  db.query(
    "INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES ('task_visible', 'org_a', 'project_a', 4611686018427387904, 'Visible', '', 'todo', 1, 'm_owner', 1, 1), ('task_hidden', 'org_a', 'project_legacy', 5, 'Hidden', '', 'todo', 2, 'm_owner', 1, 1), ('task_org_b_private', 'org_b', 'project_b_private', 6, 'Private', '', 'todo', 3, 'm_reader', 1, 1)",
  ).run();
  db.query(
    "INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at) VALUES ('msg_project', 'ch_project', NULL, 'm_owner', 'tasks', 105)",
  ).run();
  db.query(
    "INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at) VALUES ('msg_dm', 'ch_dm', NULL, 'm_owner', 'private', 106)",
  ).run();
  db.query(
    "INSERT INTO message_tasks (message_id, task_id) VALUES ('msg_project', 'task_visible'), ('msg_project', 'task_hidden'), ('msg_project', 'task_org_b_private'), ('msg_project', 'task_gone')",
  ).run();
  const insertMessage = db.query(
    "INSERT INTO messages (id, channel_id, author_id, body, created_at) VALUES (?, 'ch_paging', 'm_owner', ?, ?)",
  );
  for (let index = 0; index < 205; index++)
    insertMessage.run(`page_${String(index).padStart(3, "0")}`, "page", 1000 + index);
  db.query(
    "INSERT INTO message_mentions (message_id, member_id) VALUES ('msg_002', 'm_owner')",
  ).run();
  db.query("DELETE FROM members WHERE id = 'm_deleted'").run();
}

afterAll(async () => {
  await lazy.stop();
  await Promise.all(isolatedServers.map((server) => server.stop()));
});

type Server = Awaited<ReturnType<typeof lazy.get>>;
type Api = ReturnType<typeof api>;

async function checkMessageRows(owner: Api): Promise<void> {
  const members = await owner.json<{ id: string; orgName?: string }[]>(
    "GET",
    "/api/channels/ch_team/members",
  );
  expect(members.map(({ id }) => id)).toEqual(["m_multi_writer", "m_owner", "m_viewer"]);
  expect(members.every((member) => !Object.hasOwn(member, "orgName"))).toBe(true);
  const projectMembers = await owner.json<{ id: string; handle: string; orgName?: string }[]>(
    "GET",
    "/api/channels/ch_project/members",
  );
  expect(
    projectMembers.filter(({ handle }) => handle === "owner").map(({ orgName }) => orgName),
  ).toEqual(["Org A", "Org B"]);
  const messages = await owner.json<
    {
      id: string;
      authorId: string | null;
      author: { handle: string } | null;
      threadRootId: string | null;
      replyCount: number;
      mentions: string[];
      tasks: unknown[];
      taskIds: string[];
    }[]
  >("GET", "/api/channels/ch_org/messages");
  expect(messages.map(({ id }) => id)).toEqual([
    "msg_001",
    "msg_002",
    "msg_004",
    "msg_deleted",
    "msg_005",
    "msg_006",
    "msg_007",
    "msg_008",
  ]);
  expect(messages.find(({ id }) => id === "msg_002")).toMatchObject({
    authorId: "m_viewer",
    author: { handle: "viewer" },
    replyCount: 1,
    mentions: ["m_owner"],
    taskIds: [],
    tasks: [],
  });
  expect(messages.find(({ id }) => id === "msg_deleted")).toMatchObject({
    authorId: null,
    author: null,
    body: "deleted author",
  });
}

async function checkTaskHydration(server: Server): Promise<void> {
  const projectMessage = await api(server, sessions.reader).json<
    {
      id: string;
      channelId: string;
      threadRootId: string | null;
      authorId: string | null;
      author: { handle: string; displayName: string; kind: string } | null;
      body: string;
      createdAt: number;
      editedAt: number | null;
      replyCount: number;
      mentions: string[];
      taskIds: string[];
      tasks: { number: number; projectId: string }[];
    }[]
  >("GET", "/api/channels/ch_project/messages");
  expect(projectMessage[0]).toEqual({
    id: "msg_project",
    channelId: "ch_project",
    threadRootId: null,
    authorId: "m_owner",
    author: { handle: "owner", displayName: "Owner", kind: "human" },
    body: "tasks",
    createdAt: 105,
    editedAt: null,
    replyCount: 0,
    mentions: [],
    taskIds: ["task_org_b_private", "task_visible"],
    tasks: [
      { number: 6, projectId: "project_b_private" },
      { number: Number(4611686018427387904n), projectId: "project_a" },
    ],
  });
  const multiSeatMessage = await api(server, sessions.multi).json<{ taskIds: string[] }[]>(
    "GET",
    "/api/channels/ch_project/messages",
  );
  expect(multiSeatMessage[0]?.taskIds).toEqual(["task_hidden", "task_visible"]);
}

async function checkThreads(owner: Api): Promise<void> {
  const thread = await owner.json<
    {
      id: string;
      channelId: string;
      threadRootId: string | null;
      authorId: string | null;
      author: { handle: string; displayName: string; kind: string } | null;
      body: string;
      createdAt: number;
      editedAt: number | null;
      replyCount: number;
      mentions: string[];
      taskIds: string[];
      tasks: { number: number; projectId: string }[];
    }[]
  >("GET", "/api/channels/ch_org/messages?thread=msg_002");
  expect(thread).toEqual([
    {
      id: "msg_003",
      channelId: "ch_org",
      threadRootId: "msg_002",
      authorId: "m_owner",
      author: { handle: "owner", displayName: "Owner", kind: "human" },
      body: "reply",
      createdAt: 102,
      editedAt: null,
      replyCount: 0,
      mentions: [],
      taskIds: [],
      tasks: [],
    },
  ]);
  expect(await owner.json("GET", "/api/channels/ch_org/messages?thread=missing-root")).toEqual([]);
}

async function checkTiedCursors(owner: Api): Promise<void> {
  const page = await owner.json<{ id: string }[]>("GET", "/api/channels/ch_org/messages?limit=2");
  expect(page.map(({ id }) => id)).toEqual(["msg_007", "msg_008"]);
  const older = await owner.json<{ id: string }[]>(
    "GET",
    "/api/channels/ch_org/messages?before=104:msg_007&limit=2",
  );
  expect(older.map(({ id }) => id)).toEqual(["msg_005", "msg_006"]);
  const timestampOnly = await owner.json<{ id: string }[]>(
    "GET",
    "/api/channels/ch_org/messages?before=104",
  );
  expect(timestampOnly.map(({ id }) => id)).toEqual([
    "msg_001",
    "msg_002",
    "msg_004",
    "msg_deleted",
  ]);
}

async function checkQueryValidation(owner: Api): Promise<void> {
  expect((await owner.call("GET", "/api/channels/ch_org/messages?unknown=x")).status).toBe(400);
  for (const limit of ["0", "201", "Infinity", "1.5"])
    expect((await owner.call("GET", `/api/channels/ch_org/messages?limit=${limit}`)).status).toBe(
      400,
    );
  for (const before of ["0", "01", "+1", "10000000000000000", "104:bad.id"])
    expect(
      (
        await owner.call(
          "GET",
          `/api/channels/ch_org/messages?before=${encodeURIComponent(before)}`,
        )
      ).status,
    ).toBe(400);
  expect((await owner.call("GET", "/api/channels/ch_org/messages?thread=")).status).toBe(400);
  expect(await owner.json("GET", "/api/channels/ch_org/messages?thread=msg_project")).toEqual([]);
}

async function checkPageBounds(owner: Api): Promise<void> {
  expect(
    (await owner.json<{ id: string }[]>("GET", "/api/channels/ch_org/messages?limit=%202%20"))
      .length,
  ).toBe(2);
  expect(
    (await owner.json<{ id: string }[]>("GET", "/api/channels/ch_org/messages?limit=0x2")).length,
  ).toBe(2);
  expect(
    (await owner.json<{ id: string }[]>("GET", "/api/channels/ch_org/messages?limit=1e2&limit=1"))
      .length,
  ).toBe(8);
  const defaultPage = await owner.json<{ id: string }[]>("GET", "/api/channels/ch_paging/messages");
  expect(defaultPage).toHaveLength(50);
  expect(defaultPage[0]?.id).toBe("page_155");
  const maximumPage = await owner.json<{ id: string }[]>(
    "GET",
    "/api/channels/ch_paging/messages?limit=200",
  );
  expect(maximumPage).toHaveLength(200);
  expect(maximumPage[0]?.id).toBe("page_005");
}

async function checkReadScopes(server: Server, owner: Api): Promise<void> {
  expect(
    (await api(server, sessions.stranger).call("GET", "/api/channels/ch_org/messages?unknown=x"))
      .status,
  ).toBe(404);
  expect((await owner.call("GET", "/api/channels/ch_group/messages")).status).toBe(200);
  expect(
    (await api(server, sessions.reader).call("GET", "/api/channels/ch_project/messages")).status,
  ).toBe(200);
  const memberChannels = await api(server, sessions.multi).json<{ id: string }[]>(
    "GET",
    "/api/orgs/org-a/channels",
  );
  expect(memberChannels.some(({ id }) => id === "ch_group")).toBe(false);
  const viewerChannels = await api(server, sessions.viewer).json<{ id: string }[]>(
    "GET",
    "/api/orgs/org-a/channels",
  );
  expect(viewerChannels.some(({ id }) => id === "ch_dm")).toBe(false);
  for (const channelId of ["ch_group", "ch_dm"]) {
    const outsider = channelId === "ch_group" ? sessions.multi : sessions.viewer;
    expect(
      (await api(server, outsider).call("GET", `/api/channels/${channelId}/members`)).status,
    ).toBe(404);
    expect(
      (await api(server, outsider).call("GET", `/api/channels/${channelId}/messages`)).status,
    ).toBe(404);
  }
  expect(
    (await owner.json<{ id: string }[]>("GET", "/api/channels/ch_dm/members")).map(({ id }) => id),
  ).toEqual(["m_multi_writer", "m_owner"]);
  expect(await owner.json<{ id: string }[]>("GET", "/api/channels/ch_dm/messages")).toMatchObject([
    { id: "msg_dm", body: "private" },
  ]);
}

test("chat reads provision existing scopes and list only current access", async () => {
  const server = await lazy.get();
  const owner = api(server, sessions.owner);
  const ownerChannels = await owner.json<
    { id: string; kind: string; name: string; unread: number }[]
  >("GET", "/api/orgs/org-a/channels");
  expect(
    ownerChannels
      .filter(({ id }) => ["ch_org", "ch_team", "ch_project", "ch_group", "ch_dm"].includes(id))
      .map(({ kind, name }) => [kind, name]),
  ).toEqual([
    ["org", "general"],
    ["team", "Research"],
    ["project", "Project A"],
    ["group", "Private"],
    ["dm", "Direct"],
  ]);
  expect(
    ownerChannels.find(({ kind, name }) => kind === "team" && name === "Core")?.id,
  ).toBeTruthy();
  expect(
    ownerChannels.find(({ kind, name }) => kind === "project" && name === "Legacy Project")?.id,
  ).toBeTruthy();
  expect(ownerChannels.find((channel) => channel.id === "ch_org")?.unread).toBe(5);
  const viewerChannels = await api(server, sessions.viewer).json<{ id: string }[]>(
    "GET",
    "/api/orgs/org-a/channels",
  );
  expect(viewerChannels.some((channel) => channel.id === "ch_team")).toBe(true);
  expect(viewerChannels.some((channel) => channel.id === "ch_group")).toBe(true);
  expect(
    (await api(server, sessions.multi).call("GET", "/api/channels/ch_group/messages")).status,
  ).toBe(404);
  expect(
    (await api(server, sessions.stranger).call("GET", "/api/channels/ch_dm/members")).status,
  ).toBe(404);
  expect(
    (await api(server, sessions.stranger).call("GET", "/api/orgs/org-a/channels")).status,
  ).toBe(404);
  expect((await api(server, sessions.admin).call("GET", "/api/orgs/org-a/channels")).status).toBe(
    404,
  );
  expect((await api(server, sessions.expired).call("GET", "/api/orgs/org-a/channels")).status).toBe(
    401,
  );
  expect((await api(server, sessions.revoked).call("GET", "/api/orgs/org-a/channels")).status).toBe(
    401,
  );
  expect((await api(server).call("GET", "/api/orgs/org-a/channels")).status).toBe(401);
});

test("chat channels appear immediately when orgs, teams, and projects are created", async () => {
  const server = await lazy.get();
  const owner = api(server, sessions.owner);
  const team = await owner.json<{ id: string }>("POST", "/api/orgs/org-a/teams", {
    body: { name: "Runtime Team" },
  });
  const project = await owner.json<{ id: string }>("POST", "/api/orgs/org-a/projects", {
    body: { key: "NOW", name: "Runtime Project" },
  });
  const createdOrg = await owner.json<{ slug: string }>("POST", "/api/orgs", {
    body: { name: "Runtime Org", slug: "runtime-org" },
  });
  const channels = await owner.json<
    { id: string; kind: string; name: string; teamId: string | null; projectId: string | null }[]
  >("GET", "/api/orgs/org-a/channels");
  expect(
    channels.some(
      ({ id, kind, name }) => id === team.id && kind === "team" && name === "Runtime Team",
    ),
  ).toBe(false);
  expect(
    channels.some(
      ({ kind, name, teamId }) => kind === "team" && name === "Runtime Team" && teamId === team.id,
    ),
  ).toBe(true);
  expect(
    channels.some(
      ({ kind, name, projectId }) =>
        kind === "project" && name === "Runtime Project" && projectId === project.id,
    ),
  ).toBe(true);
  const personal = await owner.json<{ kind: string; name: string }[]>(
    "GET",
    `/api/orgs/${createdOrg.slug}/channels`,
  );
  expect(personal.map(({ kind, name }) => `${kind}:${name}`)).toEqual(["org:general", "team:Core"]);
});

test("chat reads include scoped members and complete persisted message fields", async () => {
  const server = await lazy.get();
  const owner = api(server, sessions.owner);
  await checkMessageRows(owner);
  await checkTaskHydration(server);
  await checkThreads(owner);
});

test("chat reads scope before validating strict cursor queries and preserve tied pagination", async () => {
  const server = await lazy.get();
  const owner = api(server, sessions.owner);
  await checkTiedCursors(owner);
  await checkQueryValidation(owner);
  await checkPageBounds(owner);
  await checkReadScopes(server, owner);
});

async function checkMarkReadAuthorization(
  server: Server,
  actorSessions: Record<Actor, SeededSession>,
): Promise<void> {
  const viewer = api(server, actorSessions.viewer);
  expect((await api(server).call("POST", "/api/channels/ch_org/read", { body: {} })).status).toBe(
    401,
  );
  expect(
    (
      await viewer.call("POST", "/api/channels/ch_org/read", {
        headers: { origin: null },
      })
    ).status,
  ).toBe(403);
  expect(
    (await api(server, actorSessions.stranger).call("POST", "/api/channels/ch_org/read")).status,
  ).toBe(404);
  expect(
    (await api(server, actorSessions.viewer).call("POST", "/api/channels/missing/read")).status,
  ).toBe(404);
}

async function checkOrgMarkRead(
  server: Server,
  actorSessions: Record<Actor, SeededSession>,
): Promise<void> {
  const viewer = api(server, actorSessions.viewer);
  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    expect(
      (await viewer.json<{ id: string; unread: number }[]>("GET", "/api/orgs/org-a/channels")).find(
        ({ id }) => id === "ch_org",
      )?.unread,
    ).toBe(6);
    const raw = await fetch(`${server.base}/api/channels/ch_org/read`, {
      method: "POST",
      headers: headersFor(server, actorSessions.viewer, { "content-type": "application/json" }),
      body: "{",
    });
    expect(raw.status).toBe(200);
    expect(await raw.json()).toEqual({ ok: true });
    const viewerRead = db
      .query<{ last_read_at: number }, []>(
        "SELECT last_read_at FROM channel_members WHERE channel_id = 'ch_org' AND member_id = 'm_viewer'",
      )
      .get();
    expect(viewerRead?.last_read_at).toBeGreaterThan(104);
    expect(
      db
        .query<{ last_read_at: number }, []>(
          "SELECT last_read_at FROM channel_members WHERE channel_id = 'ch_org' AND member_id = 'm_owner'",
        )
        .get(),
    ).toBeNull();
    const viewerChannels = await viewer.json<{ id: string; unread: number }[]>(
      "GET",
      "/api/orgs/org-a/channels",
    );
    expect(viewerChannels.find(({ id }) => id === "ch_org")?.unread).toBe(0);
  } finally {
    db.close();
  }
}

async function checkProjectMarkRead(
  server: Server,
  actorSessions: Record<Actor, SeededSession>,
): Promise<void> {
  const readGrant = api(server, actorSessions.reader);
  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    expect(
      (
        await readGrant.json<{ id: string; unread: number }[]>("GET", "/api/orgs/org-b/channels")
      ).find(({ id }) => id === "ch_project")?.unread,
    ).toBe(1);
    expect(
      await readGrant.json("POST", "/api/channels/ch_project/read", {
        body: { memberId: "m_owner", extra: true },
      }),
    ).toEqual({ ok: true });
    expect(
      db
        .query<{ last_read_at: number }, []>(
          "SELECT last_read_at FROM channel_members WHERE channel_id = 'ch_project' AND member_id = 'm_reader'",
        )
        .get()?.last_read_at,
    ).toBeGreaterThan(105);
    expect(
      (
        await readGrant.json<{ id: string; unread: number }[]>("GET", "/api/orgs/org-b/channels")
      ).find(({ id }) => id === "ch_project")?.unread,
    ).toBe(0);
    expect(
      db
        .query<{ last_read_at: number }, []>(
          "SELECT last_read_at FROM channel_members WHERE channel_id = 'ch_project' AND member_id = 'm_owner'",
        )
        .get(),
    ).toBeNull();
  } finally {
    db.close();
  }
}

async function checkPrivateMarkRead(
  server: Server,
  actorSessions: Record<Actor, SeededSession>,
): Promise<void> {
  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    for (const [actor, channel, memberId] of [
      [actorSessions.multi, "ch_group", "m_multi_writer"],
      [actorSessions.viewer, "ch_dm", "m_viewer"],
    ] as const) {
      expect((await api(server, actor).call("POST", `/api/channels/${channel}/read`)).status).toBe(
        404,
      );
      expect(
        db
          .query<{ n: number }, [string, string]>(
            "SELECT COUNT(*) AS n FROM channel_members WHERE channel_id = ? AND member_id = ?",
          )
          .get(channel, memberId)?.n,
      ).toBe(0);
    }
  } finally {
    db.close();
  }
}

test("chat mark-read returns scope misses while SQLite has another writer", async () => {
  const { server, sessions: actorSessions } = await isolatedChat();
  const db = new Database(`${server.home}/harness.db`);
  let writerHeld = false;
  try {
    db.exec("PRAGMA busy_timeout = 10000");
    db.exec("BEGIN IMMEDIATE");
    writerHeld = true;
    const missing = await api(server, actorSessions.viewer).call(
      "POST",
      "/api/channels/missing/read",
    );
    expect(missing.status).toBe(404);
    const privateMiss = await api(server, actorSessions.multi).call(
      "POST",
      "/api/channels/ch_group/read",
    );
    expect(privateMiss.status).toBe(404);
  } finally {
    try {
      if (writerHeld) db.exec("ROLLBACK");
    } finally {
      db.close();
    }
  }
});

test("chat mark-read uses current read scope and marks only the acting member", async () => {
  const { server, sessions: actorSessions } = await isolatedChat();
  await checkMarkReadAuthorization(server, actorSessions);
  await checkOrgMarkRead(server, actorSessions);
  await checkProjectMarkRead(server, actorSessions);
  await checkPrivateMarkRead(server, actorSessions);
});

test("chat reads drop stale project membership after a real grant revocation", async () => {
  const { server, sessions: actorSessions } = await isolatedChat();
  const owner = api(server, actorSessions.owner);
  const db = new Database(`${server.home}/harness.db`, { readonly: true });
  try {
    const priorMarker = db
      .query<{ last_read_at: number }, []>(
        "SELECT last_read_at FROM channel_members WHERE channel_id = 'ch_project' AND member_id = 'm_reader'",
      )
      .get()?.last_read_at;
    const revoked = await owner.call("DELETE", "/api/projects/project_a/grants", {
      body: { orgId: "org_b" },
    });
    expect(revoked.status).toBe(200);
    const channels = await api(server, actorSessions.reader).json<{ id: string }[]>(
      "GET",
      "/api/orgs/org-b/channels",
    );
    expect(channels.some(({ id }) => id === "ch_project")).toBe(false);
    expect(
      (await api(server, actorSessions.reader).call("GET", "/api/channels/ch_project/messages"))
        .status,
    ).toBe(404);
    expect(
      (await api(server, actorSessions.reader).call("GET", "/api/channels/ch_project/members"))
        .status,
    ).toBe(404);
    expect(
      (await api(server, actorSessions.reader).call("POST", "/api/channels/ch_project/read"))
        .status,
    ).toBe(404);
    expect(
      db
        .query<{ last_read_at: number }, []>(
          "SELECT last_read_at FROM channel_members WHERE channel_id = 'ch_project' AND member_id = 'm_reader'",
        )
        .get()?.last_read_at,
    ).toBe(priorMarker);
  } finally {
    db.close();
  }
});
