import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { NoteSummary, NoteView, NoteWriteFeedItem } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot, type Target } from "../kit/server";

const org = "019aa901-f7a1-7000-8000-000000000001";
const notes = "/api/orgs/home/memory/notes";
const writes = "/api/orgs/home/memory/writes";
const id = "editable";
const path = `${notes}/${id}`;
const tags = ["runbook", "revision"];
const stamp = "1970-01-01T00:00:00.001Z";
const oldText = "previousquill";
const newText = "revisedquill";
const secret = "fixtureeditbodysecret";
const redaction = "[REDACTED:bearer]";
const oldTarget = "old-target";
const newTarget = "new-target";
const filePath = `orgs/${org}/org/docs/${id}.md`;
const metadata =
  "custom:\n  details:\n    flags:\n      - one\n      - two\n    owner: maintainer\n";
const safeBody = `# Revised note\n\n${newText}\n[[${newTarget}]]\nAuthorization: ${redaction}\n`;

function seedMember(db: Database, role: "member" | "viewer") {
  const session = seedSession(db);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES (?, ?, 'human', ?, ?, ?, ?, 1)`,
    [session.userId, org, session.userId, role, role, role],
  );
  return session;
}

function sha256(bytes: Uint8Array | string): string {
  return new Bun.CryptoHasher("sha256").update(bytes).digest("hex");
}

function seedNote(db: Database, noteId: string, title: string, body: string, extra = "") {
  const disk = `orgs/${org}/org/docs/${noteId}.md`;
  const text = `---\nid: ${noteId}\ntype: fact\nscope: org\ntags: []\ncreated: "${stamp}"\nupdated: "${stamp}"\n${extra}---\n\n${body}`;
  const file = join(dirname(db.filename), "memory", disk);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, text, { mode: 0o600 });
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, type, title, tags, created, updated, hash, slug, title_key)
     VALUES (?, ?, 'org', ?, 'fact', ?, '[]', 1, 1, ?, ?, ?)`,
    [noteId, disk, org, title, sha256(text), noteId, title.toLowerCase()],
  );
  db.run(
    "INSERT INTO notes_fts (rowid, title, body, tags) SELECT seq, ?, ?, '' FROM notes WHERE id = ?",
    [title, body, noteId],
  );
}

function seed(db: Database) {
  db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, 'home', 'Home', 1)", [org]);
  seedNote(db, id, "Original note", `# Original note\n\n${oldText}\n[[${oldTarget}]]\n`, metadata);
  seedNote(db, oldTarget, "Old target", "# Old target\n");
  seedNote(db, newTarget, "New target", "# New target\n");
  db.run("INSERT INTO note_links (src_id, target) VALUES (?, ?)", [id, oldTarget]);
  return { writer: seedMember(db, "member"), viewer: seedMember(db, "viewer") };
}

function editBody(baseHash: string) {
  return {
    baseHash,
    body: safeBody.replace(redaction, `Bearer ${secret}`),
    type: "howto",
    tags,
  };
}

function search(writer: Api, query: string) {
  return writer.json<NoteSummary[]>("GET", `${notes}?${query}`);
}

function backlinks(writer: Api, target: string) {
  return writer.json<NoteSummary[]>("GET", `${notes}/${target}/backlinks`);
}

async function expectDenied(writer: Api, viewer: Api, file: string, before: Buffer) {
  const body = editBody(sha256(before));
  for (const [client, headers, error] of [
    [viewer, {}, "forbidden"],
    [writer, { origin: "https://foreign.test" }, "forbidden origin"],
  ] as const) {
    const denied = await client.call("PUT", path, { body, headers });
    expect(denied.status).toBe(403);
    expect(await denied.json()).toEqual({ error });
    expect(readFileSync(file).equals(before)).toBe(true);
    expect(await writer.json("GET", writes)).toEqual([]);
  }
}

async function expectSaved(writer: Api, file: string, initial: NoteView) {
  const body = editBody(initial.hash);
  const response = await writer.call("PUT", path, { body });
  expect(response.status).toBe(200);
  const { note, redacted } = (await response.json()) as { note: NoteView; redacted: boolean };
  const saved = readFileSync(file);
  const savedText = saved.toString();
  expect(redacted).toBe(true);
  expect(note).toMatchObject({
    id,
    path: filePath,
    canWrite: true,
    created: initial.created,
    type: body.type,
    tags,
    title: "Revised note",
    body: safeBody,
    hash: sha256(saved),
  });
  expect(note.hash).not.toBe(initial.hash);
  const frontmatter = savedText.split("\n---\n")[0]?.slice(4) ?? "";
  expect(Bun.YAML.parse(frontmatter)).toMatchObject({
    type: body.type,
    tags,
    custom: { details: { flags: ["one", "two"], owner: "maintainer" } },
  });
  expect(savedText.endsWith(safeBody)).toBe(true);
  expect(savedText).not.toContain(secret);
  expect(await writer.json("GET", path)).toEqual(note);
  return { note, saved };
}

async function expectIndexed(writer: Api, note: NoteView) {
  expect(await search(writer, `q=${oldText}`)).toEqual([]);
  expect(await search(writer, `q=${secret}`)).toEqual([]);
  const hits = await search(writer, `q=${newText}&type=howto&tag=revision`);
  expect(hits.map(({ id, hash }) => ({ id, hash }))).toEqual([{ id, hash: note.hash }]);
  expect(await backlinks(writer, oldTarget)).toEqual([]);
  expect((await backlinks(writer, newTarget)).map((note) => note.id)).toEqual([id]);
}

async function expectConflict(
  writer: Api,
  file: string,
  before: Buffer,
  saved: Buffer,
  note: NoteView,
) {
  const audit = await writer.json<NoteWriteFeedItem[]>("GET", writes);
  expect(audit).toHaveLength(1);
  expect(audit[0]).toMatchObject({
    noteId: id,
    path: filePath,
    op: "update",
    beforeHash: sha256(before),
    afterHash: note.hash,
    before: before.toString(),
    after: saved.toString(),
  });
  const stale = await writer.call("PUT", path, {
    body: { baseHash: sha256(before), body: "Overwrite with the stale hash" },
  });
  expect(stale.status).toBe(409);
  expect(await stale.json()).toEqual({ error: "conflict", hash: note.hash });
  expect(readFileSync(file).equals(saved)).toBe(true);
  expect(await writer.json("GET", writes)).toEqual(audit);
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
    throw new Error("Missing note edit fixtures");
  }
  return { server, sessions };
}

test("C2-memory-note-edit [phase:2] [slice:memory] persists an authorized edit once and updates search", async () => {
  const { server, sessions } = await fixture();
  try {
    const writer = api(server, sessions.writer);
    const viewer = api(server, sessions.viewer);
    const file = join(server.home, "memory", filePath);
    const before = readFileSync(file);
    const initial = await writer.json<NoteView>("GET", path);
    expect(initial).toMatchObject({ hash: sha256(before), canWrite: true });
    expect((await search(writer, `q=${oldText}`)).map((note) => note.id)).toEqual([id]);
    expect((await backlinks(writer, oldTarget)).map((note) => note.id)).toEqual([id]);
    await expectDenied(writer, viewer, file, before);
    const { note, saved } = await expectSaved(writer, file, initial);
    await expectIndexed(writer, note);
    await expectConflict(writer, file, before, saved, note);
  } finally {
    await server.stop();
  }
});

type PendingEdit = {
  disk: string;
  note_id: string;
  staged_id: string;
  before_size: number;
  payload: string;
  payload_hash: string;
  committed: number;
};

function siblingPath(file: string, stagedId: string): string {
  return join(dirname(file), `.note-replace-${stagedId}.tmp`);
}

async function interruptEdit() {
  const { server, sessions } = await fixture((db) => {
    db.exec(`CREATE TRIGGER reject_update_audit BEFORE INSERT ON note_writes
      WHEN NEW.op = 'update' BEGIN SELECT RAISE(ABORT, 'fixture audit failure'); END`);
  });
  try {
    const file = join(server.home, "memory", filePath);
    const before = readFileSync(file);
    const beforeHash = sha256(before);
    const writer = api(server, sessions.writer);
    const response = await writer.call("PUT", path, { body: editBody(beforeHash) });
    expect(response.status).toBe(500);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expect(db.query("SELECT hash FROM notes WHERE id = ?").get(id)).toEqual({ hash: beforeHash });
    expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
    const [row, ...others] = db.query<PendingEdit, []>("SELECT * FROM pending_note_updates").all();
    if (!row) throw new Error("Missing pending edit after fixture audit failure");
    expect(others).toEqual([]);
    expect(row).toMatchObject({
      disk: filePath,
      note_id: id,
      before_size: before.length,
      committed: 0,
    });
    expect(row.staged_id).toMatch(/^[a-f0-9]{32}$/);
    const saved = readFileSync(file);
    expect(saved.toString().endsWith(safeBody)).toBe(true);
    const sibling = readFileSync(siblingPath(file, row.staged_id));
    expect(sibling.equals(before)).toBe(true);
    const payload = JSON.parse(row.payload) as { audit: { id: string }; hash: string };
    expect(payload.hash).toBe(sha256(saved));
    expect(payload.audit.id).toMatch(/^[a-f0-9-]{36}$/);
    return { row, saved, sibling, beforeHash, auditId: payload.audit.id };
  } finally {
    await server.stop();
  }
}

function seedRecovery(db: Database, edit: Awaited<ReturnType<typeof interruptEdit>>) {
  const { row, saved, sibling } = edit;
  db.run(
    `INSERT INTO pending_note_updates
     (disk, note_id, staged_id, before_size, payload, payload_hash, committed)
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
  const file = join(dirname(db.filename), "memory", filePath);
  writeFileSync(file, saved, { mode: 0o600 });
  writeFileSync(siblingPath(file, row.staged_id), sibling, { mode: 0o600 });
}

async function passThroughBun(edit: Awaited<ReturnType<typeof interruptEdit>>) {
  const { server, sessions } = await fixture((db) => seedRecovery(db, edit), "ts");
  try {
    const writer = api(server, sessions.writer);
    const pending = { error: "conflict", message: "note edit is pending" };
    const read = await writer.call("GET", path);
    expect(read.status).toBe(409);
    expect(await read.json()).toEqual(pending);
    const write = await writer.call("PUT", path, { body: editBody(sha256(edit.saved)) });
    expect(write.status).toBe(409);
    expect(await write.json()).toEqual(pending);
    const file = join(server.home, "memory", filePath);
    const saved = readFileSync(file);
    const sibling = readFileSync(siblingPath(file, edit.row.staged_id));
    expect(saved).toEqual(edit.saved);
    expect(sibling).toEqual(edit.sibling);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const row = db.query<PendingEdit, []>("SELECT * FROM pending_note_updates").get();
    if (!row) throw new Error("Bun removed the pending Zig edit");
    expect(row).toEqual(edit.row);
    expect(db.query("SELECT hash FROM notes WHERE id = ?").get(id)).toEqual({
      hash: edit.beforeHash,
    });
    expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
    return { ...edit, row, saved, sibling };
  } finally {
    await server.stop();
  }
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-memory-note-edit-recovery [phase:2] [slice:memory] settles an interrupted edit on restart",
  async () => {
    const edit = await passThroughBun(await interruptEdit());
    const { server, sessions } = await fixture((db) => seedRecovery(db, edit));
    try {
      const writer = api(server, sessions.writer);
      const note = await writer.json<NoteView>("GET", path);
      expect(note).toMatchObject({ id, body: safeBody, hash: sha256(edit.saved) });
      await expectIndexed(writer, note);
      const audit = await writer.json<NoteWriteFeedItem[]>("GET", writes);
      expect(audit).toHaveLength(1);
      expect(audit[0]).toMatchObject({
        id: edit.auditId,
        noteId: id,
        path: filePath,
        op: "update",
        beforeHash: edit.beforeHash,
        afterHash: note.hash,
        before: edit.sibling.toString(),
        after: edit.saved.toString(),
      });
      const file = join(server.home, "memory", filePath);
      expect(readFileSync(file).equals(edit.saved)).toBe(true);
      expect(existsSync(siblingPath(file, edit.row.staged_id))).toBe(false);
      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      expect(db.query("SELECT id, op FROM note_writes").all()).toEqual([
        { id: edit.auditId, op: "update" },
      ]);
      expect(db.query("SELECT disk FROM pending_note_updates").all()).toEqual([]);
    } finally {
      await server.stop();
    }
  },
);
