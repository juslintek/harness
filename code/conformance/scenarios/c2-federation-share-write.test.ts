import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { join } from "node:path";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const shares = "/api/federation/shares";
const removeA = `${shares}/shared/peer-a`;
const audience = "0190a0b0-0000-7000-8000-000000000000";
const peerKeys = {
  "peer-a": generateKeyPairSync("ed25519"),
  "peer-b": generateKeyPairSync("ed25519"),
};
type Peer = keyof typeof peerKeys;
type Permission = "read" | "write";

function seedScope(db: Database) {
  db.run("INSERT INTO instance (id, created_at) VALUES (?, 1)", [audience]);
  for (const [id, { publicKey }] of Object.entries(peerKeys)) {
    db.run(
      "INSERT INTO peers (id, name, url, public_key, paired_at) VALUES (?, ?, 'http://127.0.0.1:1', ?, 1)",
      [id, id, publicKey.export({ format: "der", type: "spki" }).toString("base64")],
    );
  }
  db.run(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('grantee', 'grantee', 'Grantee', 1)
  `);
  const admin = seedSession(db, { stepUp: true });
  const withoutStepUp = seedSession(db);
  const grantee = seedSession(db, { stepUp: true });
  const insertSeat = db.query(`
    INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
    VALUES (?, ?, 'human', ?, ?, ?, ?, 1)
  `);
  insertSeat.run("home-admin", "home", admin.userId, "admin", "Admin", "admin");
  insertSeat.run("plain-admin", "home", withoutStepUp.userId, "plain", "Plain admin", "admin");
  insertSeat.run("grantee-admin", "grantee", grantee.userId, "admin", "Grantee admin", "admin");
  db.run(`
    INSERT INTO projects (id, org_id, key, name, created_at)
    VALUES ('shared', 'home', 'SHARED', 'Shared project', 1)
  `);
  db.run(`
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
    VALUES ('local-grant', 'shared', 'grantee', 'write', 'home-admin', 1)
  `);
  db.run(`
    INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
    VALUES ('original', 'home', 'shared', 1, 'Original task', 'todo', 1, 'home-admin', 1, 1)
  `);
  return { admin, withoutStepUp, grantee };
}

interface FeedPage {
  next: number;
  changes: { table: string; rowId: string; op: string; data: Record<string, unknown> | null }[];
}

function feed(client: Api, peer: Peer, since = 0): Promise<FeedPage> {
  const path = `/federation/changes?since=${since}`;
  const timestamp = String(Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const bodyHash = createHash("sha256").update("").digest("hex");
  const canonical = ["GET", path, timestamp, nonce, bodyHash, peer, audience].join("\n");
  const signature = sign(null, Buffer.from(canonical), peerKeys[peer].privateKey);
  return client.json("GET", path, {
    headers: {
      origin: null,
      "x-harness-instance": peer,
      "x-harness-timestamp": timestamp,
      "x-harness-nonce": nonce,
      "x-harness-signature": signature.toString("base64url"),
    },
  });
}

async function expectJson(response: Response, status: number, body: unknown) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual(body);
}

function share(client: Api, peerId: Peer, permission: Permission) {
  return client.call("POST", shares, { body: { projectId: "shared", peerId, permission } });
}

function shareView(peerId: Peer, permission: Permission) {
  return {
    projectId: "shared",
    projectName: "Shared project",
    peerId,
    peerName: peerId,
    permission,
  };
}

function expectOriginalTask(page: FeedPage, title: string) {
  expect(page.changes).toContainEqual(
    expect.objectContaining({
      projectId: "shared",
      table: "tasks",
      rowId: "original",
      op: "put",
      origin: audience,
      data: expect.objectContaining({ id: "original", title }),
    }),
  );
}

function remoteGrant(page: FeedPage, permission: Permission) {
  const grants = page.changes.filter(
    (row) => row.table === "grants" && row.rowId !== "local-grant",
  );
  expect(grants).toEqual([
    expect.objectContaining({
      op: "put",
      rowId: expect.any(String),
      data: expect.objectContaining({ org_id: expect.any(String), permission }),
    }),
  ]);
  return { id: grants[0]?.rowId, orgId: grants[0]?.data?.org_id };
}

async function expectWriteGuards(
  method: "POST" | "DELETE",
  clients: { anonymous: Api; admin: Api; withoutStepUp: Api; grantee: Api },
) {
  const path = method === "POST" ? shares : removeA;
  const opts =
    method === "POST"
      ? { body: { projectId: "shared", peerId: "peer-a", permission: "read" } }
      : {};
  await expectJson(await clients.anonymous.call(method, path, opts), 401, {
    error: "unauthorized",
  });
  await expectJson(await clients.withoutStepUp.call(method, path, opts), 403, {
    error: "step_up_required",
  });
  await expectJson(await clients.grantee.call(method, path, opts), 403, { error: "forbidden" });
  await expectJson(
    await clients.admin.call(method, path, {
      ...opts,
      headers: { origin: "https://wrong.example.test" },
    }),
    403,
    { error: "forbidden origin" },
  );
}

test("C2-federation-share-write [phase:2] [slice:federation] shares and unshares with the owning org's admin", async () => {
  let sessions!: ReturnType<typeof seedScope>;
  const server = await boot({
    seed: (db) => {
      sessions = seedScope(db);
    },
  });
  const admin = api(server, sessions.admin);
  const peer = api(server);
  const clients = {
    anonymous: peer,
    admin,
    withoutStepUp: api(server, sessions.withoutStepUp),
    grantee: api(server, sessions.grantee),
  };
  try {
    expect(await feed(peer, "peer-a")).toEqual({ changes: [], next: 0 });
    await expectWriteGuards("POST", clients);
    expect(await admin.json("GET", shares)).toEqual([]);

    await expectJson(await share(admin, "peer-a", "read"), 201, { ok: true });
    await expectJson(await share(admin, "peer-a", "write"), 201, { ok: true });
    const first = await feed(peer, "peer-a");
    expectOriginalTask(first, "Original task");
    const grant = remoteGrant(first, "write");
    expect(await feed(peer, "peer-b")).toEqual({ changes: [], next: 0 });

    await expectJson(await share(admin, "peer-a", "read"), 201, { ok: true });
    expect(remoteGrant(await feed(peer, "peer-a", first.next), "read")).toEqual(grant);
    await expectJson(await share(admin, "peer-b", "read"), 201, { ok: true });
    const before = await feed(peer, "peer-b");
    expectOriginalTask(before, "Original task");

    await expectWriteGuards("DELETE", clients);
    expect(await admin.json("GET", shares)).toEqual([
      shareView("peer-a", "read"),
      shareView("peer-b", "read"),
    ]);
    await expectJson(await admin.call("DELETE", removeA), 200, { ok: true });
    await expectJson(await admin.call("DELETE", removeA), 404, { error: "not_found" });
    expect(await admin.json("GET", shares)).toEqual([shareView("peer-b", "read")]);

    using db = new Database(join(server.home, "harness.db"));
    db.run("UPDATE tasks SET title = 'Updated task', updated_at = 2 WHERE id = 'original'");
    expect(await feed(peer, "peer-a")).toEqual({ changes: [], next: 0 });
    const remaining = await feed(peer, "peer-b", before.next);
    expectOriginalTask(remaining, "Updated task");
    expect(remaining.next).toBeGreaterThan(before.next);
  } finally {
    await server.stop();
  }
});

function seedHeldWork(db: Database) {
  db.run(`
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, paused, created_at)
    SELECT 'peer-agent', id, 'agent', 'fixture', 'agent', 'Test agent', 'member', 1, 1
    FROM orgs WHERE slug = 'peer-peer-a' AND home_instance = 'peer-a'
  `);
  db.run(`
    INSERT INTO projects (id, org_id, key, name, created_at)
    SELECT 'other', org_id, 'OTHER', 'Other project', 1 FROM members WHERE id = 'peer-agent'
  `);
  db.run(`
    UPDATE tasks SET status = 'in_progress', holder_id = 'peer-agent', checked_out_at = 9
    WHERE id = 'original'
  `);
  db.run(`
    INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, holder_id, checked_out_at, created_by, created_at, updated_at)
    VALUES ('home-task', 'home', 'shared', 2, 'Home task', 'in_progress', 2, 'home-admin', 8, 'home-admin', 1, 1),
           ('other-task', (SELECT org_id FROM projects WHERE id = 'other'), 'other', 1, 'Other task', 'in_progress', 3, 'peer-agent', 7, 'peer-agent', 1, 1)
  `);
  db.run(`
    INSERT INTO runs (id, task_id, agent_id, repo, prompt, state, created_at, project_id, member_id)
    SELECT 'run-' || id, id, 'fixture', '.', 'Fixture', 'running', 1, project_id, holder_id
    FROM tasks WHERE holder_id IS NOT NULL
  `);
  db.run(`
    INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id)
    SELECT r.id, r.id, '["board"]', 1, r.member_id, m.org_id
    FROM runs r JOIN members m ON m.id = r.member_id
  `);
}

const heldWork = [
  { id: "home-task", status: "in_progress", holder_id: "home-admin", checked_out_at: 8 },
  { id: "original", status: "in_progress", holder_id: "peer-agent", checked_out_at: 9 },
  { id: "other-task", status: "in_progress", holder_id: "peer-agent", checked_out_at: 7 },
];

const unfinishedRuns = [
  { id: "run-home-task", state: "running", ended_at: null },
  { id: "run-original", state: "running", ended_at: null },
  { id: "run-other-task", state: "running", ended_at: null },
];

function tokenRows(db: Database) {
  return db.query("SELECT run_id, revoked_at FROM run_tokens ORDER BY run_id").all();
}

function expectHeldWork(db: Database, released: boolean) {
  const [home, original, other] = heldWork;
  const tasks = db.query("SELECT id, status, holder_id, checked_out_at FROM tasks ORDER BY id");
  expect(tasks.all()).toEqual([
    home,
    released ? { ...original, holder_id: null, checked_out_at: null } : original,
    other,
  ]);
  expect(db.query("SELECT id, state, ended_at FROM runs ORDER BY id").all()).toEqual(
    unfinishedRuns,
  );
}

test("C2-federation-share-write [phase:2] [slice:federation] releases only the downgraded grant's work", async () => {
  let sessions!: ReturnType<typeof seedScope>;
  const server = await boot({
    seed: (db) => {
      sessions = seedScope(db);
    },
  });
  const admin = api(server, sessions.admin);
  try {
    await expectJson(await share(admin, "peer-a", "write"), 201, { ok: true });
    using db = new Database(join(server.home, "harness.db"));
    seedHeldWork(db);
    expectHeldWork(db, false);
    const activeTokens = unfinishedRuns.map(({ id }) => ({ run_id: id, revoked_at: null }));
    expect(tokenRows(db)).toEqual(activeTokens);
    remoteGrant(await feed(api(server), "peer-a"), "write");

    db.run(`
      CREATE TRIGGER reject_fixture_release BEFORE UPDATE OF holder_id ON tasks
      WHEN OLD.id = 'original' AND NEW.holder_id IS NULL
      BEGIN SELECT RAISE(ABORT, 'fixture release failure'); END
    `);
    const failed = await share(admin, "peer-a", "read");
    expect(failed.status).toBe(500);
    await failed.text();
    expect(await admin.json("GET", shares)).toEqual([shareView("peer-a", "write")]);
    expectHeldWork(db, false);
    expect(tokenRows(db)).toEqual(activeTokens);
    db.run("DROP TRIGGER reject_fixture_release");

    const downgraded = await share(admin, "peer-a", "read");
    expect(downgraded.status, server.stderr()).toBe(201);
    expect(await downgraded.json()).toEqual({ ok: true });
    expect(await admin.json("GET", shares)).toEqual([shareView("peer-a", "read")]);
    expectHeldWork(db, true);
    expect(tokenRows(db)).toEqual(activeTokens.filter(({ run_id }) => run_id !== "run-original"));
  } finally {
    await server.stop();
  }
});
