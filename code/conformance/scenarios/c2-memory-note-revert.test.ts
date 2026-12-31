import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { NoteSummary, NoteView, NoteWriteFeedItem } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const org = "019aa901-f7a1-7000-8000-000000000001";
const foreign = "019aa901-f7a1-7000-8000-000000000002";
const notes = "/api/orgs/home/memory/notes";
const writes = "/api/orgs/home/memory/writes";
const id = "reversible";
const path = `${notes}/${id}`;
const originalTarget = "original-target";
const revisedTarget = "revised-target";
const stamp = "2024-01-02T03:04:05.678Z";
const originalTags = ["runbook", "baseline"];
const originalBody = `# Original note\n\noriginalquill\n[[${originalTarget}]]\n`;
const revisedBody = `# Revised note\n\nrevisedquill\n[[${revisedTarget}]]\n`;
const disk = `orgs/${org}/org/docs/${id}.md`;

type WriteResponse = { note: NoteView; redacted: boolean };

function sha256(text: string): string {
  return new Bun.CryptoHasher("sha256").update(text).digest("hex");
}

function seedNote(db: Database, noteId: string, title: string, body: string, tags: string[]) {
  const relative = `orgs/${org}/org/docs/${noteId}.md`;
  const yamlTags = tags.length
    ? `tags:\n${tags.map((tag) => `  - ${tag}\n`).join("")}`
    : "tags: []\n";
  const bytes = `---\nid: ${noteId}\ntype: fact\nscope: org\n${yamlTags}created: "${stamp}"\nupdated: "${stamp}"\n---\n\n${body}`;
  const file = join(dirname(db.filename), "memory", relative);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, bytes, { mode: 0o600 });
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, type, title, tags, created, updated, hash, slug, title_key)
     VALUES (?, ?, 'org', ?, 'fact', ?, ?, ?, ?, ?, ?, ?)`,
    [
      noteId,
      relative,
      org,
      title,
      JSON.stringify(tags),
      Date.parse(stamp),
      Date.parse(stamp),
      sha256(bytes),
      noteId,
      title.toLowerCase(),
    ],
  );
  db.run(
    "INSERT INTO notes_fts (rowid, title, body, tags) SELECT seq, ?, ?, ? FROM notes WHERE id = ?",
    [title, body, tags.join(" "), noteId],
  );
}

function seedMember(db: Database, orgId: string, userId: string, role: "member" | "viewer") {
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES (?, ?, 'human', ?, ?, ?, ?, 1)`,
    [`${orgId}:${userId}`, orgId, userId, role, role, role],
  );
}

async function fixture(
  options: { withoutOriginal?: boolean; seedExtra?: (db: Database) => void } = {},
) {
  const env = {
    HOME: "",
    USERPROFILE: "",
    XDG_CONFIG_HOME: "",
    GIT_CONFIG_NOSYSTEM: "1",
    OLLAYA_URL: "",
  };
  let writer: ReturnType<typeof seedSession> | undefined;
  let viewer: ReturnType<typeof seedSession> | undefined;
  const server = await boot({
    env,
    seed(db) {
      env.HOME = join(dirname(db.filename), "user");
      env.USERPROFILE = env.HOME;
      env.XDG_CONFIG_HOME = join(env.HOME, ".config");
      mkdirSync(env.HOME, { mode: 0o700 });
      db.run(
        "INSERT INTO orgs (id, slug, name, created_at) VALUES (?, 'home', 'Home', 1), (?, 'away', 'Away', 1)",
        [org, foreign],
      );
      writer = seedSession(db);
      viewer = seedSession(db);
      seedMember(db, org, writer.userId, "member");
      seedMember(db, foreign, writer.userId, "member");
      seedMember(db, org, viewer.userId, "viewer");
      seedNote(db, originalTarget, "Original target", "# Original target\n", []);
      seedNote(db, revisedTarget, "Revised target", "# Revised target\n", []);
      if (!options.withoutOriginal) {
        seedNote(db, id, "Original note", originalBody, originalTags);
        db.run("INSERT INTO note_links (src_id, target) VALUES (?, ?)", [id, originalTarget]);
      }
      options.seedExtra?.(db);
    },
  });
  if (!writer || !viewer) {
    await server.stop();
    throw new Error("Missing revert session fixtures");
  }
  return {
    server,
    writer: api(server, writer),
    viewer: api(server, viewer),
    file: join(server.home, "memory", disk),
  };
}

function feed(client: Api) {
  return client.json<NoteWriteFeedItem[]>("GET", writes);
}

async function sourceWrite(client: Api, noteId: string, op: NoteWriteFeedItem["op"]) {
  const rows = await feed(client);
  const target = rows.find((row) => row.noteId === noteId && row.op === op);
  if (!target) throw new Error(`Missing ${op} audit for ${noteId}`);
  expect(target.canRevert).toBe(true);
  return target;
}

async function revert(client: Api, write: NoteWriteFeedItem): Promise<WriteResponse> {
  const response = await client.call("POST", `${writes}/${write.id}/revert`);
  expect(response.status).toBe(200);
  return (await response.json()) as WriteResponse;
}

async function expectRevertAudit(client: Api, source: NoteWriteFeedItem, auditId?: string) {
  const rows = await feed(client);
  expect(rows).toHaveLength(2);
  expect(rows).toContainEqual(source);
  expect(rows.filter((row) => row.op === "revert")).toEqual([
    {
      id: auditId ?? expect.any(String),
      noteId: source.noteId,
      path: source.path,
      op: "revert",
      actor: "member",
      runId: null,
      at: expect.any(Number),
      beforeHash: source.afterHash,
      afterHash: source.beforeHash,
      before: source.after,
      after: source.before,
      canRevert: true,
    },
  ]);
}

async function searchIds(client: Api, query: string) {
  const rows = await client.json<NoteSummary[]>("GET", `${notes}?${query}`);
  return rows.map((row) => row.id);
}

async function backlinkIds(client: Api, target: string) {
  const rows = await client.json<NoteSummary[]>("GET", `${notes}/${target}/backlinks`);
  return rows.map((row) => row.id);
}

async function expectOriginal(
  client: Api,
  file: string,
  original: Buffer,
  restored: WriteResponse,
) {
  expect(readFileSync(file).equals(original)).toBe(true);
  expect(restored).toMatchObject({
    note: {
      id,
      path: disk,
      type: "fact",
      title: "Original note",
      body: originalBody,
      tags: originalTags,
      created: stamp,
      updated: stamp,
      hash: sha256(original.toString()),
      canWrite: true,
    },
    redacted: false,
  });
  expect(await client.json("GET", path)).toEqual(restored.note);
  expect(await searchIds(client, "q=originalquill&type=fact&tag=baseline")).toEqual([id]);
  expect(await backlinkIds(client, originalTarget)).toEqual([id]);
}

test("C2-memory-note-revert-create [phase:2] [slice:memory] removes the created note and indexes", async () => {
  const { server, writer } = await fixture();
  try {
    const { note } = await writer.json<WriteResponse>("POST", notes, {
      body: {
        scope: "org",
        rel: "docs/new-note.md",
        type: "fact",
        tags: ["runbook"],
        body: `# New note\n\ncreatedquill\n[[${originalTarget}]]\n`,
      },
    });
    const file = join(server.home, "memory", note.path);
    expect(existsSync(file)).toBe(true);
    expect(await searchIds(writer, "q=createdquill")).toEqual([note.id]);
    expect(await backlinkIds(writer, originalTarget)).toContain(note.id);
    const source = await sourceWrite(writer, note.id, "create");

    expect(await revert(writer, source)).toEqual({ note, redacted: false });
    expect(existsSync(file)).toBe(false);
    expect((await writer.call("GET", `${notes}/${note.id}`)).status).toBe(404);
    expect(await searchIds(writer, "q=createdquill")).toEqual([]);
    expect(await backlinkIds(writer, originalTarget)).toEqual([id]);
    await expectRevertAudit(writer, source);
  } finally {
    await server.stop();
  }
});

test("C2-memory-note-revert-edit [phase:2] [slice:memory] restores bytes, tags and indexes after write checks", async () => {
  const { server, writer, viewer, file } = await fixture();
  try {
    const original = readFileSync(file);
    const { note } = await writer.json<WriteResponse>("PUT", path, {
      body: {
        baseHash: sha256(original.toString()),
        body: revisedBody,
        type: "howto",
        tags: ["revision"],
      },
    });
    const edited = readFileSync(file);
    const source = await sourceWrite(writer, id, "update");
    const route = `${writes}/${source.id}/revert`;
    for (const [client, endpoint, headers, status, body] of [
      [viewer, route, {}, 403, { error: "forbidden" }],
      [writer, route, { origin: "https://foreign.test" }, 403, { error: "forbidden origin" }],
      [
        writer,
        `/api/orgs/away/memory/writes/${source.id}/revert`,
        {},
        404,
        { error: "not_found", message: "write not found" },
      ],
    ] as const) {
      const response = await client.call("POST", endpoint, { headers });
      expect(response.status).toBe(status);
      expect(await response.json()).toEqual(body);
      expect(readFileSync(file)).toEqual(edited);
      expect(await writer.json("GET", path)).toEqual(note);
      expect(await feed(writer)).toEqual([source]);
    }
    expect(await searchIds(writer, "q=revisedquill&type=howto&tag=revision")).toEqual([id]);
    expect(await backlinkIds(writer, revisedTarget)).toEqual([id]);

    await expectOriginal(writer, file, original, await revert(writer, source));
    expect(await searchIds(writer, "q=revisedquill")).toEqual([]);
    expect(await backlinkIds(writer, revisedTarget)).toEqual([]);
    await expectRevertAudit(writer, source);

    const audit = await feed(writer);
    const stale = await writer.call("POST", route);
    expect(stale.status).toBe(409);
    expect(await stale.json()).toEqual({
      error: "conflict",
      message: "note changed since that write",
    });
    expect(readFileSync(file).equals(original)).toBe(true);
    expect(await searchIds(writer, "q=originalquill&type=fact&tag=baseline")).toEqual([id]);
    expect(await backlinkIds(writer, originalTarget)).toEqual([id]);
    expect(await feed(writer)).toEqual(audit);
  } finally {
    await server.stop();
  }
});

test("C2-memory-note-revert-delete [phase:2] [slice:memory] restores the same note ID and file", async () => {
  const { server, writer, file } = await fixture();
  try {
    const original = readFileSync(file);
    const initial = await writer.json<NoteView>("GET", path);
    expect(await writer.json("DELETE", `${path}?baseHash=${initial.hash}`)).toEqual({ ok: true });
    expect(existsSync(file)).toBe(false);
    expect((await writer.call("GET", path)).status).toBe(404);
    expect(await searchIds(writer, "q=originalquill")).toEqual([]);
    expect(await backlinkIds(writer, originalTarget)).toEqual([]);
    const source = await sourceWrite(writer, id, "delete");

    const restored = await revert(writer, source);
    expect(restored.note).toEqual(initial);
    await expectOriginal(writer, file, original, restored);
    await expectRevertAudit(writer, source);
  } finally {
    await server.stop();
  }
});

type JournalRow = {
  disk: string;
  note_id: string;
  audit_id: string;
  staged_id: string;
  expected_hash: string;
  expected_size: number;
  payload: string;
  payload_hash: string;
};

type AuditRow = Record<string, string | number | null>;

async function interruptRestore() {
  const { server, writer, file } = await fixture({
    seedExtra(db) {
      db.exec(`CREATE TRIGGER reject_revert_audit BEFORE INSERT ON note_writes WHEN NEW.op = 'revert'
        BEGIN SELECT RAISE(ABORT, 'fixture audit failure'); END`);
    },
  });
  try {
    const original = readFileSync(file);
    const hash = sha256(original.toString());
    expect(await writer.json("DELETE", `${path}?baseHash=${hash}`)).toEqual({ ok: true });
    const source = await sourceWrite(writer, id, "delete");
    const result = await writer.call("POST", `${writes}/${source.id}/revert`);
    expect(result.status).toBe(500);
    const bytes = readFileSync(file);
    expect(bytes).toEqual(original);
    expect(await feed(writer)).toEqual([source]);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expect(db.query("SELECT id FROM notes WHERE id = ?").get(id)).toBeNull();
    const [journal, ...others] = db
      .query<JournalRow, []>("SELECT * FROM pending_note_creates")
      .all();
    const [deletion, ...audits] = db.query<AuditRow, []>("SELECT * FROM note_writes").all();
    if (!journal || !deletion) throw new Error("Missing interrupted restore fixture");
    expect(others).toEqual([]);
    expect(audits).toEqual([]);
    expect(deletion).toMatchObject({ id: source.id, note_id: id, op: "delete" });
    expect(journal).toMatchObject({
      disk,
      note_id: id,
      expected_hash: hash,
      expected_size: bytes.length,
    });
    expect(journal.audit_id).toMatch(/^[a-f0-9-]{36}$/);
    expect(journal.audit_id).not.toBe(source.id);
    return { bytes, source, journal, deletion };
  } finally {
    await server.stop();
  }
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-memory-note-revert-recovery [phase:2] [slice:memory] finishes a published restore once on restart",
  async () => {
    const { bytes, source, journal, deletion } = await interruptRestore();
    const { server, writer, file } = await fixture({
      withoutOriginal: true,
      seedExtra(db) {
        db.query(`INSERT INTO pending_note_creates
          (disk, note_id, audit_id, staged_id, expected_hash, expected_size, payload, payload_hash)
          VALUES ($disk, $note_id, $audit_id, $staged_id, $expected_hash, $expected_size, $payload, $payload_hash)`).run(
          { ...journal },
        );
        db.query(`INSERT INTO note_writes
          (id, note_id, disk, org_id, op, actor, member_id, run_id, before_text, after_text, before_hash, after_hash, at)
          VALUES ($id, $note_id, $disk, $org_id, $op, $actor, $member_id, $run_id, $before_text, $after_text, $before_hash, $after_hash, $at)`).run(
          { ...deletion },
        );
        writeFileSync(join(dirname(db.filename), "memory", disk), bytes, { mode: 0o600 });
      },
    });
    try {
      const note = await writer.json<NoteView>("GET", path);
      await expectOriginal(writer, file, bytes, { note, redacted: false });
      await expectRevertAudit(writer, source, journal.audit_id);
      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      expect(db.query("SELECT disk FROM pending_note_creates").all()).toEqual([]);
      expect(db.query("SELECT id FROM note_writes WHERE op = 'revert'").all()).toEqual([
        { id: journal.audit_id },
      ]);
    } finally {
      await server.stop();
    }
  },
);
