import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { NoteSummary, NoteView, NoteWriteFeedItem } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot, type Target } from "../kit/server";

const org = "019aa901-f7a1-7000-8000-000000000001";
const notes = "/api/orgs/home/memory/notes";
const writes = "/api/orgs/home/memory/writes";
const id = "disposable";
const path = `${notes}/${id}`;
const target = "reference";
const term = "disposablequill";
const secret = "fixturedeletebodysecret";
const authorization = `Bearer ${secret}`;
const disk = `orgs/${org}/org/docs/${id}.md`;
const stamp = "1970-01-01T00:00:00.001Z";
const before = noteText(
  id,
  `# Disposable\n\n${term}\n[[${target}]]\nAuthorization: ${authorization}\n`,
);
const safeBefore = before.replace(authorization, "[REDACTED:bearer]");

function noteText(noteId: string, body: string): string {
  return `---\nid: ${noteId}\ntype: fact\nscope: org\ntags: []\ncreated: "${stamp}"\nupdated: "${stamp}"\n---\n\n${body}`;
}

function sha256(text: string): string {
  return new Bun.CryptoHasher("sha256").update(text).digest("hex");
}

function seedMember(db: Database, role: "member" | "viewer") {
  const session = seedSession(db);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES (?, ?, 'human', ?, ?, ?, ?, 1)`,
    [session.userId, org, session.userId, role, role, role],
  );
  return session;
}

function seedNote(db: Database, noteId: string, title: string, text: string) {
  const file = join(dirname(db.filename), "memory", `orgs/${org}/org/docs/${noteId}.md`);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, text, { mode: 0o600 });
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, type, title, tags, created, updated, hash, slug, title_key)
     VALUES (?, ?, 'org', ?, 'fact', ?, '[]', 1, 1, ?, ?, ?)`,
    [
      noteId,
      `orgs/${org}/org/docs/${noteId}.md`,
      org,
      title,
      sha256(text),
      noteId,
      title.toLowerCase(),
    ],
  );
}

function seed(db: Database) {
  db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, 'home', 'Home', 1)", [org]);
  seedNote(db, id, "Disposable", before);
  seedNote(db, target, "Reference", noteText(target, "# Reference\n"));
  db.run(
    "INSERT INTO notes_fts (rowid, title, body, tags) SELECT seq, title, ?, '' FROM notes WHERE id = ?",
    [term, id],
  );
  db.run("INSERT INTO note_links (src_id, target) VALUES (?, ?)", [id, target]);
  return { writer: seedMember(db, "member"), viewer: seedMember(db, "viewer") };
}

async function fixture(seedExtra?: (db: Database) => void, target?: Target) {
  let sessions: ReturnType<typeof seed> | undefined;
  const env = { HOME: "", USERPROFILE: "", XDG_CONFIG_HOME: "", GIT_CONFIG_NOSYSTEM: "1" };
  const server = await boot({
    env,
    ...(target === undefined ? {} : { target }),
    seed(db) {
      env.HOME = join(dirname(db.filename), "user");
      env.USERPROFILE = env.HOME;
      env.XDG_CONFIG_HOME = join(env.HOME, ".config");
      mkdirSync(env.HOME, { mode: 0o700 });
      sessions = seed(db);
      seedExtra?.(db);
    },
  });
  if (!sessions) {
    await server.stop();
    throw new Error("Missing note delete fixtures");
  }
  return { server, sessions };
}

function search(client: Api) {
  return client.json<NoteSummary[]>("GET", `${notes}?q=${term}`);
}

function backlinks(client: Api) {
  return client.json<NoteSummary[]>("GET", `${notes}/${target}/backlinks`);
}

async function expectRejected(
  writer: Api,
  viewer: Api,
  anonymous: Api,
  file: string,
  hash: string,
) {
  const valid = `?baseHash=${hash}`;
  const stale = sha256(before.replace(term, "earlierquill"));
  for (const [client, query, headers, status, body] of [
    [anonymous, valid, {}, 401, { error: "unauthorized" }],
    [viewer, valid, {}, 403, { error: "forbidden" }],
    [writer, valid, { origin: "https://foreign.test" }, 403, { error: "forbidden origin" }],
    [writer, "", {}, 400, { error: "invalid query" }],
    [writer, "?baseHash=", {}, 400, { error: "invalid query" }],
    [
      writer,
      `?baseHash=${stale}`,
      {},
      409,
      { error: "conflict", message: "note changed since it was read" },
    ],
  ] as const) {
    const response = await client.call("DELETE", `${path}${query}`, { headers });
    expect(response.status).toBe(status);
    expect(await response.json()).toEqual(body);
    expect(readFileSync(file, "utf8")).toBe(before);
    expect(await writer.json("GET", writes)).toEqual([]);
  }
  expect((await search(writer)).map((note) => note.id)).toEqual([id]);
  expect((await backlinks(writer)).map((note) => note.id)).toEqual([id]);
}

async function expectAudit(writer: Api, db: Database, auditId?: string) {
  const rows = await writer.json<NoteWriteFeedItem[]>("GET", writes);
  expect(rows).toEqual([
    {
      id: auditId ?? expect.any(String),
      noteId: id,
      path: disk,
      op: "delete",
      actor: "member",
      runId: null,
      at: expect.any(Number),
      beforeHash: sha256(before),
      afterHash: null,
      before: safeBefore,
      after: null,
      canRevert: true,
    },
  ]);
  expect(db.query("SELECT id, before_text, after_text FROM note_writes").all()).toEqual([
    { id: rows[0]?.id, before_text: safeBefore, after_text: null },
  ]);
}

function noteIndex(db: Database) {
  return db
    .query<{ seq: number; hash: string }, [string]>("SELECT seq, hash FROM notes WHERE id = ?")
    .get(id);
}

function ftsRow(db: Database, seq: number) {
  return db.query("SELECT rowid, body FROM notes_fts WHERE rowid = ?").get(seq);
}

async function expectRemoved(writer: Api, db: Database, file: string, seq: number) {
  expect(existsSync(file)).toBe(false);
  expect(noteIndex(db)).toBeNull();
  expect(ftsRow(db, seq)).toBeNull();
  expect(db.query("SELECT target FROM note_links WHERE src_id = ?").all(id)).toEqual([]);
  expect(await search(writer)).toEqual([]);
  expect(await backlinks(writer)).toEqual([]);
}

test("C2-memory-note-delete [phase:2] [slice:memory] removes the vault note and indexes and records one redacted audit", async () => {
  const { server, sessions } = await fixture();
  try {
    const writer = api(server, sessions.writer);
    const file = join(server.home, "memory", disk);
    const note = await writer.json<NoteView>("GET", path);
    expect(note).toMatchObject({ id, path: disk, hash: sha256(before), canWrite: true });
    await expectRejected(writer, api(server, sessions.viewer), api(server), file, note.hash);

    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const indexed = noteIndex(db);
    if (!indexed) throw new Error("Missing indexed note before deletion");
    const remove = `${path}?baseHash=${note.hash}`;
    const deleted = await writer.call("DELETE", remove);
    expect(deleted.status).toBe(200);
    expect(await deleted.json()).toEqual({ ok: true });
    await expectRemoved(writer, db, file, indexed.seq);

    for (const [method, url] of [
      ["GET", path],
      ["DELETE", remove],
    ] as const) {
      const missing = await writer.call(method, url);
      expect(missing.status).toBe(404);
      expect(await missing.json()).toEqual({ error: "not_found", message: "note not found" });
    }
    await expectAudit(writer, db);
  } finally {
    await server.stop();
  }
});

type PendingDelete = {
  disk: string;
  note_id: string;
  staged_id: string;
  before_size: number;
  payload: string;
  payload_hash: string;
  committed: number;
};

function pendingDeletes(db: Database) {
  return db.query<PendingDelete, []>("SELECT * FROM pending_note_updates").all();
}

function siblingPath(file: string, stagedId: string): string {
  return join(dirname(file), `.note-replace-${stagedId}.tmp`);
}

function expectPending(db: Database, file: string, row: PendingDelete, sibling: Buffer) {
  expect(existsSync(file)).toBe(false);
  expect(readFileSync(siblingPath(file, row.staged_id)).equals(sibling)).toBe(true);
  const indexed = noteIndex(db);
  if (!indexed) throw new Error("Pending deletion removed its indexed note before audit commit");
  expect(indexed.hash).toBe(sha256(before));
  expect(ftsRow(db, indexed.seq)).toEqual({ rowid: indexed.seq, body: term });
  expect(db.query("SELECT target FROM note_links WHERE src_id = ?").all(id)).toEqual([{ target }]);
  expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
  expect(pendingDeletes(db)).toEqual([row]);
}

async function interruptDelete() {
  const { server, sessions } = await fixture((db) => {
    db.exec(`CREATE TRIGGER reject_delete_audit BEFORE INSERT ON note_writes
      WHEN NEW.op = 'delete' BEGIN SELECT RAISE(ABORT, 'fixture audit failure'); END`);
  });
  try {
    const file = join(server.home, "memory", disk);
    const original = readFileSync(file);
    const writer = api(server, sessions.writer);
    const deleteUrl = `${path}?baseHash=${sha256(before)}`;
    const response = await writer.call("DELETE", deleteUrl);
    expect(response.status).toBe(500);
    for (const [method, url] of [
      ["GET", path],
      ["DELETE", deleteUrl],
    ] as const) {
      const pending = await writer.call(method, url);
      expect(pending.status).toBe(409);
      expect(await pending.json()).toEqual({
        error: "conflict",
        message: "note deletion is pending",
      });
    }
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const [row] = pendingDeletes(db);
    if (!row) throw new Error("Missing pending deletion after fixture audit failure");
    expect(row).toMatchObject({ disk, note_id: id, before_size: original.length, committed: 0 });
    expect(row.staged_id).toMatch(/^[a-f0-9]{32}$/);
    const payload = JSON.parse(row.payload) as { delete: { audit: { id: string } } };
    expect(payload.delete).toMatchObject({ id, disk, base_hash: sha256(before) });
    expect(payload.delete.audit.id).toMatch(/^[a-f0-9-]{36}$/);
    expectPending(db, file, row, original);
    return {
      row,
      sibling: readFileSync(siblingPath(file, row.staged_id)),
      auditId: payload.delete.audit.id,
    };
  } finally {
    await server.stop();
  }
}

function seedRecovery(
  db: Database,
  { row, sibling }: Awaited<ReturnType<typeof interruptDelete>>,
  outsideEdit?: string,
) {
  db.run(
    `INSERT INTO pending_note_updates (disk, note_id, staged_id, before_size, payload, payload_hash, committed)
     VALUES (?, ?, ?, ?, ?, ?, ?)`,
    [
      row.disk,
      row.note_id,
      row.staged_id,
      row.before_size,
      row.payload,
      row.payload_hash,
      row.committed,
    ],
  );
  const file = join(dirname(db.filename), "memory", disk);
  if (outsideEdit === undefined) {
    unlinkSync(file);
    writeFileSync(siblingPath(file, row.staged_id), sibling, { mode: 0o600 });
  } else {
    writeFileSync(file, outsideEdit, { mode: 0o600 });
  }
  const indexed = noteIndex(db);
  if (!indexed) throw new Error("Missing note index in restart seed");
  return indexed.seq;
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-memory-note-delete-recovery [phase:2] [slice:memory] drops an unpublished deletion without replacing an outside edit",
  async () => {
    const interrupted = await interruptDelete();
    const outsideEdit = "# Outside editor saved newer bytes\n";
    const { server } = await fixture((db) => seedRecovery(db, interrupted, outsideEdit));
    try {
      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      expect(pendingDeletes(db)).toEqual([]);
      expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
      expect(noteIndex(db)?.hash).toBe(sha256(before));
      expect(readFileSync(join(server.home, "memory", disk), "utf8")).toBe(outsideEdit);
    } finally {
      await server.stop();
    }
  },
);

async function passThroughBun(deletion: Awaited<ReturnType<typeof interruptDelete>>) {
  const { server, sessions } = await fixture((db) => seedRecovery(db, deletion), "ts");
  try {
    const writer = api(server, sessions.writer);
    for (const [method, url] of [
      ["GET", path],
      ["DELETE", `${path}?baseHash=${sha256(before)}`],
    ] as const) {
      const pending = await writer.call(method, url);
      expect(pending.status).toBe(409);
      expect(await pending.json()).toEqual({
        error: "conflict",
        message: "note deletion is pending",
      });
    }
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expectPending(db, join(server.home, "memory", disk), deletion.row, deletion.sibling);
  } finally {
    await server.stop();
  }
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-memory-note-delete-recovery [phase:2] [slice:memory] settles an interrupted deletion on restart",
  async () => {
    const deletion = await interruptDelete();
    await passThroughBun(deletion);
    let seq = 0;
    const { server, sessions } = await fixture((db) => {
      seq = seedRecovery(db, deletion);
    });
    try {
      const writer = api(server, sessions.writer);
      const missing = await writer.call("GET", path);
      expect(missing.status).toBe(404);
      expect(await missing.json()).toEqual({ error: "not_found", message: "note not found" });
      const file = join(server.home, "memory", disk);
      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      await expectRemoved(writer, db, file, seq);
      await expectAudit(writer, db, deletion.auditId);
      expect(existsSync(siblingPath(file, deletion.row.staged_id))).toBe(false);
      expect(pendingDeletes(db)).toEqual([]);
    } finally {
      await server.stop();
    }
  },
);
