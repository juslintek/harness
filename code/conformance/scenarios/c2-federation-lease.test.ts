import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { join } from "node:path";
import { type Api, api, until } from "../kit/client";
import { boot } from "../kit/server";

const audience = "0190a0b0-0000-7000-8000-000000000000";
const lease = "/federation/lease";
const release = "/federation/lease/release";
const maxTtl = 600_000;
const peerKeys = {
  "peer-a": generateKeyPairSync("ed25519"),
  "peer-b": generateKeyPairSync("ed25519"),
};
type Peer = keyof typeof peerKeys;

interface LeaseBody {
  taskId: string;
  memberId: string;
  ttlMs?: number;
  renew?: boolean;
}

function request(client: Api, path: string, peer: Peer, body: LeaseBody) {
  const timestamp = String(Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const bodyHash = createHash("sha256").update(JSON.stringify(body)).digest("hex");
  const canonical = ["POST", path, timestamp, nonce, bodyHash, peer, audience].join("\n");
  return client.call("POST", path, {
    body,
    headers: {
      origin: null,
      "x-harness-instance": peer,
      "x-harness-timestamp": timestamp,
      "x-harness-nonce": nonce,
      "x-harness-signature": sign(null, Buffer.from(canonical), peerKeys[peer].privateKey).toString(
        "base64url",
      ),
    },
  });
}

function seedScope(db: Database): void {
  db.run("INSERT INTO instance (id, created_at) VALUES (?, 1)", [audience]);
  for (const [id, { publicKey }] of Object.entries(peerKeys)) {
    db.run(
      "INSERT INTO peers (id, name, url, public_key, paired_at) VALUES (?, ?, 'http://127.0.0.1:1', ?, 1)",
      [id, id, publicKey.export({ format: "der", type: "spki" }).toString("base64")],
    );
  }
  db.run(`
    INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES
      ('home', 'home', 'Home', 1, NULL),
      ('org-a', 'peer-peer-a', 'Peer A', 1, 'peer-a'),
      ('org-b', 'peer-peer-b', 'Peer B', 1, 'peer-b');
    INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES
      ('owner', 'home', 'human', 'owner-user', 'owner', 'Owner', 'owner', 1),
      ('worker-a', 'org-a', 'human', 'a-user', 'worker-a', 'Worker A', 'member', 1),
      ('viewer-a', 'org-a', 'human', 'a-viewer', 'viewer-a', 'Viewer A', 'viewer', 1),
      ('worker-b', 'org-b', 'human', 'b-user', 'worker-b', 'Worker B', 'member', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('shared', 'home', 'SHARED', 'Shared project', 1),
      ('read', 'home', 'READ', 'Read-only project', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('write-a', 'shared', 'org-a', 'write', 'owner', 1),
      ('write-b', 'shared', 'org-b', 'write', 'owner', 1),
      ('read-a', 'read', 'org-a', 'read', 'owner', 1);
    INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
    VALUES
      ('shared-task', 'home', 'shared', 1, 'Shared task', 'todo', 1, 'owner', 1, 1),
      ('reassigned-task', 'home', 'shared', 2, 'Reassigned task', 'todo', 2, 'owner', 1, 1),
      ('read-task', 'home', 'read', 3, 'Read-only task', 'todo', 1, 'owner', 1, 1);
  `);
}

function taskState(db: Database, taskId: string) {
  return db
    .query("SELECT holder_id, status, checked_out_at, updated_at FROM tasks WHERE id = ?")
    .get(taskId);
}

function leaseRows(db: Database) {
  return db
    .query("SELECT task_id, holder_instance, holder_member, expires_at FROM fed_leases")
    .all();
}

async function expectResponse(response: Response, status: number, body: unknown) {
  const actual = await response.text();
  expect(response.status, actual).toBe(status);
  expect(JSON.parse(actual)).toEqual(body);
}

const sharedTask = { taskId: "shared-task", memberId: "worker-a" };
const forbidden = { ok: false, reason: "forbidden" };
const notFound = { ok: false, reason: "not_found" };

test("C2-federation-lease [phase:2] [slice:federation] requires peer authentication, write grant and a member with write access", async () => {
  const server = await boot({ seed: seedScope });
  try {
    using db = new Database(join(server.home, "harness.db"));
    const client = api(server);
    const before = [taskState(db, "shared-task"), taskState(db, "read-task")];
    const unsigned = { headers: { origin: null } };
    await expectResponse(
      await client.call("POST", lease, { ...unsigned, body: { ...sharedTask, ttlMs: 1_000 } }),
      401,
      { error: "unauthorized" },
    );
    await expectResponse(
      await client.call("POST", release, { ...unsigned, body: sharedTask }),
      401,
      { error: "unauthorized" },
    );

    const denials: { peer: Peer; taskId: string; memberId: string }[] = [
      { peer: "peer-a", taskId: "read-task", memberId: "worker-a" },
      { peer: "peer-b", taskId: "read-task", memberId: "worker-b" },
      { peer: "peer-a", taskId: "shared-task", memberId: "viewer-a" },
      { peer: "peer-a", taskId: "shared-task", memberId: "missing-member" },
      { peer: "peer-a", taskId: "shared-task", memberId: "worker-b" },
    ];
    for (const { peer, ...body } of denials) {
      await expectResponse(
        await request(client, lease, peer, { ...body, ttlMs: 1_000 }),
        403,
        forbidden,
      );
      await expectResponse(await request(client, release, peer, body), 403, forbidden);
    }
    expect([taskState(db, "shared-task"), taskState(db, "read-task")]).toEqual(before);
    expect(leaseRows(db)).toEqual([]);
  } finally {
    await server.stop();
  }
});

async function raceForSharedTask(client: Api, db: Database) {
  const candidates = [
    { peer: "peer-a", body: sharedTask },
    { peer: "peer-b", body: { ...sharedTask, memberId: "worker-b" } },
  ] as const;
  const results = await Promise.all(
    candidates.map(async ({ peer, body }) => ({
      peer,
      body,
      response: await request(client, lease, peer, { ...body, ttlMs: 60_000 }),
    })),
  );
  const successes = results.filter(({ response }) => response.status === 200);
  expect(successes).toHaveLength(1);
  const [winner] = successes;
  const loser = results.find(({ peer }) => peer !== winner?.peer);
  if (!winner || !loser) throw new Error("Missing lease contenders");
  const { expiresAt } = (await winner.response.json()) as { expiresAt: number };
  const held = { ok: false, reason: "held", holderId: winner.body.memberId };
  await expectResponse(loser.response, 409, held);

  const claimed = taskState(db, sharedTask.taskId);
  expect(claimed).toMatchObject({
    holder_id: winner.body.memberId,
    status: "in_progress",
    checked_out_at: expect.any(Number),
  });
  const row = {
    task_id: sharedTask.taskId,
    holder_instance: winner.peer,
    holder_member: winner.body.memberId,
    expires_at: expiresAt,
  };
  expect(leaseRows(db)).toEqual([row]);
  return { winner, loser, held, claimed, row };
}

test("C2-federation-lease [phase:2] [slice:federation] grants one checkout, renews only its holder and caps TTL", async () => {
  const server = await boot({ seed: seedScope });
  try {
    using db = new Database(join(server.home, "harness.db"));
    const client = api(server);
    const open = taskState(db, sharedTask.taskId);
    await expectResponse(
      await request(client, lease, "peer-a", { ...sharedTask, ttlMs: 60_000, renew: true }),
      404,
      notFound,
    );
    expect(taskState(db, sharedTask.taskId)).toEqual(open);
    expect(leaseRows(db)).toEqual([]);

    const { winner, loser, held, claimed, row } = await raceForSharedTask(client, db);
    await expectResponse(
      await request(client, lease, loser.peer, { ...loser.body, ttlMs: maxTtl, renew: true }),
      404,
      notFound,
    );
    await expectResponse(await request(client, release, loser.peer, loser.body), 409, held);
    expect(taskState(db, sharedTask.taskId)).toEqual(claimed);
    expect(leaseRows(db)).toEqual([row]);

    const beforeRenew = Date.now();
    const renewal = await request(client, lease, winner.peer, {
      ...winner.body,
      ttlMs: maxTtl * 10,
      renew: true,
    });
    expect(renewal.status).toBe(200);
    const renewed = (await renewal.json()) as { expiresAt: number };
    expect(renewed.expiresAt).toBeGreaterThan(row.expires_at);
    expect(renewed.expiresAt).toBeGreaterThanOrEqual(beforeRenew + maxTtl);
    expect(renewed.expiresAt).toBeLessThanOrEqual(Date.now() + maxTtl);
    expect(taskState(db, sharedTask.taskId)).toEqual(claimed);
    expect(leaseRows(db)).toEqual([{ ...row, expires_at: renewed.expiresAt }]);

    await expectResponse(await request(client, release, winner.peer, winner.body), 200, {
      ok: true,
    });
    expect(taskState(db, sharedTask.taskId)).toMatchObject({
      holder_id: null,
      status: "in_progress",
      checked_out_at: null,
    });
    expect(leaseRows(db)).toEqual([]);
  } finally {
    await server.stop();
  }
});

test("C2-federation-lease [phase:2] [slice:federation] expires stale leases and preserves a task reassigned at home", async () => {
  const server = await boot({ seed: seedScope });
  try {
    using db = new Database(join(server.home, "harness.db"));
    const client = api(server);
    for (const taskId of [sharedTask.taskId, "reassigned-task"]) {
      const response = await request(client, lease, "peer-a", {
        ...sharedTask,
        taskId,
        ttlMs: 60_000,
      });
      expect(response.status).toBe(200);
      await response.json();
    }

    db.transaction(() => {
      db.run("UPDATE tasks SET holder_id = 'owner' WHERE id = 'reassigned-task'");
      db.run("UPDATE fed_leases SET expires_at = 1");
    })();
    const reassigned = taskState(db, "reassigned-task");
    expect(reassigned).toMatchObject({ holder_id: "owner", status: "in_progress" });

    for (const taskId of [sharedTask.taskId, "reassigned-task"]) {
      await expectResponse(
        await request(client, lease, "peer-a", {
          ...sharedTask,
          taskId,
          ttlMs: 60_000,
          renew: true,
        }),
        404,
        notFound,
      );
    }
    expect(taskState(db, sharedTask.taskId)).toMatchObject({
      holder_id: null,
      status: "in_progress",
      checked_out_at: null,
    });
    expect(taskState(db, "reassigned-task")).toEqual(reassigned);
    expect(leaseRows(db)).toEqual([]);
  } finally {
    await server.stop();
  }
});

test("C2-federation-lease [phase:2] [slice:federation] rolls back a checkout or release if the lease write fails", async () => {
  const server = await boot({ seed: seedScope });
  try {
    using db = new Database(join(server.home, "harness.db"));
    const client = api(server);
    const claim = { ...sharedTask, ttlMs: 60_000 };
    const open = taskState(db, sharedTask.taskId);
    db.run(`
      CREATE TRIGGER reject_fixture_lease_insert BEFORE INSERT ON fed_leases
      WHEN NEW.task_id = 'shared-task'
      BEGIN SELECT RAISE(FAIL, 'fixture lease insertion failed'); END
    `);
    const refusedClaim = await request(client, lease, "peer-a", claim);
    expect(refusedClaim.status, await refusedClaim.text()).toBe(500);
    expect(taskState(db, sharedTask.taskId)).toEqual(open);
    expect(leaseRows(db)).toEqual([]);

    db.run("DROP TRIGGER reject_fixture_lease_insert");
    const reserved = await request(client, lease, "peer-a", claim);
    expect(reserved.status).toBe(200);
    await reserved.json();
    const claimed = taskState(db, sharedTask.taskId);
    expect(claimed).toMatchObject({ holder_id: sharedTask.memberId });
    const active = leaseRows(db);
    expect(active).toHaveLength(1);
    db.run(`
      CREATE TRIGGER reject_fixture_lease_delete BEFORE DELETE ON fed_leases
      WHEN OLD.task_id = 'shared-task'
      BEGIN SELECT RAISE(FAIL, 'fixture lease deletion failed'); END
    `);
    const refusedRelease = await request(client, release, "peer-a", sharedTask);
    expect(refusedRelease.status, await refusedRelease.text()).toBe(500);
    expect(taskState(db, sharedTask.taskId)).toEqual(claimed);
    expect(leaseRows(db)).toEqual(active);

    db.run("DROP TRIGGER reject_fixture_lease_delete");
    await expectResponse(await request(client, release, "peer-a", sharedTask), 200, { ok: true });
    expect(taskState(db, sharedTask.taskId)).toMatchObject({
      holder_id: null,
      checked_out_at: null,
    });
    expect(leaseRows(db)).toEqual([]);
  } finally {
    await server.stop();
  }
});

test("C2-federation-lease [phase:2] [slice:federation] expires an idle lease without another peer request", async () => {
  const server = await boot({ seed: seedScope });
  try {
    using db = new Database(join(server.home, "harness.db"));
    const granted = await request(api(server), lease, "peer-a", { ...sharedTask, ttlMs: 60_000 });
    expect(granted.status).toBe(200);
    await granted.json();
    expect(taskState(db, sharedTask.taskId)).toMatchObject({ holder_id: sharedTask.memberId });
    db.run("UPDATE fed_leases SET expires_at = 1 WHERE task_id = ?", [sharedTask.taskId]);
    await until(() => leaseRows(db).length === 0, "idle lease expiry");
    expect(taskState(db, sharedTask.taskId)).toMatchObject({
      holder_id: null,
      checked_out_at: null,
    });
  } finally {
    await server.stop();
  }
});
