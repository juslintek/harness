import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { NoteSummary, NoteView } from "../../src/shared/memory";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot, type Target } from "../kit/server";

const noteId = "shared-note";
const sourceOrg = "source-org";
const projectId = "shared-project";
const ownerId = "source-owner";
const copyMember = "copy-member";
const disk = `orgs/${sourceOrg}/projects/${projectId}/shared-note.md`;
const collisionId = "colliding-note";
const collisionDisk = `orgs/${sourceOrg}/projects/${projectId}/${collisionId}.md`;
const outsideBytes = "# Local note written outside Harness\n";
const initial = `---\nid: ${noteId}\ntype: fact\nscope: project\ntags: []\ncreated: "1970-01-01T00:00:00.001Z"\nupdated: "1970-01-01T00:00:00.001Z"\n---\n\n# Original note\n`;
const changed = `# Paired note edit\n\n${"Bounded signed body. ".repeat(1_000)}\n`;
const hash = (text: string) => new Bun.CryptoHasher("sha256").update(text).digest("hex");

function seedSource(db: Database, homeInstance: string | null, bytes = initial) {
  db.run(
    "INSERT INTO orgs (id, slug, name, created_at, home_instance, origin_instance) VALUES (?, 'source-org', 'Source', 1, ?, ?)",
    [sourceOrg, homeInstance, homeInstance],
  );
  db.run(
    "INSERT INTO projects (id, org_id, key, name, created_at, home_instance, origin_instance) VALUES (?, ?, 'SHARED', 'Shared', 1, ?, ?)",
    [projectId, sourceOrg, homeInstance, homeInstance],
  );
  seedNote(db, { id: noteId, disk, bytes, title: "Original note", homeInstance });
}

function seedNote(
  db: Database,
  note: { id: string; disk: string; bytes: string; title: string; homeInstance: string | null },
) {
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, project_id, type, title, tags, created, updated, hash, slug, title_key, origin_instance)
     VALUES (?, ?, 'project', ?, ?, 'fact', ?, '[]', 1, 1, ?, ?, ?, ?)`,
    [
      note.id,
      note.disk,
      sourceOrg,
      projectId,
      note.title,
      hash(note.bytes),
      note.id,
      note.title.toLowerCase(),
      note.homeInstance,
    ],
  );
  writeVault(db, note.disk, note.bytes);
}

function writeVault(db: Database, disk: string, bytes: string) {
  const file = join(dirname(db.filename), "memory", disk);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, bytes, { mode: 0o600 });
}

async function instance(
  target: Target,
  seed?: (db: Database, session: SeededSession) => void,
  pull = false,
) {
  let session!: SeededSession;
  const env = {
    HOME: "",
    USERPROFILE: "",
    XDG_CONFIG_HOME: "",
    GIT_CONFIG_NOSYSTEM: "1",
    HARNESS_TEST_FEDERATION_PULL: pull ? "1" : "0",
  };
  const server = await boot({
    target,
    env,
    seed(db) {
      env.HOME = join(dirname(db.filename), "user");
      env.USERPROFILE = env.HOME;
      env.XDG_CONFIG_HOME = join(env.HOME, ".config");
      mkdirSync(env.HOME, { mode: 0o700 });
      session = seedSession(db, { admin: true, stepUp: true });
      seed?.(db, session);
    },
  });
  return { server, client: api(server, session), userId: session.userId };
}

function openDb(server: Booted) {
  const db = new Database(join(server.home, "harness.db"));
  db.run("PRAGMA busy_timeout = 1000");
  return db;
}

function snapshot(db: Database) {
  return {
    note: db.query("SELECT hash, type, title, tags FROM notes WHERE id = ?").get(noteId),
    writes: db.query("SELECT op, actor FROM note_writes WHERE note_id = ? ORDER BY at").all(noteId),
    bytes: readFileSync(join(dirname(db.filename), "memory", disk), "utf8"),
  };
}

function applyReplicaFixture(db: Database, seed: () => void) {
  db.transaction(() => {
    db.run("UPDATE fed_state SET value = '1' WHERE key = 'applying'");
    seed();
    db.run("UPDATE fed_state SET value = '0' WHERE key = 'applying'");
  })();
}

function seedAdoption(
  home: Booted,
  copy: Booted,
  homeId: string,
  copyId: string,
  copyUserId: string,
) {
  using homeDb = openDb(home);
  using copyDb = openDb(copy);
  const grant = homeDb
    .query<{ id: string; orgId: string; slug: string }, [string, string]>(
      `SELECT g.id, o.id AS orgId, o.slug FROM grants g JOIN orgs o ON o.id = g.org_id
     WHERE g.project_id = ? AND o.home_instance = ?`,
    )
    .get(projectId, copyId);
  if (!grant) throw new Error("Missing peer share");
  homeDb.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at, origin_instance)
     VALUES (?, ?, 'human', ?, 'copy-writer', 'Writer', 'member', 1, ?)`,
    [copyMember, grant.orgId, `remote:${copyMember}`, copyId],
  );
  const copySlug = `shared-${grant.slug.slice("peer-".length)}-${grant.orgId}`;
  applyReplicaFixture(copyDb, () => {
    seedSource(copyDb, homeId);
    copyDb.run(
      "INSERT INTO orgs (id, slug, name, created_at, home_instance, origin_instance) VALUES (?, ?, 'Adopted', 1, ?, ?)",
      [grant.orgId, copySlug, copyId, homeId],
    );
    copyDb.run(
      `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
       VALUES (?, ?, 'human', ?, 'copy-writer', 'Writer', 'member', 1)`,
      [copyMember, grant.orgId, copyUserId],
    );
    copyDb.run(
      `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at, origin_instance)
       VALUES (?, ?, 'human', ?, 'source-owner', 'Owner', 'owner', 1, ?)`,
      [ownerId, sourceOrg, `remote:${ownerId}`, homeId],
    );
    copyDb.run(
      `INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at, origin_instance)
       VALUES (?, ?, ?, 'write', ?, 1, ?)`,
      [grant.id, projectId, grant.orgId, ownerId, homeId],
    );
  });

  return { id: grant.id, slug: copySlug };
}

async function pairedServers(
  homeTarget: Target,
  pull = false,
  homeBytes = initial,
  copyTarget: Target = "zig",
) {
  const home = await instance(homeTarget, (db, session) => {
    seedSource(db, null, homeBytes);
    db.run(
      `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
       VALUES (?, ?, 'human', ?, 'source-owner', 'Owner', 'owner', 1)`,
      [ownerId, sourceOrg, session.userId],
    );
  });
  try {
    const copy = await instance(copyTarget, undefined, pull);
    try {
      const { token } = await home.client.json<{ token: string }>(
        "POST",
        "/api/federation/invites",
      );
      await copy.client.json("POST", "/api/federation/peers/pair", {
        body: { url: home.server.origin, token },
      });
      const homeIdentity = await home.client.json<{ instanceId: string }>(
        "GET",
        "/api/federation/identity",
      );
      const copyIdentity = await copy.client.json<{ instanceId: string }>(
        "GET",
        "/api/federation/identity",
      );
      const homeId = homeIdentity.instanceId;
      const copyId = copyIdentity.instanceId;
      return { home, copy, homeId, copyId };
    } catch (error) {
      await copy.server.stop();
      throw error;
    }
  } catch (error) {
    await home.server.stop();
    throw error;
  }
}

async function pairedFixture(homeTarget: Target, copyTarget: Target = "zig") {
  const { home, copy, homeId, copyId } = await pairedServers(
    homeTarget,
    false,
    initial,
    copyTarget,
  );
  try {
    await home.client.json("POST", "/api/federation/shares", {
      body: { projectId, peerId: copyId, permission: "write" },
    });
    const grant = seedAdoption(home.server, copy.server, homeId, copyId, copy.userId);
    return {
      home,
      copy,
      homeId,
      grantId: grant.id,
      path: `/api/orgs/${grant.slug}/memory/notes/${noteId}`,
    };
  } catch (error) {
    await Promise.all([home.server.stop(), copy.server.stop()]);
    throw error;
  }
}

async function expectGrantRefusals(
  copyClient: Api,
  path: string,
  edit: object,
  copyDb: Database,
  homeDb: Database,
  grantId: string,
) {
  applyReplicaFixture(copyDb, () => {
    copyDb.run("UPDATE grants SET permission = 'read' WHERE id = ?", [grantId]);
  });
  expect(await copyClient.json<NoteView>("GET", path)).toMatchObject({ canWrite: false });
  expect((await copyClient.call("PUT", path, { body: edit })).status).toBe(403);
  applyReplicaFixture(copyDb, () => {
    copyDb.run("UPDATE grants SET permission = 'write' WHERE id = ?", [grantId]);
  });

  homeDb.run("UPDATE grants SET permission = 'read' WHERE id = ?", [grantId]);
  const refused = await copyClient.call("PUT", path, { body: edit });
  expect(refused.status).toBe(403);
  expect(await refused.json()).toMatchObject({ message: "home instance refused the write" });
  homeDb.run("UPDATE grants SET permission = 'write' WHERE id = ?", [grantId]);
}

async function expectUnconfirmed(
  client: Api,
  path: string,
  edit: object,
  db: Database,
  homeId: string,
  reply: "timeout" | "invalid",
) {
  const peer = db
    .query<{ url: string }, [string]>("SELECT url FROM peers WHERE id = ?")
    .get(homeId);
  if (!peer) throw new Error("Missing paired home");
  const { promise, resolve } = Promise.withResolvers<void>();
  let received = 0;
  const stub = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.method !== "POST" || new URL(request.url).pathname !== "/federation/note")
        return new Response(null, { status: 404 });
      await request.text();
      received += 1;
      if (reply === "invalid") return Response.json({ hash: Array(64).fill(97) });
      await promise;
      return new Response(null, { status: 503 });
    },
  });
  try {
    db.run("UPDATE peers SET url = ? WHERE id = ?", [stub.url.origin, homeId]);
    const start = performance.now();
    const response = await client.call("PUT", path, { body: edit });
    expect(response.status).toBe(400);
    expect(await response.json()).toMatchObject({
      error: "write_unconfirmed",
      message: "home instance did not confirm the write",
    });
    expect(received).toBe(1);
    expect(performance.now() - start).toBeLessThan(12_000);
  } finally {
    resolve();
    await stub.stop(true);
    db.run("UPDATE peers SET url = ? WHERE id = ?", [peer.url, homeId]);
  }
}

function expectSavedAtHome(homeDb: Database) {
  const after = snapshot(homeDb);
  expect(after.bytes).toContain(changed.trimEnd());
  expect(after.note).toEqual({
    hash: hash(after.bytes),
    type: "decision",
    title: "Paired note edit",
    tags: '["paired"]',
  });
  expect(after.writes).toEqual([{ op: "update", actor: "copy-writer" }]);
  return after;
}

async function expectRefreshed(
  copy: Api,
  path: string,
  edit: object,
  homeDb: Database,
  copyDb: Database,
) {
  const saved = await copy.call("PUT", path, { body: edit });
  expect({ status: saved.status, error: saved.ok ? null : await saved.clone().json() }).toEqual({
    status: 200,
    error: null,
  });
  const after = expectSavedAtHome(homeDb);
  const refreshed = {
    hash: hash(after.bytes),
    body: after.bytes.replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n(?:\r?\n)?/, ""),
    type: "decision",
    title: "Paired note edit",
    tags: ["paired"],
  };
  expect(await saved.json()).toMatchObject({ note: refreshed, redacted: false });
  expect(await copy.json<NoteView>("GET", path)).toMatchObject(refreshed);
  expect(snapshot(copyDb)).toEqual({ ...after, writes: [] });
  const indexed = copyDb
    .query(`SELECT n.id, f.title FROM notes_fts f JOIN notes n ON n.seq = f.rowid
      WHERE n.id = ? AND notes_fts MATCH '"bounded signed body"'`)
    .get(noteId);
  expect(indexed).toEqual({ id: noteId, title: refreshed.title });
  return { after, hash: refreshed.hash };
}

test.skipIf(process.env.HARNESS_TARGET === "zig")(
  "C2-federation-copy-note [phase:2] [slice:federation] Bun copy reports a confirmed home revision and refreshes it",
  async () => {
    const { home, copy, homeId, grantId, path } = await pairedFixture("ts", "ts");
    try {
      using homeDb = openDb(home.server);
      using copyDb = openDb(copy.server);
      const initialHome = snapshot(homeDb);
      const initialCopy = snapshot(copyDb);
      const edit = { body: changed, type: "decision", tags: ["paired"], baseHash: hash(initial) };
      expect(await copy.client.json<NoteView>("GET", path)).toMatchObject({
        canWrite: true,
        hash: hash(initial),
      });
      await expectGrantRefusals(copy.client, path, edit, copyDb, homeDb, grantId);
      const stale = await copy.client.call("PUT", path, {
        body: { ...edit, baseHash: "0".repeat(64) },
      });
      expect(stale.status).toBe(409);
      expect(await stale.json()).toEqual({
        error: "conflict",
        message: "note changed at its home",
      });
      await expectUnconfirmed(copy.client, path, edit, copyDb, homeId, "invalid");
      await expectUnconfirmed(copy.client, path, edit, copyDb, homeId, "timeout");
      expect(snapshot(homeDb)).toEqual(initialHome);
      expect(snapshot(copyDb)).toEqual(initialCopy);
      const refreshed = await expectRefreshed(copy.client, path, edit, homeDb, copyDb);
      const prior = snapshot(copyDb);
      expect((await copy.client.call("PUT", path, { body: edit })).status).toBe(409);
      copyDb.run("UPDATE peers SET revoked_at = ? WHERE id = ?", [Date.now(), homeId]);
      expect((await copy.client.call("GET", path)).status).toBe(404);
      expect(
        (
          await copy.client.call("PUT", path, {
            body: { ...edit, baseHash: refreshed.hash },
          })
        ).status,
      ).toBe(404);
      expect(snapshot(homeDb)).toEqual(refreshed.after);
      expect(snapshot(copyDb)).toEqual(prior);
    } finally {
      await Promise.all([home.server.stop(), copy.server.stop()]);
    }
  },
  60_000,
);

test.skipIf(process.env.HARNESS_TARGET === "zig")(
  "C2-federation-copy-note [phase:2] [slice:federation] Bun copy reports a saved revision pending refresh",
  async () => {
    const { home, copy, path } = await pairedFixture("ts", "ts");
    try {
      using homeDb = openDb(home.server);
      using copyDb = openDb(copy.server);
      const prior = snapshot(copyDb);
      interruptNoteIndex(copyDb, "UPDATE");
      const response = await copy.client.call("PUT", path, {
        body: { body: changed, type: "decision", tags: ["paired"], baseHash: hash(initial) },
      });
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({
        error: "replica_pending",
        message: "home saved the note, but this copy has not refreshed",
      });
      expectSavedAtHome(homeDb);
      expect(snapshot(copyDb)).toEqual(prior);
    } finally {
      await Promise.all([home.server.stop(), copy.server.stop()]);
    }
  },
  60_000,
);

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-federation-copy-note [phase:2] [slice:federation] Bun copy refreshes a confirmed revision from a paired zig home",
  async () => {
    const { home, copy, path } = await pairedFixture("zig", "ts");
    try {
      using homeDb = openDb(home.server);
      using copyDb = openDb(copy.server);
      await expectRefreshed(
        copy.client,
        path,
        { body: changed, type: "decision", tags: ["paired"], baseHash: hash(initial) },
        homeDb,
        copyDb,
      );
    } finally {
      await Promise.all([home.server.stop(), copy.server.stop()]);
    }
  },
  60_000,
);

for (const homeTarget of ["ts", "zig"] as const) {
  test.skipIf(process.env.HARNESS_TARGET !== "zig")(
    `C2-federation-copy-note [phase:2] [slice:federation] forwards edits from a Zig copy to a paired ${homeTarget} home`,
    async () => {
      const { home, copy, homeId, grantId, path } = await pairedFixture(homeTarget);
      try {
        using homeDb = openDb(home.server);
        using copyDb = openDb(copy.server);
        const initialHome = snapshot(homeDb);
        const initialCopy = snapshot(copyDb);
        const edit = { body: changed, type: "decision", tags: ["paired"], baseHash: hash(initial) };

        expect(await copy.client.json<NoteView>("GET", path)).toMatchObject({
          canWrite: true,
          hash: hash(initial),
        });

        await expectGrantRefusals(copy.client, path, edit, copyDb, homeDb, grantId);

        const stale = await copy.client.call("PUT", path, {
          body: { ...edit, baseHash: "0".repeat(64) },
        });
        expect(stale.status).toBe(409);
        expect(await stale.json()).toEqual({
          error: "conflict",
          message: "note changed at its home",
        });
        expect(snapshot(homeDb)).toEqual(initialHome);
        expect(snapshot(copyDb)).toEqual(initialCopy);

        if (homeTarget === "zig") {
          await expectUnconfirmed(copy.client, path, edit, copyDb, homeId, "timeout");
          await expectUnconfirmed(copy.client, path, edit, copyDb, homeId, "invalid");
        }
        expect(snapshot(copyDb)).toEqual(initialCopy);

        const refreshed = await expectRefreshed(copy.client, path, edit, homeDb, copyDb);
        const prior = snapshot(copyDb);

        const repeat = await copy.client.call("PUT", path, { body: edit });
        expect(repeat.status).toBe(409);
        copyDb.run("UPDATE peers SET revoked_at = ? WHERE id = ?", [Date.now(), homeId]);
        expect((await copy.client.call("GET", path)).status).toBe(404);
        const unavailable = await copy.client.call("PUT", path, {
          body: { ...edit, baseHash: refreshed.hash },
        });
        expect(unavailable.status).toBe(404);
        expect(snapshot(copyDb)).toEqual(prior);
        expect(snapshot(homeDb)).toEqual(refreshed.after);
      } finally {
        await Promise.all([home.server.stop(), copy.server.stop()]);
      }
    },
    60_000,
  );
}

function interruptNoteIndex(db: Database, operation: "INSERT" | "UPDATE" | "DELETE") {
  const row = operation === "DELETE" ? "OLD" : "NEW";
  db.run(
    `CREATE TRIGGER reject_replica_index BEFORE ${operation} ON notes
     WHEN ${row}.id = '${noteId}' BEGIN SELECT RAISE(ABORT, 'fixture'); END`,
  );
}

function noteIndexHash(db: Database) {
  return db.query<{ hash: string }, [string]>("SELECT hash FROM notes WHERE id = ?").get(noteId)
    ?.hash;
}

function pendingNoteCreate(db: Database) {
  return db
    .query<{ expected_hash: string }, [string, string]>(
      "SELECT expected_hash FROM pending_note_creates WHERE note_id = ? AND disk = ?",
    )
    .get(noteId, disk);
}

function pendingNoteUpdate(db: Database) {
  return db
    .query<{ committed: number }, [string, string]>(
      "SELECT committed FROM pending_note_updates WHERE note_id = ? AND disk = ?",
    )
    .get(noteId, disk);
}

async function homeNoteSequence(db: Database, operation: "put" | "del", after = 0) {
  const head = db.query<{ seq: number }, [string, string, string, number]>(
    `SELECT seq FROM fed_changes WHERE project_id = ? AND table_name = 'notes'
     AND row_id = ? AND op = ? AND seq > ? ORDER BY seq DESC LIMIT 1`,
  );
  return until(
    () => head.get(projectId, noteId, operation, after)?.seq,
    `home note ${operation} sequence`,
  );
}

function storedCopyRevision(db: Database, homeId: string, seq: number) {
  const row = db
    .query<{ hlc: string; data: string }, [string, number]>(
      "SELECT hlc, data FROM fed_pending_copy WHERE peer_id = ? AND seq = ?",
    )
    .get(homeId, seq);
  if (!row) throw new Error("Missing fixture copy revision");
  return row;
}

async function replayPendingCreate(
  db: Database,
  homeId: string,
  seq: number,
  earlier: ReturnType<typeof storedCopyRevision>,
) {
  const file = join(dirname(db.filename), "memory", disk);
  const published = readFileSync(file, "utf8");
  const indexed = noteIndexHash(db);
  db.run("INSERT INTO fed_pending_copy VALUES (?, ?, ?, 'notes', ?, 'put', ?, ?)", [
    homeId,
    seq,
    projectId,
    noteId,
    earlier.hlc,
    earlier.data,
  ]);
  await waitForConsumedNoteChange(db, homeId, seq);
  expect(pendingNoteUpdate(db)).toEqual({ committed: 0 });
  expect(readFileSync(file, "utf8")).toBe(published);
  expect(noteIndexHash(db)).toBe(indexed);
}

async function expectInterruptedUpdate(
  home: Api,
  reader: Api,
  db: { home: Database; copy: Database },
  homeId: string,
  createSequence: number,
  collection: string,
  homeBytes: string,
  summary: string,
) {
  const file = join(dirname(db.copy.filename), "memory", disk);
  const homeNote = `/api/orgs/${sourceOrg}/memory/notes/${noteId}`;
  await home.json("PUT", homeNote, {
    body: { body: changed, type: "decision", tags: ["paired"], baseHash: hash(homeBytes) },
  });
  const after = snapshot(db.home);
  expect(after.bytes).toContain(summary);
  const update = await homeNoteSequence(db.home, "put", createSequence);
  await waitForCopyCursor(db.copy, homeId, update);
  expect(pendingNoteChange(db.copy, homeId, createSequence)).toEqual({ op: "put" });
  const earlier = storedCopyRevision(db.copy, homeId, createSequence);
  expect(pendingNoteChange(db.copy, homeId, update)).toEqual({ op: "put" });
  expect(readFileSync(file, "utf8")).toBe(homeBytes);
  expect(noteIndexHash(db.copy)).toBeUndefined();
  db.copy.transaction(() => {
    db.copy.run("DROP TRIGGER reject_replica_index");
    interruptNoteIndex(db.copy, "UPDATE");
  })();

  await waitForConsumedNoteChange(db.copy, homeId, createSequence);
  expect(pendingNoteCreate(db.copy)).toBeNull();
  await until(
    () => pendingNoteUpdate(db.copy) && readFileSync(file, "utf8") === after.bytes,
    "published replica update",
  );
  expect(pendingNoteChange(db.copy, homeId, update)).toEqual({ op: "put" });
  expect(pendingNoteUpdate(db.copy)).toEqual({ committed: 0 });
  expect(noteIndexHash(db.copy)).toBe(hash(homeBytes));
  await replayPendingCreate(db.copy, homeId, createSequence, earlier);
  db.copy.run("DROP TRIGGER reject_replica_index");

  await waitForConsumedNoteChange(db.copy, homeId, update);
  const updatedReplica = await waitForReplica(db.copy, after.bytes);
  expect(updatedReplica.note).toEqual(after.note);
  expect(pendingNoteUpdate(db.copy)).toBeNull();
  await waitForConsumedNoteChange(db.copy, homeId, replayChange(db.home, createSequence));
  expect(snapshot(db.copy)).toEqual(updatedReplica);
  expect(await reader.json<NoteView>("GET", `${collection}/${noteId}`)).toMatchObject({
    hash: hash(after.bytes),
    title: "Paired note edit",
    canWrite: false,
  });
  return after;
}

async function expectInterruptedDelete(
  home: Api,
  reader: Api,
  db: { home: Database; copy: Database },
  homeId: string,
  collection: string,
  baseHash: string,
) {
  const file = join(dirname(db.copy.filename), "memory", disk);
  const homeNote = `/api/orgs/${sourceOrg}/memory/notes/${noteId}`;
  interruptNoteIndex(db.copy, "DELETE");
  expect(await home.json("DELETE", `${homeNote}?baseHash=${baseHash}`)).toEqual({
    ok: true,
  });
  const deletion = await homeNoteSequence(db.home, "del");
  await waitForCopyCursor(db.copy, homeId, deletion);
  await until(() => !existsSync(file) && pendingNoteUpdate(db.copy), "published replica deletion");
  expect(pendingNoteChange(db.copy, homeId, deletion)).toEqual({ op: "del" });
  expect(pendingNoteUpdate(db.copy)).toEqual({ committed: 0 });
  expect(noteIndexHash(db.copy)).toBe(baseHash);
  db.copy.run("DROP TRIGGER reject_replica_index");

  await waitForConsumedNoteChange(db.copy, homeId, deletion);
  expect(pendingNoteUpdate(db.copy)).toBeNull();
  await expectReplicaAbsent(reader, db.copy, collection);
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-federation-note-replica [phase:2] [slice:federation] recovers published create, update and deletion on the running copy",
  async () => {
    const summary = String.raw`summary: "line one\nline two"`;
    const homeBytes = initial.replace("tags: []", `tags: []\n${summary}`);
    const { home, copy, homeId, copyId } = await pairedServers("ts", true, homeBytes);
    try {
      using homeDb = openDb(home.server);
      using copyDb = openDb(copy.server);
      const file = join(copy.server.home, "memory", disk);

      interruptNoteIndex(copyDb, "INSERT");
      await home.client.json("POST", "/api/federation/shares", {
        body: { projectId, peerId: copyId, permission: "read" },
      });
      const create = await homeNoteSequence(homeDb, "put");
      await waitForCopyCursor(copyDb, homeId, create);
      await until(() => existsSync(file) && pendingNoteCreate(copyDb), "published replica create");
      expect(pendingNoteChange(copyDb, homeId, create)).toEqual({ op: "put" });
      expect(pendingNoteCreate(copyDb)).toEqual({ expected_hash: hash(homeBytes) });
      expect(readFileSync(file, "utf8")).toBe(homeBytes);
      expect(noteIndexHash(copyDb)).toBeUndefined();
      const { reader, collection } = localReader(copyDb, copyId, copy.server);
      const after = await expectInterruptedUpdate(
        home.client,
        reader,
        { home: homeDb, copy: copyDb },
        homeId,
        create,
        collection,
        homeBytes,
        summary,
      );

      await expectInterruptedDelete(
        home.client,
        reader,
        { home: homeDb, copy: copyDb },
        homeId,
        collection,
        hash(after.bytes),
      );
    } finally {
      await Promise.all([home.server.stop(), copy.server.stop()]);
    }
  },
  70_000,
);

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-federation-copy-note [phase:2] [slice:federation] reports pending when the home saves and its feed is unavailable",
  async () => {
    const { home, copy, homeId, path } = await pairedFixture("zig");
    let postStatus: number | undefined;
    let feedRequests = 0;
    const proxy = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const url = new URL(request.url);
        if (request.method === "GET" && url.pathname === "/federation/changes") {
          feedRequests += 1;
          return new Response(null, { status: 503 });
        }
        if (request.method !== "POST" || url.pathname !== "/federation/note")
          return new Response(null, { status: 404 });
        const headers = new Headers(request.headers);
        headers.delete("host");
        const response = await fetch(new URL(url.pathname, home.server.origin), {
          method: "POST",
          headers,
          body: await request.arrayBuffer(),
        });
        postStatus = response.status;
        return response;
      },
    });
    try {
      using homeDb = openDb(home.server);
      using copyDb = openDb(copy.server);
      const before = snapshot(copyDb);
      copyDb.run("UPDATE peers SET url = ? WHERE id = ?", [proxy.url.origin, homeId]);
      const saved = await copy.client.call("PUT", path, {
        body: { body: changed, type: "decision", tags: ["paired"], baseHash: hash(initial) },
      });
      expect(saved.status).toBe(503);
      expect(await saved.json()).toEqual({
        error: "replica_pending",
        message: "home saved the note, but this copy has not refreshed",
      });
      expect(postStatus).toBe(200);
      expect(feedRequests).toBeGreaterThan(0);
      expectSavedAtHome(homeDb);
      expect(snapshot(copyDb)).toEqual(before);
    } finally {
      await proxy.stop(true);
      await Promise.all([home.server.stop(), copy.server.stop()]);
    }
  },
  60_000,
);

function localReader(db: Database, copyId: string, server: Booted) {
  const org = db
    .query<{ id: string; slug: string }, [string, string]>(
      `SELECT o.id, o.slug FROM orgs o JOIN grants g ON g.org_id = o.id
       WHERE o.home_instance = ? AND g.project_id = ?`,
    )
    .get(copyId, projectId);
  if (!org) throw new Error("Missing replicated project grant");
  const session = seedSession(db);
  applyReplicaFixture(db, () => {
    db.run(
      `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
       VALUES ('copy-reader', ?, 'human', ?, 'copy-reader', 'Reader', 'viewer', 1)`,
      [org.id, session.userId],
    );
  });
  return { reader: api(server, session), collection: `/api/orgs/${org.slug}/memory/notes` };
}

async function waitForReplica(db: Database, expected: string) {
  const current = db.query<{ hash: string }, [string]>("SELECT hash FROM notes WHERE id = ?");
  const file = join(dirname(db.filename), "memory", disk);
  await until(
    () => current.get(noteId)?.hash === hash(expected) && existsSync(file),
    "note replica",
  );
  const replica = snapshot(db);
  expect(replica.bytes).toBe(expected);
  expect(replica.writes).toEqual([]);
  return replica;
}

async function expectReplicaReadAccess(
  copy: Api,
  server: Booted,
  db: Database,
  collection: string,
) {
  const detail = `${collection}/${noteId}`;
  expect(await copy.json<NoteView>("GET", detail)).toMatchObject({
    hash: hash(initial),
    body: "# Original note\n",
    canWrite: false,
  });
  const listed = await copy.json<NoteSummary[]>("GET", collection);
  expect(listed.map((note) => note.id)).toEqual([noteId]);
  const stranger = api(server, seedSession(db));
  expect((await stranger.call("GET", detail)).status).toBe(404);
  expect((await stranger.call("GET", `${collection}?q=original`)).status).toBe(404);
}

async function waitForCopyCursor(copyDb: Database, homeId: string, sequence: number) {
  const cursor = copyDb.query<{ value: string }, [string]>(
    "SELECT value FROM fed_state WHERE key = ?",
  );
  await until(
    () => Number(cursor.get(`cursor:board-v1:${homeId}`)?.value) >= sequence,
    `copy to consume feed sequence ${sequence}`,
  );
}

function pendingNoteChange(copyDb: Database, homeId: string, sequence: number) {
  return copyDb
    .query<{ op: string }, [string, number, string, string]>(
      `SELECT op FROM fed_pending_copy WHERE peer_id = ? AND seq = ? AND project_id = ?
       AND table_name = 'notes' AND row_id = ?`,
    )
    .get(homeId, sequence, projectId, noteId);
}

async function waitForConsumedNoteChange(copyDb: Database, homeId: string, sequence: number) {
  await waitForCopyCursor(copyDb, homeId, sequence);
  await until(
    () => pendingNoteChange(copyDb, homeId, sequence) === null,
    `copy to settle note feed sequence ${sequence}`,
  );
}

function replayChange(homeDb: Database, sequence: number) {
  const replay = homeDb.run(
    `INSERT INTO fed_changes (project_id, table_name, row_id, op, hlc, origin_instance, data)
     SELECT project_id, table_name, row_id, op, hlc, origin_instance, data FROM fed_changes WHERE seq = ?`,
    [sequence],
  );
  expect(replay.changes).toBe(1);
  return Number(replay.lastInsertRowid);
}

async function expectCollisionPreserved(homeDb: Database, copyDb: Database, homeId: string) {
  const feedSeq = homeDb.query<{ seq: number }, [string]>(
    "SELECT MAX(seq) AS seq FROM fed_changes WHERE row_id = ? AND table_name = 'notes'",
  );
  const sequence = await until(() => feedSeq.get(collisionId)?.seq, "home collision revision");
  await waitForCopyCursor(copyDb, homeId, sequence);
  const file = join(dirname(copyDb.filename), "memory", collisionDisk);
  expect(readFileSync(file, "utf8")).toBe(outsideBytes);
  expect(
    copyDb.query("SELECT id FROM notes WHERE id = ? OR disk = ?").get(collisionId, collisionDisk),
  ).toBeNull();
}

async function expectReplicaAbsent(copy: Api, copyDb: Database, collection: string) {
  expect((await copy.call("GET", `${collection}/${noteId}`)).status).toBe(404);
  expect(await copy.json<NoteSummary[]>("GET", `${collection}?q=bounded`)).toEqual([]);
  expect(copyDb.query("SELECT id FROM notes WHERE id = ?").get(noteId)).toBeNull();
  expect(existsSync(join(dirname(copyDb.filename), "memory", disk))).toBe(false);
  const localWrites = copyDb
    .query(`SELECT 1 FROM note_writes WHERE note_id = ?1
      UNION ALL SELECT 1 FROM fed_dirty WHERE table_name = 'notes' AND row_id = ?1
      UNION ALL SELECT 1 FROM fed_changes WHERE table_name = 'notes' AND row_id = ?1`)
    .get(noteId);
  expect(localWrites).toBeNull();
}

async function expectReplicaDeleted(
  home: Api,
  copy: Api,
  db: { home: Database; copy: Database },
  homeId: string,
  collection: string,
  baseHash: string,
) {
  const stale = db.home
    .query<{ seq: number }, [string, string]>(
      `SELECT seq FROM fed_changes WHERE table_name = 'notes' AND row_id = ? AND op = 'put'
       AND json_extract(data, '$.hash') = ? ORDER BY seq DESC LIMIT 1`,
    )
    .get(noteId, baseHash);
  if (!stale) throw new Error("Missing previously replicated note revision");
  const homeNote = `/api/orgs/${sourceOrg}/memory/notes/${noteId}`;
  expect(await home.json("DELETE", `${homeNote}?baseHash=${baseHash}`)).toEqual({ ok: true });

  const tombstone = db.copy.query<{ hlc: string }, [string, string, string]>(
    `SELECT hlc FROM fed_copy_tombstones WHERE peer_id = ? AND project_id = ?
     AND table_name = 'notes' AND row_id = ?`,
  );
  const deleted = await until(
    () => tombstone.get(homeId, projectId, noteId),
    "copy note tombstone",
  );
  const homeTombstone = db.home
    .query<{ hlc: string }, [string, string]>(
      `SELECT hlc FROM fed_changes WHERE project_id = ? AND table_name = 'notes' AND row_id = ?
       AND op = 'del' AND data IS NULL ORDER BY seq DESC LIMIT 1`,
    )
    .get(projectId, noteId);
  expect(homeTombstone?.hlc).toBe(deleted.hlc);
  await expectReplicaAbsent(copy, db.copy, collection);

  await waitForConsumedNoteChange(db.copy, homeId, replayChange(db.home, stale.seq));
  expect(tombstone.get(homeId, projectId, noteId)).toEqual(deleted);
  await expectReplicaAbsent(copy, db.copy, collection);
}

for (const homeTarget of ["ts", "zig"] as const) {
  test.skipIf(process.env.HARNESS_TARGET !== "zig")(
    `C2-federation-note-replica [phase:2] [slice:federation] converges note edits and deletion from a paired ${homeTarget} home`,
    async () => {
      const { home, copy, homeId, copyId } = await pairedServers(homeTarget, true);
      try {
        using homeDb = openDb(home.server);
        using copyDb = openDb(copy.server);
        expect(copyDb.query("SELECT id FROM notes WHERE id = ?").get(noteId)).toBeNull();
        expect(existsSync(join(copy.server.home, "memory", disk))).toBe(false);
        await home.client.json("POST", "/api/federation/shares", {
          body: { projectId, peerId: copyId, permission: "read" },
        });

        await waitForReplica(copyDb, initial);
        const { reader, collection } = localReader(copyDb, copyId, copy.server);
        await expectReplicaReadAccess(reader, copy.server, copyDb, collection);

        writeVault(copyDb, collisionDisk, outsideBytes);
        seedNote(homeDb, {
          id: collisionId,
          disk: collisionDisk,
          bytes: initial.replace(noteId, collisionId).replace("Original note", "Collision note"),
          title: "Collision note",
          homeInstance: null,
        });
        await home.client.json("PUT", `/api/orgs/${sourceOrg}/memory/notes/${noteId}`, {
          body: { body: changed, type: "decision", tags: ["paired"], baseHash: hash(initial) },
        });
        const after = snapshot(homeDb);
        const replica = await waitForReplica(copyDb, after.bytes);
        expect(replica.note).toEqual(after.note);
        await expectCollisionPreserved(homeDb, copyDb, homeId);
        expect(await reader.json<NoteView>("GET", `${collection}/${noteId}`)).toMatchObject({
          hash: hash(after.bytes),
          title: "Paired note edit",
          canWrite: false,
        });
        const hits = await reader.json<NoteSummary[]>("GET", `${collection}?q=bounded`);
        expect(hits.map((note) => note.id)).toEqual([noteId]);
        await expectReplicaDeleted(
          home.client,
          reader,
          { home: homeDb, copy: copyDb },
          homeId,
          collection,
          hash(after.bytes),
        );
        expect(readFileSync(join(copy.server.home, "memory", collisionDisk), "utf8")).toBe(
          outsideBytes,
        );
      } finally {
        await Promise.all([home.server.stop(), copy.server.stop()]);
      }
    },
    70_000,
  );
}
