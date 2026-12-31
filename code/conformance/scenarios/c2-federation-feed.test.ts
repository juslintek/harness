import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, type KeyObject, randomBytes, sign } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/federation/changes";
const audience = "0190a0b0-0000-7000-8000-000000000000";
const grantee = "feed-grantee";
const copyHome = "feed-copy-home";
const peerKeys = {
  [grantee]: generateKeyPairSync("ed25519"),
  [copyHome]: generateKeyPairSync("ed25519"),
};

function signedHeaders(peer: string, privateKey: KeyObject, requestPath: string) {
  const timestamp = String(Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const bodyHash = createHash("sha256").update("").digest("hex");
  const canonical = ["GET", requestPath, timestamp, nonce, bodyHash, peer, audience].join("\n");
  return {
    origin: null,
    "x-harness-instance": peer,
    "x-harness-timestamp": timestamp,
    "x-harness-nonce": nonce,
    "x-harness-signature": sign(null, Buffer.from(canonical), privateKey).toString("base64url"),
  };
}

function requestFeed(client: ReturnType<typeof api>, peer: keyof typeof peerKeys, query = "") {
  const requestPath = path + query;
  return client.call("GET", requestPath, {
    headers: signedHeaders(peer, peerKeys[peer].privateKey, requestPath),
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
  db.run(
    `INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES
      ('local', 'local', 'Local', 1, NULL),
      ('grantee', 'grantee', 'Grantee', 1, ?),
      ('remote', 'remote', 'Remote', 1, ?)`,
    [grantee, copyHome],
  );
  db.run(
    `INSERT INTO projects (id, org_id, key, name, created_at, home_instance) VALUES
      ('shared', 'local', 'SHARED', 'Original name', 1, NULL),
      ('unshared', 'local', 'PRIVATE', 'Private', 1, NULL),
      ('copy', 'remote', 'COPY', 'Remote copy', 1, ?)`,
    [copyHome],
  );
  db.run(`
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('share', 'shared', 'grantee', 'read', 'owner', 1),
      ('copy-grant', 'copy', 'grantee', 'read', 'owner', 1)
  `);
  db.run(`
    INSERT INTO channels (id, org_id, kind, name, project_id, created_at)
    SELECT 'channel-' || id, org_id, 'project', name, id, 1 FROM projects
  `);
  db.run("DELETE FROM fed_dirty");
}

function change(seq: number, projectId: string, rowId: string, title: string | null) {
  return {
    seq,
    projectId,
    table: "tasks",
    rowId,
    op: title === null ? "del" : "put",
    hlc: `0000000000001-${String(seq).padStart(4, "0")}-${audience}`,
    origin: audience,
    data: title === null ? null : { title },
  };
}

const latest = change(3, "shared", "edited", "Revised title");
const tombstone = change(5, "shared", "deleted", null);
const copy = change(6, "copy", "edited", "Copy edit");

function seedHistory(db: Database): void {
  seedScope(db);
  const insert = db.query(`
    INSERT INTO fed_changes (seq, project_id, table_name, row_id, op, hlc, origin_instance, data)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
  `);
  for (const row of [
    change(1, "shared", "edited", "First draft"),
    change(2, "shared", "deleted", "Deleted title"),
    latest,
    change(4, "unshared", "private", "Unshared title"),
    tombstone,
    copy,
  ]) {
    insert.run(
      row.seq,
      row.projectId,
      row.table,
      row.rowId,
      row.op,
      row.hlc,
      row.origin,
      row.data === null ? null : JSON.stringify(row.data),
    );
  }
}

async function expectPage(response: Response, changes: readonly unknown[], next: number) {
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({ changes, next });
}

test("C2-federation-feed [phase:2] [slice:federation] pages the latest visible changes", async () => {
  const server = await boot({ seed: seedHistory });
  try {
    const client = api(server);
    const unsigned = await client.call("GET", path, { headers: { origin: null } });
    expect(unsigned.status).toBe(401);
    expect(await unsigned.json()).toEqual({ error: "unauthorized" });

    await expectPage(await requestFeed(client, grantee), [latest, tombstone], 5);
    await expectPage(await requestFeed(client, grantee, "?since=0&limit=1"), [latest], 3);
    await expectPage(await requestFeed(client, grantee, "?since=3&limit=1"), [tombstone], 5);
    await expectPage(await requestFeed(client, grantee, "?since=5"), [], 5);
    await expectPage(await requestFeed(client, copyHome), [copy], 6);
  } finally {
    await server.stop();
  }
});

test("C2-federation-feed [phase:2] [slice:federation] captures a project update on a valid request", async () => {
  const server = await boot({ seed: seedScope });
  try {
    using db = new Database(join(server.home, "harness.db"));
    const client = api(server);
    const dirty = db.query("SELECT table_name, row_id, op, project_id FROM fed_dirty");
    const captured = db.query("SELECT seq FROM fed_changes");
    db.run("UPDATE projects SET name = 'Captured name' WHERE id = 'shared'");
    const pending = { table_name: "projects", row_id: "shared", op: "put", project_id: "shared" };
    expect(dirty.all()).toEqual([pending]);
    expect(captured.all()).toEqual([]);

    for (const query of ["?since=-1", "?since=1.5", "?since=invalid", "?limit=0", "?limit=501"]) {
      const response = await requestFeed(client, grantee, query);
      expect(response.status, query).toBe(400);
      expect(await response.json(), query).toEqual({ error: "invalid query" });
    }
    expect(dirty.all()).toEqual([pending]);
    expect(captured.all()).toEqual([]);

    await expectPage(
      await requestFeed(client, grantee),
      [
        {
          seq: 1,
          projectId: "shared",
          table: "projects",
          rowId: "shared",
          op: "put",
          hlc: expect.stringMatching(new RegExp(`^\\d{13}-\\d{4}-${audience}$`)),
          origin: audience,
          data: {
            id: "shared",
            org_id: "local",
            key: "SHARED",
            name: "Captured name",
            home_instance: audience,
            created_at: 1,
          },
        },
      ],
      1,
    );
    expect(dirty.all()).toEqual([]);
    expect(captured.all()).toEqual([{ seq: 1 }]);
  } finally {
    await server.stop();
  }
});

async function bootNoteOwner() {
  let owner!: SeededSession;
  const env = { HOME: "", USERPROFILE: "", XDG_CONFIG_HOME: "", GIT_CONFIG_NOSYSTEM: "1" };
  const server = await boot({
    env,
    seed(db) {
      seedScope(db);
      owner = seedSession(db);
      db.run(
        `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
         VALUES ('owner', 'local', 'human', ?, 'owner', 'Owner', 'owner', 1)`,
        [owner.userId],
      );
      env.HOME = env.USERPROFILE = join(dirname(db.filename), "user");
      env.XDG_CONFIG_HOME = join(env.HOME, ".config");
      mkdirSync(env.HOME, { mode: 0o700 });
    },
  });
  return { server, owner };
}

test("C2-federation-feed [phase:2] [slice:federation] suppresses historical messages after their channel is deleted", async () => {
  const server = await boot({
    seed(db) {
      seedScope(db);
      db.run(`
        INSERT INTO messages (id, channel_id, thread_root_id, body, created_at) VALUES
          ('root', 'channel-shared', NULL, 'Fixture message', 1),
          ('reply', 'channel-shared', 'root', 'Fixture reply', 2)
      `);
    },
  });
  try {
    const client = api(server);
    const before = await requestFeed(client, grantee);
    expect(before.status).toBe(200);
    expect((await before.json()).changes).toEqual([
      expect.objectContaining({ table: "messages", rowId: "root", op: "put" }),
      expect.objectContaining({ table: "messages", rowId: "reply", op: "put" }),
    ]);

    using db = new Database(join(server.home, "harness.db"));
    db.run("PRAGMA foreign_keys = ON");
    db.run("DELETE FROM channels WHERE id = 'channel-shared'");
    const after = await requestFeed(client, grantee);
    expect(after.status).toBe(200);
    expect((await after.json()).changes).toEqual([
      expect.objectContaining({
        table: "channels",
        rowId: "channel-shared",
        op: "del",
        data: null,
      }),
    ]);
  } finally {
    await server.stop();
  }
});

const noteDisk = "orgs/local/projects/shared/docs/plan.md";

async function createProjectNote(owner: ReturnType<typeof api>, body: string) {
  const created = await owner.call("POST", "/api/orgs/local/memory/notes", {
    body: { scope: "project", projectId: "shared", rel: "docs/plan.md", body, type: "howto" },
  });
  expect(created.status).toBe(201);
  const { note } = (await created.json()) as { note: { id: string; hash: string } };
  return note;
}

test("C2-federation-feed [phase:2] [slice:federation] publishes a project note with its vault bytes", async () => {
  const { server, owner } = await bootNoteOwner();
  try {
    const body = "# Shipping plan\n\nReview the café notes.\n";
    const note = await createProjectNote(api(server, owner), body);
    const bytes = readFileSync(join(server.home, "memory", noteDisk));
    const stored = bytes.toString("utf8");
    expect(stored.endsWith(body)).toBe(true);
    expect(createHash("sha256").update(bytes).digest("hex")).toBe(note.hash);

    const response = await requestFeed(api(server), grantee);
    expect(response.status).toBe(200);
    const page = await response.json();
    expect(page.changes).toContainEqual(
      expect.objectContaining({
        projectId: "shared",
        table: "notes",
        rowId: note.id,
        op: "put",
        origin: audience,
        data: expect.objectContaining({ disk: noteDisk, hash: note.hash, body: stored }),
      }),
    );
  } finally {
    await server.stop();
  }
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-federation-feed [phase:2] [slice:federation] defers mismatched note bytes and suppresses older versions",
  async () => {
    const { server, owner } = await bootNoteOwner();
    try {
      const peer = api(server);
      const note = await createProjectNote(api(server, owner), "# Shipping plan\n\nDraft text.\n");
      const file = join(server.home, "memory", noteDisk);
      const updated = readFileSync(file, "utf8").replace("Draft text.", "Final text.");
      const hash = createHash("sha256").update(updated).digest("hex");
      const initial = await requestFeed(peer, grantee);
      expect(initial.status).toBe(200);
      const previous = await initial.json();
      expect(previous.changes).toContainEqual(expect.objectContaining({ rowId: note.id }));

      using db = new Database(join(server.home, "harness.db"));
      db.run("UPDATE notes SET hash = ?, updated = updated + 1 WHERE id = ?", [hash, note.id]);
      const dirty = db.query("SELECT row_id FROM fed_dirty WHERE table_name = 'notes'");
      const deferred = await requestFeed(peer, grantee);
      expect(deferred.status).toBe(200);
      expect((await deferred.json()).changes).not.toContainEqual(
        expect.objectContaining({ rowId: note.id }),
      );
      expect(dirty.all()).toEqual([{ row_id: note.id }]);

      writeFileSync(file, updated);
      const response = await requestFeed(peer, grantee, `?since=${previous.next}`);
      expect(response.status).toBe(200);
      const settled = await response.json();
      expect(settled.next).toBeGreaterThan(previous.next);
      expect(settled.changes).toEqual([
        expect.objectContaining({
          rowId: note.id,
          data: expect.objectContaining({ hash, body: updated }),
        }),
      ]);
      expect(dirty.all()).toEqual([]);
    } finally {
      await server.stop();
    }
  },
);
