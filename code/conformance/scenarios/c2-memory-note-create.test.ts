import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { NoteSummary, NoteView } from "../../src/shared/memory";
import { type Api, api, openWs, type Socket, until } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const homeOrg = "019aa901-f7a1-7000-8000-000000000001";
const foreignOrg = "019aa901-f7a1-7000-8000-000000000002";
const notes = "/api/orgs/home/memory/notes";
const bodySecret = "fixturevaultbodysecret";
const tagSecret = "fixturevaulttagsecret";
const lookup = "quillvaultbody";
const redaction = "[REDACTED:bearer]";
const safeBody = `# Create notes\n\n${lookup}\nAuthorization: ${redaction}\n`;
const input = {
  scope: "org",
  rel: "docs/create.md",
  type: "howto",
  tags: ["checkout", `Bearer ${tagSecret}`],
  body: safeBody.replace(redaction, `Bearer ${bodySecret}`),
};
const disk = `orgs/${homeOrg}/org/${input.rel}`;

function seedOrgs(db: Database): void {
  db.run(
    `INSERT INTO orgs (id, slug, name, created_at) VALUES
    (?, 'home', 'Home', 1), (?, 'foreign', 'Foreign', 1)`,
    [homeOrg, foreignOrg],
  );
}

function seedMember(
  db: Database,
  handle: string,
  { org = homeOrg, role = "member", admin = false } = {},
) {
  const session = seedSession(db, { admin });
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES (?, ?, 'human', ?, ?, ?, ?, 1)`,
    [session.userId, org, session.userId, handle, handle, role],
  );
  return session;
}

async function fixture<T>(seed: (db: Database) => T, envExtra: Record<string, string> = {}) {
  let state: { data: T } | undefined;
  const env = {
    ...envExtra,
    HOME: "",
    USERPROFILE: "",
    XDG_CONFIG_HOME: "",
    GIT_CONFIG_NOSYSTEM: "1",
  };
  const server = await boot({
    env,
    seed(db) {
      const localHome = join(dirname(db.filename), "user");
      mkdirSync(localHome, { mode: 0o700 });
      env.HOME = localHome;
      env.USERPROFILE = localHome;
      env.XDG_CONFIG_HOME = join(localHome, ".config");
      seedOrgs(db);
      state = { data: seed(db) };
    },
  });
  if (!state) {
    await server.stop();
    throw new Error("Missing memory fixtures");
  }
  return { server, data: state.data };
}

function inspectDb<T>(home: string, inspect: (db: Database) => T): T {
  const db = new Database(join(home, "harness.db"), { readonly: true });
  try {
    return inspect(db);
  } finally {
    db.close();
  }
}

function sha256(bytes: Uint8Array): string {
  return new Bun.CryptoHasher("sha256").update(bytes).digest("hex");
}

async function expectPostError(
  client: Api,
  body: unknown,
  status: number,
  expected?: { error: string; message?: string },
): Promise<void> {
  const response = await client.call("POST", notes, { body });
  expect(response.status).toBe(status);
  if (expected) expect(await response.json()).toEqual(expected);
}

async function expectCreated(writer: Api, home: string) {
  const created = await writer.call("POST", notes, { body: input });
  expect(created.status).toBe(201);
  const result = (await created.json()) as { note: NoteView; redacted: boolean };
  const { note } = result;
  expect(Object.keys(result).sort()).toEqual(["note", "redacted"]);
  expect(result.redacted).toBe(true);
  expect(note.id).toMatch(/^[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/);
  expect(new Date(note.created).toISOString()).toBe(note.created);
  const file = join(home, "memory", disk);
  const bytes = readFileSync(file);
  const text = bytes.toString();
  expect(note).toEqual({
    id: note.id,
    path: disk,
    scope: "org",
    orgId: homeOrg,
    projectId: null,
    memberId: null,
    type: "howto",
    title: "Create notes",
    tags: ["checkout", redaction],
    sourceAgent: "writer",
    confidence: 0.5,
    created: note.created,
    updated: note.created,
    hash: sha256(bytes),
    body: safeBody,
    canWrite: true,
  });
  expect(text.endsWith(safeBody)).toBe(true);
  expect(text).not.toContain(bodySecret);
  expect(text).not.toContain(tagSecret);
  expect(await writer.json("GET", `${notes}/${note.id}`)).toEqual(note);
  const search = await writer.json<NoteSummary[]>("GET", `${notes}?q=${lookup}&tag=checkout`);
  expect(search.map((hit) => ({ id: hit.id, hash: hit.hash }))).toEqual([
    { id: note.id, hash: note.hash },
  ]);
  for (const secret of [bodySecret, tagSecret]) {
    expect(await writer.json("GET", `${notes}?q=${secret}`)).toEqual([]);
  }
  return { note, bytes };
}

async function expectPersisted(writer: Api, home: string, note: NoteView, bytes: Uint8Array) {
  const file = join(home, "memory", disk);
  const text = new TextDecoder().decode(bytes);
  await expectPostError(writer, { ...input, body: "replacement" }, 409, {
    error: "exists",
    message: "note already exists",
  });
  expect(readFileSync(file).equals(bytes)).toBe(true);
  inspectDb(home, (db) => {
    const index = db
      .query<{ id: string; hash: string; tags: string }, [string]>(
        "SELECT id, hash, tags FROM notes WHERE disk = ?",
      )
      .get(disk);
    expect(index).toEqual({ id: note.id, hash: note.hash, tags: JSON.stringify(note.tags) });
    const writes = db
      .query(
        "SELECT note_id, org_id, op, actor, after_text, after_hash FROM note_writes WHERE disk = ?",
      )
      .all(disk);
    expect(writes).toEqual([
      {
        note_id: note.id,
        org_id: homeOrg,
        op: "create",
        actor: "writer",
        after_text: text,
        after_hash: note.hash,
      },
    ]);
  });
}

test("C2-memory-note-create [phase:2] [slice:memory] persists redacted content and nudges its org", async () => {
  const { server, data } = await fixture((db) => ({
    writer: seedMember(db, "writer"),
    stranger: seedMember(db, "stranger", { org: foreignOrg }),
    admin: seedMember(db, "admin", { admin: true }),
  }));
  const writer = api(server, data.writer);
  const sockets: Socket[] = [];
  try {
    const homeSocket = await openWs(server, `org:${homeOrg}`, data.writer);
    sockets.push(homeSocket);
    const foreignSocket = await openWs(server, `org:${foreignOrg}`, data.stranger);
    sockets.push(foreignSocket);
    const { note, bytes } = await expectCreated(writer, server.home);
    await expectPersisted(writer, server.home, note, bytes);
    await until(() => homeSocket.frames.length, "home memory nudge", 3000);
    expect(homeSocket.frames).toEqual([{ type: "memory", orgId: homeOrg }]);
    const global = await api(server, data.admin).call("POST", notes, {
      body: { ...input, scope: "global", rel: "shared.md", tags: [], body: "# Shared note\n" },
    });
    expect(global.status).toBe(201);
    expect(await global.json()).toMatchObject({
      note: { scope: "global", path: "global/shared.md", orgId: null },
      redacted: false,
    });
    await until(() => foreignSocket.frames.length, "foreign global memory nudge", 3000);
    expect(foreignSocket.frames).toEqual([{ type: "memory", orgId: foreignOrg }]);
  } finally {
    for (const socket of sockets) socket.close();
    await server.stop();
  }
});

test("C2-memory-note-create-policy [phase:2] [slice:memory] checks membership, write scope and path", async () => {
  const { server, data } = await fixture((db) => ({
    writer: seedMember(db, "writer"),
    viewer: seedMember(db, "viewer", { role: "viewer", admin: true }),
    stranger: seedMember(db, "stranger", { org: foreignOrg, admin: true }),
  }));
  try {
    const writer = api(server, data.writer);
    await expectPostError(api(server), input, 401);
    await expectPostError(api(server, data.stranger), input, 404, { error: "not_found" });
    await expectPostError(api(server, data.viewer), input, 403, { error: "forbidden" });
    await expectPostError(writer, { ...input, scope: "global" }, 403, {
      error: "forbidden",
      message: "not allowed to write this note",
    });
    await expectPostError(writer, { ...input, rel: "../outside.md" }, 400, {
      error: "invalid path",
    });
    await expectPostError(writer, { ...input, tags: [""] }, 400, { error: "invalid body" });
    expect(await writer.json("GET", notes)).toEqual([]);
  } finally {
    await server.stop();
  }
});

type Pending = {
  disk: string;
  note_id: string;
  audit_id: string;
  staged_id: string;
  expected_hash: string;
  expected_size: number;
  payload: string;
  payload_hash: string;
};

const changedRel = "docs/changed.md";
const partialRel = "docs/partial.md";
const changedText = "# Modified outside the server\n";
const partialText = "---\nid: ";

async function interruptedCreates() {
  const { server, data: writer } = await fixture((db) => {
    db.exec(`CREATE TRIGGER reject_create_audit BEFORE INSERT ON note_writes
      BEGIN SELECT RAISE(ABORT, 'fixture audit failure'); END`);
    return seedMember(db, "writer");
  });
  try {
    for (const rel of [input.rel, changedRel, partialRel]) {
      await expectPostError(api(server, writer), { ...input, rel }, 500);
    }
    return inspectDb(server.home, (db) => {
      expect(db.query("SELECT id FROM notes").all()).toEqual([]);
      expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
      const rows = db.query<Pending, []>("SELECT * FROM pending_note_creates ORDER BY disk").all();
      expect(rows.map((row) => row.disk)).toEqual([
        `orgs/${homeOrg}/org/${changedRel}`,
        disk,
        `orgs/${homeOrg}/org/${partialRel}`,
      ]);
      return rows.map((row) => {
        const bytes = readFileSync(join(server.home, "memory", row.disk));
        expect(bytes.length).toBe(row.expected_size);
        expect(sha256(bytes)).toBe(row.expected_hash);
        expect(row.payload).not.toContain(bodySecret);
        expect(row.payload).not.toContain(tagSecret);
        return { row, bytes };
      });
    });
  } finally {
    await server.stop();
  }
}

function stagedPath(home: string, row: Pending): string {
  return join(home, "memory", dirname(row.disk), `.note-${row.staged_id}.tmp`);
}

function seedRecovery(db: Database, pending: Awaited<ReturnType<typeof interruptedCreates>>) {
  const home = dirname(db.filename);
  for (const { row, bytes } of pending) {
    db.run(
      `INSERT INTO pending_note_creates
       (disk, note_id, audit_id, staged_id, expected_hash, expected_size, payload, payload_hash)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        row.disk,
        row.note_id,
        row.audit_id,
        row.staged_id,
        row.expected_hash,
        row.expected_size,
        row.payload,
        row.payload_hash,
      ],
    );
    const path = join(home, "memory", row.disk);
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    if (row.disk.endsWith(partialRel)) {
      writeFileSync(stagedPath(home, row), partialText, { mode: 0o600 });
    } else {
      writeFileSync(path, row.disk === disk ? bytes : changedText, { mode: 0o600 });
    }
  }
  return seedMember(db, "writer");
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-memory-note-create-recovery [phase:2] [slice:memory] commits published bytes on startup and preserves conflicts",
  async () => {
    const pending = await interruptedCreates();
    const [conflict, matching, partial] = pending;
    if (!conflict || !matching || !partial) throw new Error("Missing pending note fixtures");
    const { server, data: writer } = await fixture((db) => seedRecovery(db, pending));
    try {
      const client = api(server, writer);
      const stored = await client.json<NoteView>("GET", `${notes}/${matching.row.note_id}`);
      expect(stored).toMatchObject({
        id: matching.row.note_id,
        hash: matching.row.expected_hash,
        body: safeBody,
      });
      const search = await client.json<NoteSummary[]>("GET", `${notes}?q=${lookup}`);
      expect(search.map((note) => note.id)).toEqual([matching.row.note_id]);
      expect((await client.call("GET", `${notes}/${conflict.row.note_id}`)).status).toBe(404);
      const vault = join(server.home, "memory");
      expect(readFileSync(join(vault, disk))).toEqual(matching.bytes);
      expect(readFileSync(join(vault, conflict.row.disk), "utf8")).toBe(changedText);
      expect(existsSync(join(vault, partial.row.disk))).toBe(false);
      const partialFile = stagedPath(server.home, partial.row);
      expect(readFileSync(partialFile, "utf8")).toBe(partialText);
      inspectDb(server.home, (db) => {
        expect(db.query("SELECT * FROM pending_note_creates").all()).toEqual([conflict.row]);
        const writes = db
          .query("SELECT id, note_id, op, after_text, after_hash FROM note_writes")
          .all();
        expect(writes).toEqual([
          {
            id: matching.row.audit_id,
            note_id: matching.row.note_id,
            op: "create",
            after_text: matching.bytes.toString(),
            after_hash: matching.row.expected_hash,
          },
        ]);
      });
      const retry = await client.call("POST", notes, { body: { ...input, rel: partialRel } });
      expect(retry.status).toBe(201);
      expect(readFileSync(partialFile, "utf8")).toBe(partialText);
    } finally {
      await server.stop();
    }
  },
);

test("C2-memory-note-create-revoked [phase:2] [slice:memory] honors an admin revocation during classification", async () => {
  const received: string[] = [];
  let revoke: (() => void) | undefined;
  const classifier = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.method !== "POST" || new URL(request.url).pathname !== "/api/decide") {
        return new Response(null, { status: 404 });
      }
      const payload = (await request.json()) as { state: { text: string } };
      received.push(payload.state.text);
      revoke?.();
      return Response.json({
        model: "laya",
        answers: { type: { type: "choice", choice: "howto", probabilities: { howto: 1 } } },
      });
    },
  });
  try {
    const { server, data: admin } = await fixture(
      (db) => seedMember(db, "admin", { admin: true }),
      {
        OLLAYA_URL: classifier.url.origin,
      },
    );
    try {
      revoke = () => {
        using db = new Database(join(server.home, "harness.db"));
        db.run("UPDATE users SET instance_admin = 0 WHERE id = ?", [admin.userId]);
      };
      const client = api(server, admin);
      await expectPostError(client, { scope: "global", rel: "revoked.md", body: input.body }, 403, {
        error: "forbidden",
        message: "not allowed to write there",
      });
      expect(received).toEqual([safeBody.trim()]);
      expect(await client.json("GET", notes)).toEqual([]);
      expect(existsSync(join(server.home, "memory/global/revoked.md"))).toBe(false);
      inspectDb(server.home, (db) => {
        expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
        expect(db.query("SELECT disk FROM pending_note_creates").all()).toEqual([]);
      });
    } finally {
      await server.stop();
    }
  } finally {
    classifier.stop(true);
  }
});
