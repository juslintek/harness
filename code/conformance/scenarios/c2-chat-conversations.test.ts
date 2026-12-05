import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

type Actor = "owner" | "viewer" | "peer" | "nonparticipant" | "stranger" | "root";
type Sessions = Record<Actor, SeededSession>;
type Api = ReturnType<typeof api>;
const servers: Booted[] = [];

function seed(db: Database, sessions: Sessions): void {
  db.exec("PRAGMA foreign_keys = ON");
  db.exec("CREATE UNIQUE INDEX fixture_group_name ON channels (org_id, name) WHERE kind = 'group'");
  db.exec(
    "CREATE TRIGGER fixture_fail_second_group_member BEFORE INSERT ON channel_members WHEN NEW.member_id = 'm_peer' AND (SELECT name FROM channels WHERE id = NEW.channel_id) = 'Rollback' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END",
  );
  sessions.owner = seedSession(db);
  sessions.viewer = seedSession(db);
  sessions.peer = seedSession(db);
  sessions.nonparticipant = seedSession(db);
  sessions.stranger = seedSession(db);
  sessions.root = seedSession(db, { admin: true });
  db.query(
    "INSERT INTO orgs (id, slug, name, created_at) VALUES ('org_a', 'org-a', 'Org A', 1), ('org_b', 'org-b', 'Org B', 2)",
  ).run();
  for (const [id, orgId, actor, handle, role] of [
    ["m_owner", "org_a", "owner", "owner", "owner"],
    ["m_viewer", "org_a", "viewer", "viewer", "viewer"],
    ["m_peer", "org_a", "peer", "peer", "member"],
    ["m_nonparticipant", "org_a", "nonparticipant", "nonparticipant", "member"],
    ["m_stranger", "org_b", "stranger", "stranger", "member"],
  ] as const)
    db.query(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    ).run(id, orgId, sessions[actor].userId, handle, handle, role);
}

async function isolated(): Promise<{ server: Booted; sessions: Sessions }> {
  const sessions = {} as Sessions;
  const server = await boot({ seed: (db) => seed(db, sessions) });
  servers.push(server);
  return { server, sessions };
}

afterAll(async () => Promise.all(servers.map((server) => server.stop())));

async function checkDmValidation(owner: Api, endpoint: string): Promise<void> {
  for (const body of [{ memberId: "m_owner" }, { memberId: "missing" }]) {
    const response = await owner.call("POST", endpoint, { body });
    expect([response.status, await response.json()]).toEqual([
      400,
      { error: "invalid", message: "dm needs two members" },
    ]);
  }
  for (const body of [
    { memberId: "" },
    { memberId: "x".repeat(65) },
    { memberId: "m_peer", extra: true },
  ]) {
    const response = await owner.call("POST", endpoint, { body });
    expect([response.status, await response.json()]).toEqual([400, { error: "invalid body" }]);
  }
  const crossOrg = await owner.call("POST", endpoint, { body: { memberId: "m_stranger" } });
  expect([crossOrg.status, await crossOrg.json()]).toEqual([
    400,
    { error: "invalid", message: "members in different orgs" },
  ]);
}

test("chat conversations create private groups with complete membership and responses", async () => {
  const { server, sessions } = await isolated();
  const owner = api(server, sessions.owner);
  const emptyResponse = await owner.call("POST", "/api/orgs/org-a/groups", {
    body: { name: "Empty", memberIds: [] },
  });
  expect(emptyResponse.status).toBe(201);
  const empty = (await emptyResponse.json()) as {
    id: string;
    orgId: string;
    kind: string;
    name: string;
    teamId: string | null;
    projectId: string | null;
    createdAt: number;
    unread: number;
  };
  expect(empty).toMatchObject({
    orgId: "org_a",
    kind: "group",
    name: "Empty",
    teamId: null,
    projectId: null,
    unread: 0,
  });
  expect(empty.id).toBeTruthy();
  expect(typeof empty.createdAt).toBe("number");

  const group = await owner.json<{ id: string; name: string }>("POST", "/api/orgs/org-a/groups", {
    body: { name: "  🧭 Planning  ", memberIds: ["m_viewer", "m_peer", "m_viewer"] },
  });
  expect(group.name).toBe("🧭 Planning");
  const members = await owner.json<{ id: string }[]>("GET", `/api/channels/${group.id}/members`);
  expect(members.map(({ id }) => id).sort()).toEqual(["m_owner", "m_peer", "m_viewer"]);
  const viewer = api(server, sessions.viewer);
  expect((await viewer.call("GET", `/api/channels/${group.id}/messages`)).status).toBe(200);
  expect(
    (await viewer.json<{ id: string }[]>("GET", "/api/orgs/org-a/channels")).some(
      ({ id }) => id === group.id,
    ),
  ).toBe(true);
  const nonparticipant = api(server, sessions.nonparticipant);
  expect(
    (await nonparticipant.json<{ id: string }[]>("GET", "/api/orgs/org-a/channels")).some(
      ({ id }) => id === group.id,
    ),
  ).toBe(false);
  for (const id of [empty.id, group.id]) {
    expect((await nonparticipant.call("GET", `/api/channels/${id}/members`)).status).toBe(404);
    expect((await nonparticipant.call("GET", `/api/channels/${id}/messages`)).status).toBe(404);
  }
});

async function checkGroupScope(
  server: Booted,
  sessions: Sessions,
  owner: Api,
  endpoint: string,
): Promise<void> {
  const invalid = { name: "valid", memberIds: [], unknown: true };
  const missingOrg = await owner.call("POST", "/api/orgs/missing/groups", { body: invalid });
  expect([missingOrg.status, await missingOrg.json()]).toEqual([404, { error: "not_found" }]);
  const bareAdmin = api(server, sessions.root);
  const adminMissing = await bareAdmin.call("POST", endpoint, { body: invalid });
  expect([adminMissing.status, await adminMissing.json()]).toEqual([404, { error: "not_found" }]);
  const viewer = api(server, sessions.viewer);
  const viewerDenied = await viewer.call("POST", endpoint, { body: invalid });
  expect([viewerDenied.status, await viewerDenied.json()]).toEqual([403, { error: "forbidden" }]);
  expect(
    (
      await owner.call("POST", endpoint, {
        body: { name: "x", memberIds: [] },
        headers: { origin: null },
      })
    ).status,
  ).toBe(403);
  expect(
    (await api(server).call("POST", endpoint, { body: { name: "x", memberIds: [] } })).status,
  ).toBe(401);
  expect(
    (
      await owner.call("POST", endpoint, {
        body: { name: "x", memberIds: [] },
        headers: { origin: "http://evil.test" },
      })
    ).status,
  ).toBe(403);
}

async function checkGroupBodies(owner: Api, endpoint: string): Promise<void> {
  const invalidBodies: unknown[] = [
    { name: "valid", memberIds: [], extra: true },
    { name: "", memberIds: [] },
    { name: "   ", memberIds: [] },
    { name: "x", memberIds: "m_peer" },
    { name: "x", memberIds: [""] },
    { name: "x", memberIds: ["x".repeat(65)] },
    { name: "x", memberIds: Array.from({ length: 201 }, () => "m_peer") },
    { name: `${"a".repeat(80)}😀`, memberIds: [] },
  ];
  for (const body of invalidBodies) {
    const response = await owner.call("POST", endpoint, { body });
    expect([response.status, await response.json()]).toEqual([400, { error: "invalid body" }]);
  }
  const crossOrg = await owner.call("POST", endpoint, {
    body: { name: "No partial", memberIds: ["m_peer", "m_stranger"] },
  });
  expect([crossOrg.status, await crossOrg.json()]).toEqual([
    400,
    { error: "invalid", message: "member not in org" },
  ]);
  expect(
    (await owner.json<{ name: string }[]>("GET", "/api/orgs/org-a/channels")).some(
      ({ name }) => name === "No partial",
    ),
  ).toBe(false);
  const longUnits = await owner.call("POST", endpoint, {
    body: { name: `${"x".repeat(79)}😀`, memberIds: [] },
  });
  expect([longUnits.status, await longUnits.json()]).toEqual([
    400,
    { error: "invalid", message: "bad group name" },
  ]);
}

async function checkGroupFailures(server: Booted, owner: Api, endpoint: string): Promise<void> {
  const rollback = await owner.call("POST", endpoint, {
    body: { name: "Rollback", memberIds: ["m_peer"] },
  });
  expect([rollback.status, await rollback.json()]).toEqual([400, { error: "invalid" }]);
  expect(
    (await owner.json<{ name: string }[]>("GET", "/api/orgs/org-a/channels")).some(
      ({ name }) => name === "Rollback",
    ),
  ).toBe(false);
  await owner.call("POST", endpoint, { body: { name: "Unique", memberIds: [] } });
  const duplicate = await owner.call("POST", endpoint, { body: { name: "Unique", memberIds: [] } });
  expect([duplicate.status, await duplicate.json()]).toEqual([409, { error: "conflict" }]);

  const existingDm = await owner.call("POST", "/api/orgs/org-a/dms", {
    body: { memberId: "m_peer" },
  });
  expect(existingDm.status).toBe(200);
  const writer = new Database(`${server.home}/harness.db`);
  try {
    writer.exec("BEGIN IMMEDIATE");
    const reopened = await owner.call("POST", "/api/orgs/org-a/dms", {
      body: { memberId: "m_peer" },
    });
    expect([reopened.status, await reopened.json()]).toEqual([200, await existingDm.json()]);
    const invalidGroup = await owner.call("POST", endpoint, {
      body: { name: "Invalid member", memberIds: ["missing"] },
    });
    expect([invalidGroup.status, await invalidGroup.json()]).toEqual([
      400,
      { error: "invalid", message: "member not in org" },
    ]);
  } finally {
    writer.exec("ROLLBACK");
    writer.close();
  }
}

test("chat conversation scope and group validation match route order and atomic writes", async () => {
  const { server, sessions } = await isolated();
  const owner = api(server, sessions.owner);
  const endpoint = "/api/orgs/org-a/groups";
  await checkGroupScope(server, sessions, owner, endpoint);
  await checkGroupBodies(owner, endpoint);
  await checkGroupFailures(server, owner, endpoint);
});

test("chat direct messages are same-org, idempotent and preserve their first name", async () => {
  const { server, sessions } = await isolated();
  const owner = api(server, sessions.owner);
  const endpoint = "/api/orgs/org-a/dms";
  await checkDmValidation(owner, endpoint);
  expect(
    (await owner.json<{ kind: string }[]>("GET", "/api/orgs/org-a/channels")).some(
      ({ kind }) => kind === "dm",
    ),
  ).toBe(false);
  const firstResponse = await owner.call("POST", endpoint, { body: { memberId: "m_peer" } });
  expect(firstResponse.status).toBe(200);
  const first = (await firstResponse.json()) as {
    id: string;
    kind: string;
    orgId: string;
    name: string;
    teamId: string | null;
    projectId: string | null;
    createdAt: number;
    unread: number;
  };
  const reverseResponse = await api(server, sessions.peer).call("POST", endpoint, {
    body: { memberId: "m_owner" },
  });
  expect(reverseResponse.status).toBe(200);
  const reverse = (await reverseResponse.json()) as typeof first;
  expect(first).toMatchObject({
    kind: "dm",
    orgId: "org_a",
    name: "owner, peer",
    teamId: null,
    projectId: null,
    unread: 0,
  });
  expect(typeof first.createdAt).toBe("number");
  expect(reverse).toEqual(first);
  const otherPair = await owner.json<{ id: string; name: string }>("POST", endpoint, {
    body: { memberId: "m_viewer" },
  });
  expect(otherPair.id).not.toBe(first.id);
  expect(otherPair.name).toBe("owner, viewer");
  expect(
    (await owner.json<{ id: string }[]>("GET", `/api/channels/${first.id}/members`))
      .map(({ id }) => id)
      .sort(),
  ).toEqual(["m_owner", "m_peer"]);
  expect(
    (
      await api(server, sessions.stranger).json<{ id: string }[]>("GET", "/api/orgs/org-b/channels")
    ).some(({ id }) => id === first.id),
  ).toBe(false);
});
