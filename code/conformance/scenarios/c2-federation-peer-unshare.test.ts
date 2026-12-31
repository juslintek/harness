import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { join } from "node:path";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const audience = "0190a0b0-0000-7000-8000-000000000000";
const shares = "/api/federation/shares";
const unshare = `${shares}/shared/peer-a`;
const peerKeys = {
  "peer-a": generateKeyPairSync("ed25519"),
  "peer-b": generateKeyPairSync("ed25519"),
};

function seedScope(db: Database): SeededSession {
  db.run("INSERT INTO instance (id, created_at) VALUES (?, 1)", [audience]);
  const peer = db.query(
    "INSERT INTO peers (id, name, url, public_key, paired_at) VALUES (?, ?, 'http://127.0.0.1:1', ?, 1)",
  );
  for (const [id, { publicKey }] of Object.entries(peerKeys)) {
    peer.run(id, id, publicKey.export({ format: "der", type: "spki" }).toString("base64"));
  }
  db.run(`
    INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES
      ('home', 'home', 'Home', 1, NULL),
      ('local', 'local', 'Local grantee', 1, NULL),
      ('canonical-a', 'peer-peer-a', 'Peer A stub', 1, 'peer-a'),
      ('imported-a', 'imported-a', 'Peer A imported org', 1, 'peer-a'),
      ('canonical-b', 'peer-peer-b', 'Peer B stub', 1, 'peer-b')
  `);
  const admin = seedSession(db, { stepUp: true });
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES ('home-admin', 'home', 'human', ?, 'admin', 'Admin', 'admin', 1)`,
    [admin.userId],
  );
  db.run(`
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('shared', 'home', 'SHARED', 'Shared project', 1),
      ('other', 'home', 'OTHER', 'Other project', 1)
  `);
  db.run(`
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('shared-canonical', 'shared', 'canonical-a', 'write', 'home-admin', 1),
      ('shared-imported', 'shared', 'imported-a', 'read', 'home-admin', 1),
      ('other-imported', 'other', 'imported-a', 'write', 'home-admin', 1),
      ('shared-peer-b', 'shared', 'canonical-b', 'read', 'home-admin', 1),
      ('shared-local', 'shared', 'local', 'write', 'home-admin', 1)
  `);
  db.run(`
    INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
    VALUES ('shared-task', 'home', 'shared', 1, 'Original task', 'todo', 1, 'home-admin', 1, 1)
  `);
  return admin;
}

interface FeedChange {
  projectId: string;
  table: string;
  rowId: string;
  op: string;
  data: Record<string, unknown> | null;
}

async function feed(client: Api, peer: keyof typeof peerKeys): Promise<FeedChange[]> {
  const path = "/federation/changes?since=0";
  const timestamp = String(Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const bodyHash = createHash("sha256").digest("hex");
  const canonical = ["GET", path, timestamp, nonce, bodyHash, peer, audience].join("\n");
  const { changes } = await client.json<{ changes: FeedChange[] }>("GET", path, {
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
  return changes;
}

function grantRows(db: Database) {
  return db.query<{ id: string }, []>("SELECT * FROM grants ORDER BY id").all();
}

const selected = new Set(["shared-canonical", "shared-imported"]);

async function bootScope() {
  let session!: SeededSession;
  const server = await boot({
    seed(db) {
      session = seedScope(db);
    },
  });
  return { server, admin: api(server, session), peer: api(server) };
}

test("C2-federation-peer-unshare [phase:2] [slice:federation] revokes all grants for the selected peer and project", async () => {
  const { server, admin, peer } = await bootScope();
  try {
    using db = new Database(join(server.home, "harness.db"));
    const orgs = db.query("SELECT * FROM orgs ORDER BY id");
    const beforeFeed = await feed(peer, "peer-a");
    for (const id of selected) {
      expect(beforeFeed).toContainEqual(
        expect.objectContaining({ projectId: "shared", table: "grants", rowId: id, op: "put" }),
      );
    }
    const beforeGrants = grantRows(db);
    const beforeOrgs = orgs.all();

    expect(await admin.json("DELETE", unshare)).toEqual({ ok: true });
    const remaining = beforeGrants.filter(({ id }) => !selected.has(id));
    expect(grantRows(db)).toEqual(remaining);
    expect(orgs.all()).toEqual(beforeOrgs);

    db.run("UPDATE tasks SET title = 'Updated task', updated_at = 2 WHERE id = 'shared-task'");
    const afterFeed = await feed(peer, "peer-a");
    expect(new Set(afterFeed.map(({ projectId }) => projectId))).toEqual(new Set(["other"]));
    expect(afterFeed).toContainEqual(
      expect.objectContaining({ table: "grants", rowId: "other-imported", op: "put" }),
    );
    expect(await feed(peer, "peer-b")).toContainEqual(
      expect.objectContaining({
        projectId: "shared",
        table: "tasks",
        rowId: "shared-task",
        data: expect.objectContaining({ title: "Updated task" }),
      }),
    );

    expect(await admin.json("DELETE", `${shares}/other/peer-a`)).toEqual({ ok: true });
    expect(grantRows(db)).toEqual(remaining.filter(({ id }) => id !== "other-imported"));
    expect(orgs.all()).toEqual(beforeOrgs);
    expect(await feed(peer, "peer-a")).toEqual([]);
  } finally {
    await server.stop();
  }
});

test("C2-federation-peer-unshare [phase:2] [slice:federation] rolls back both grants when the second deletion fails", async () => {
  const { server, admin, peer } = await bootScope();
  try {
    using db = new Database(join(server.home, "harness.db"));
    const beforeFeed = await feed(peer, "peer-a");
    const beforeGrants = grantRows(db);
    db.run(`
      CREATE TRIGGER reject_fixture_second_revoke BEFORE DELETE ON grants
      WHEN OLD.id IN ('shared-canonical', 'shared-imported')
        AND (SELECT count(*) FROM grants WHERE id IN ('shared-canonical', 'shared-imported')) = 1
      BEGIN SELECT RAISE(FAIL, 'fixture second grant deletion failed'); END
    `);

    const response = await admin.call("DELETE", unshare);
    expect(response.status, server.stderr()).toBe(500);
    await response.text();
    expect(grantRows(db)).toEqual(beforeGrants);
    expect(await feed(peer, "peer-a")).toEqual(beforeFeed);
  } finally {
    await server.stop();
  }
});
