import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHash, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { headersFor, openWs, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const audience = "0190a0b0-0000-7000-8000-000000000000";
const homeOrg = "0190a0b0-0000-7000-8000-000000000001";
const path = "/federation/note";
const stamp = "1970-01-01T00:00:00.001Z";
const peerKeys = {
  "peer-a": generateKeyPairSync("ed25519"),
  "peer-b": generateKeyPairSync("ed25519"),
};
type Peer = keyof typeof peerKeys;
const initialBody = "# Initial note\n\npreviousquill\n[[old-link]]\n";
const sharedDisk = `orgs/${homeOrg}/projects/shared/shared-note.md`;
const forbidden = { ok: false, reason: "forbidden" };
const conflict = { error: "conflict" };
const hash = (bytes: string | Buffer) => createHash("sha256").update(bytes).digest("hex");

function authorization(peer: Peer, raw: string, method = "POST", target = path) {
  const timestamp = String(Date.now());
  const nonce = randomBytes(16).toString("base64url");
  const canonical = [method, target, timestamp, nonce, hash(raw), peer, audience].join("\n");
  return {
    "x-harness-instance": peer,
    "x-harness-timestamp": timestamp,
    "x-harness-nonce": nonce,
    "x-harness-signature": sign(null, Buffer.from(canonical), peerKeys[peer].privateKey).toString(
      "base64url",
    ),
  };
}

function post(server: Booted, raw: string, signed = {}) {
  return fetch(`${server.base}${path}`, {
    method: "POST",
    headers: headersFor(server, undefined, {
      origin: null,
      "content-type": "application/json",
      ...signed,
    }),
    body: raw,
  });
}

function send(server: Booted, peer: Peer, body: object) {
  const raw = JSON.stringify(body);
  return post(server, raw, authorization(peer, raw));
}

function seedNote(
  db: Database,
  id: string,
  disk: string,
  org: string,
  project: string | null,
  scope = "project",
) {
  const raw = `---\nid: ${id}\ntype: fact\nscope: ${scope}\ntags: []\ncreated: "${stamp}"\nupdated: "${stamp}"\n---\n\n${initialBody}`;
  const file = join(dirname(db.filename), "memory", disk);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, raw, { mode: 0o600 });
  db.run(
    `INSERT INTO notes
     (id, disk, scope, org_id, project_id, type, title, tags, created, updated, hash, slug, title_key)
     VALUES (?, ?, ?, ?, ?, 'fact', 'Initial note', '[]', 1, 1, ?, ?, 'initial note')`,
    [id, disk, scope, org, project, hash(raw), id],
  );
  db.run(
    "INSERT INTO notes_fts (rowid, title, body, tags) SELECT seq, title, ?, '' FROM notes WHERE id = ?",
    [initialBody, id],
  );
  db.run("INSERT INTO note_links (src_id, target) VALUES (?, 'old-link')", [id]);
}

function seed(db: Database) {
  db.run("INSERT INTO instance (id, created_at) VALUES (?, 1)", [audience]);
  for (const [id, { publicKey }] of Object.entries(peerKeys)) {
    db.run(
      "INSERT INTO peers (id, name, url, public_key, paired_at) VALUES (?, ?, 'http://127.0.0.1:1', ?, 1)",
      [id, id, publicKey.export({ format: "der", type: "spki" }).toString("base64")],
    );
  }
  db.run(`
    INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES
      ('${homeOrg}', 'home', 'Home', 1, NULL),
      ('org-a', 'peer-peer-a', 'Peer A', 1, 'peer-a'),
      ('org-b', 'peer-peer-b', 'Peer B', 1, 'peer-b');
    INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES
      ('owner', '${homeOrg}', 'human', 'owner-user', 'owner', 'Owner', 'owner', 1),
      ('worker-a', 'org-a', 'human', 'a-user', 'remote-writer', 'Worker A', 'member', 1),
      ('viewer-a', 'org-a', 'human', 'a-viewer', 'viewer-a', 'Viewer A', 'viewer', 1),
      ('worker-b', 'org-b', 'human', 'b-user', 'worker-b', 'Worker B', 'member', 1);
    INSERT INTO projects (id, org_id, key, name, created_at, home_instance) VALUES
      ('shared', '${homeOrg}', 'SHARED', 'Shared project', 1, NULL),
      ('read', '${homeOrg}', 'READ', 'Read-only project', 1, NULL),
      ('copy', 'org-a', 'COPY', 'Remote project', 1, 'peer-a');
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('write-a', 'shared', 'org-a', 'write', 'owner', 1),
      ('read-a', 'read', 'org-a', 'read', 'owner', 1),
      ('copy-a', 'copy', 'org-a', 'write', 'worker-a', 1);
  `);
  seedNote(db, "shared-note", sharedDisk, homeOrg, "shared");
  seedNote(db, "read-note", `orgs/${homeOrg}/projects/read/read-note.md`, homeOrg, "read");
  seedNote(db, "copy-note", "orgs/org-a/projects/copy/copy-note.md", "org-a", "copy");
  seedNote(db, "org-note", `orgs/${homeOrg}/org/org-note.md`, homeOrg, null, "org");
  seedNote(db, "misplaced", "orgs/org-b/projects/shared/misplaced.md", homeOrg, "shared");
}

async function fixture(adopted = false) {
  const env = { HOME: "", USERPROFILE: "", XDG_CONFIG_HOME: "", GIT_CONFIG_NOSYSTEM: "1" };
  let subscriber!: SeededSession;
  const server = await boot({
    env,
    seed(db) {
      env.HOME = join(dirname(db.filename), "user");
      env.USERPROFILE = env.HOME;
      env.XDG_CONFIG_HOME = join(env.HOME, ".config");
      mkdirSync(env.HOME, { mode: 0o700 });
      seed(db);
      subscriber = seedSession(db);
      db.run("UPDATE members SET user_id = ? WHERE id = 'owner'", [subscriber.userId]);
      if (adopted) db.run("UPDATE orgs SET home_instance = ? WHERE id = ?", [audience, homeOrg]);
    },
  });
  return { server, subscriber };
}

function snapshot(db: Database, home: string) {
  const notes = db.query<{ disk: string; hash: string }, []>("SELECT disk, hash FROM notes").all();
  return {
    notes: notes.map((row) => ({ ...row, bytes: readFileSync(join(home, "memory", row.disk)) })),
    writes: db.query("SELECT * FROM note_writes").all(),
  };
}

async function expectResponse(response: Response, status: number, body: unknown) {
  const actual = await response.text();
  expect(response.status, actual).toBe(status);
  expect(JSON.parse(actual)).toEqual(body);
}

test("C2-federation-note [phase:2] [slice:federation] authenticates before parsing and denies out-of-scope edits", async () => {
  const { server } = await fixture();
  try {
    using db = new Database(join(server.home, "harness.db"));
    const before = snapshot(db, server.home);
    const invalid = "{";
    await expectResponse(await post(server, invalid), 401, { error: "unauthorized" });
    const signed = authorization("peer-a", invalid);
    await expectResponse(await post(server, invalid, signed), 400, { error: "invalid body" });
    await expectResponse(await post(server, invalid, signed), 401, { error: "unauthorized" });

    const edit = { noteId: "shared-note", memberId: "worker-a", baseHash: "stale", text: "Change" };
    for (const meta of [null, { confidence: -0.1 }, { confidence: "0.5" }, { tags: [""] }]) {
      await expectResponse(await send(server, "peer-a", { ...edit, meta }), 400, {
        error: "invalid body",
      });
    }
    for (const denied of [
      { noteId: "missing" },
      { noteId: "read-note" },
      { noteId: "copy-note" },
      { noteId: "org-note" },
      { noteId: "misplaced" },
      { memberId: "missing" },
      { memberId: "viewer-a" },
      { memberId: "owner" },
      { memberId: "worker-b" },
    ]) {
      await expectResponse(await send(server, "peer-a", { ...edit, ...denied }), 403, forbidden);
    }
    await expectResponse(
      await send(server, "peer-b", { ...edit, memberId: "worker-b" }),
      403,
      forbidden,
    );
    db.run("UPDATE peers SET revoked_at = 1 WHERE id = 'peer-a'");
    await expectResponse(await send(server, "peer-a", edit), 401, { error: "unauthorized" });
    expect(snapshot(db, server.home)).toEqual(before);
  } finally {
    await server.stop();
  }
});

function expectIndexedEdit(db: Database, body: string, baseHash: string, savedHash: string) {
  expect(
    db.query("SELECT hash, type, tags, confidence FROM notes WHERE id = 'shared-note'").get(),
  ).toEqual({ hash: savedHash, type: "decision", tags: '["revision"]', confidence: 0.75 });
  expect(db.query("SELECT body FROM notes_fts WHERE notes_fts MATCH 'revision'").get()).toEqual({
    body: body,
  });
  expect(db.query("SELECT target FROM note_links WHERE src_id = 'shared-note'").all()).toEqual([
    { target: "new-link" },
  ]);
  expect(
    db
      .query(
        "SELECT org_id, actor, member_id, run_id, op, before_hash, after_hash FROM note_writes",
      )
      .all(),
  ).toEqual([
    {
      org_id: homeOrg,
      actor: "remote-writer",
      member_id: null,
      run_id: null,
      op: "update",
      before_hash: baseHash,
      after_hash: savedHash,
    },
  ]);
}

async function expectPublishedEdit(server: Booted, saved: Buffer, savedHash: string) {
  const feedPath = "/federation/changes?since=0&limit=100";
  const feed = await fetch(`${server.base}${feedPath}`, {
    headers: headersFor(server, undefined, {
      origin: null,
      ...authorization("peer-a", "", "GET", feedPath),
    }),
  });
  expect(feed.status).toBe(200);
  const page = (await feed.json()) as { changes: { table: string; rowId: string }[] };
  expect(
    page.changes.filter((change) => change.table === "notes" && change.rowId === "shared-note"),
  ).toEqual([
    expect.objectContaining({
      op: "put",
      projectId: "shared",
      data: expect.objectContaining({ hash: savedHash, body: saved.toString() }),
    }),
  ]);
}

test("C2-federation-note [phase:2] [slice:federation] commits one edit for a base hash and records the peer actor", async () => {
  const { server, subscriber } = await fixture(true);
  let socket: Awaited<ReturnType<typeof openWs>> | undefined;
  try {
    socket = await openWs(server, `org:${homeOrg}`, subscriber);
    using db = new Database(join(server.home, "harness.db"));
    const file = join(server.home, "memory", sharedDisk);
    const before = readFileSync(file);
    const dirty = db.query(
      "SELECT op, project_id FROM fed_dirty WHERE table_name = 'notes' AND row_id = 'shared-note'",
    );
    expect(dirty.all()).toEqual([{ op: "put", project_id: "shared" }]);
    const edit = {
      noteId: "shared-note",
      memberId: "worker-a",
      baseHash: hash(before),
      meta: { type: "decision", tags: ["revision"], confidence: 0.75 },
    };
    const texts = ["# First revision\n\n[[new-link]]\n", "# Second revision\n\n[[new-link]]\n"];
    const responses = await Promise.all(
      texts.map(async (text) => ({
        text,
        response: await send(server, "peer-a", { ...edit, text }),
      })),
    );
    expect(responses.map(({ response }) => response.status).sort(), server.stderr()).toEqual([
      200, 409,
    ]);
    const winner = responses.find(({ response }) => response.status === 200);
    const loser = responses.find(({ response }) => response.status === 409);
    if (!winner || !loser) throw new Error("Missing federation edit outcomes");

    const saved = readFileSync(file);
    const savedHash = hash(saved);
    expect(saved.toString().endsWith(winner.text)).toBe(true);
    await expectResponse(winner.response, 200, { hash: savedHash });
    await expectResponse(loser.response, 409, conflict);
    expectIndexedEdit(db, winner.text, edit.baseHash, savedHash);
    expect(dirty.all()).toEqual([{ op: "put", project_id: "shared" }]);

    await expectResponse(
      await send(server, "peer-a", { ...edit, text: "Stale edit" }),
      409,
      conflict,
    );
    expect(db.query("SELECT disk FROM pending_note_updates").all()).toEqual([]);

    await expectPublishedEdit(server, saved, savedHash);
    expect(dirty.all()).toEqual([]);
    await until(() => socket?.frames.length, "post-commit memory event");
    expect(socket.frames).toEqual([{ type: "memory", orgId: homeOrg }]);
  } finally {
    socket?.close();
    await server.stop();
  }
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-federation-note-index-drift [phase:2] [slice:federation] requires the submitted hash to agree with the live file and index",
  async () => {
    const { server } = await fixture();
    try {
      using db = new Database(join(server.home, "harness.db"));
      const file = join(server.home, "memory", sharedDisk);
      const before = readFileSync(file, "utf8");
      const outside = before.replace("previousquill", "outside change");
      writeFileSync(file, outside);
      const indexed = db.query("SELECT hash FROM notes WHERE id = 'shared-note'");
      expect(indexed.get()).toEqual({ hash: hash(before) });
      await expectResponse(
        await send(server, "peer-a", {
          noteId: "shared-note",
          memberId: "worker-a",
          baseHash: hash(outside),
          text: "Overwrite outside edit",
        }),
        409,
        conflict,
      );
      expect(readFileSync(file, "utf8")).toBe(outside);
      expect(indexed.get()).toEqual({ hash: hash(before) });
      expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
      expect(db.query("SELECT disk FROM pending_note_updates").all()).toEqual([]);
    } finally {
      await server.stop();
    }
  },
);
