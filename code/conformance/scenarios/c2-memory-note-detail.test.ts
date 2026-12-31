import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdirSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { NoteSummary, NoteView } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const stamp = "1970-01-01T00:00:00.001Z";
const notes = "/api/orgs/home/memory/notes";

function seedIdentity(db: Database, org: string, role: "member" | "viewer", admin = false) {
  const who = seedSession(db, { admin });
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    [who.userId, org, who.userId, who.userId, org, role],
  );
  return who;
}

type Fixture = {
  id: string;
  path: string;
  scope: NoteSummary["scope"];
  orgId?: string;
  projectId?: string;
  memberId?: string;
  title?: string;
  body?: string;
  updated?: number;
};

function seedNote(db: Database, fixture: Fixture, content?: string): NoteSummary {
  const { id, path, scope, orgId = null, projectId = null, memberId = null, title = id } = fixture;
  const updated = new Date(fixture.updated ?? 1).toISOString();
  const body = fixture.body ?? `# ${title}\n`;
  const text =
    content ??
    `---\r\nid: ${id}\r\ntype: fact\r\nscope: ${scope}\r\ntags: []\r\ncreated: "${stamp}"\r\nupdated: "${updated}"\r\n---\r\n\r\n${body}`;
  if (content === undefined) {
    const file = join(dirname(db.filename), "memory", path);
    mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
    writeFileSync(file, text, { mode: 0o600 });
  }
  const hash = new Bun.CryptoHasher("sha256").update(text).digest("hex");
  const slug = path.split("/").at(-1)?.slice(0, -3);
  if (!slug) throw new Error("Missing note slug");
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, project_id, member_id, type, title, tags,
        created, updated, hash, slug, title_key)
      VALUES (?, ?, ?, ?, ?, ?, 'fact', ?, '[]', 1, ?, ?, ?, ?)`,
    [
      id,
      path,
      scope,
      orgId,
      projectId,
      memberId,
      title,
      fixture.updated ?? 1,
      hash,
      slug,
      title.toLowerCase(),
    ],
  );
  return {
    id,
    path,
    scope,
    orgId,
    projectId,
    memberId,
    type: "fact",
    title,
    tags: [],
    sourceAgent: "outside",
    confidence: 1,
    created: stamp,
    updated,
    hash,
  };
}

function seedOrgs(db: Database): void {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('owned', 'home', 'OWN', 'Owned', 1), ('foreign-project', 'foreign', 'FOR', 'Foreign', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('foreign-grant', 'foreign-project', 'home', 'read', 'foreign', 1);
  `);
}

async function expectNoteNotFound(client: Api, url: string): Promise<void> {
  const response = await client.call("GET", url);
  expect(response.status).toBe(404);
  expect(await response.json()).toEqual({ error: "not_found", message: "note not found" });
}

function seedDetail(db: Database) {
  seedOrgs(db);
  const viewer = seedIdentity(db, "home", "viewer");
  const member = seedIdentity(db, "home", "member");
  const admin = seedIdentity(db, "home", "member", true);
  const adminViewer = seedIdentity(db, "home", "viewer", true);
  const stranger = seedIdentity(db, "foreign", "member", true);
  const project = seedNote(db, {
    id: "guide",
    path: "orgs/home/projects/owned/docs/guide.md",
    scope: "project",
    orgId: "home",
    projectId: "owned",
    title: "Café guide",
    body: "# Café guide\r\n\r\nbearer fixture-secret-123\r\n",
  });
  seedNote(db, { id: "global", path: "global/shared.md", scope: "global" });
  seedNote(db, {
    id: "agent",
    path: "orgs/home/agents/assistant/private.md",
    scope: "agent",
    orgId: "home",
    memberId: "assistant",
  });
  seedNote(db, {
    id: "foreign",
    path: "orgs/foreign/projects/foreign-project/foreign.md",
    scope: "project",
    orgId: "foreign",
    projectId: "foreign-project",
  });
  return { viewer, member, admin, adminViewer, stranger, project };
}

test("C2-memory-note-detail [phase:2] [slice:memory] serves the vault body with role and scope", async () => {
  let seeded: ReturnType<typeof seedDetail> | undefined;
  const server = await boot({
    seed(db) {
      seeded = seedDetail(db);
    },
  });
  if (!seeded) throw new Error("Missing detail fixtures");
  const { viewer, member, admin, adminViewer, stranger, project } = seeded;
  const expectedBody = "# Café guide\r\n\r\n[REDACTED:bearer]\r\n";
  const reader = api(server, viewer);
  const writer = api(server, member);
  try {
    expect((await api(server).call("GET", `${notes}/guide`)).status).toBe(401);
    const denied = await api(server, stranger).call("GET", `${notes}/global`);
    expect(denied.status).toBe(404);
    expect(await denied.json()).toEqual({ error: "not_found" });
    expect(await reader.json<NoteView>("GET", `${notes}/%67uide`)).toEqual({
      ...project,
      body: expectedBody,
      canWrite: false,
    });
    expect((await writer.json<NoteView>("GET", `${notes}/guide`)).canWrite).toBe(true);
    expect((await writer.json<NoteView>("GET", `${notes}/agent`)).canWrite).toBe(true);
    expect((await writer.json<NoteView>("GET", `${notes}/global`)).canWrite).toBe(false);
    expect((await api(server, admin).json<NoteView>("GET", `${notes}/global`)).canWrite).toBe(true);
    expect((await api(server, adminViewer).json<NoteView>("GET", `${notes}/global`)).canWrite).toBe(
      false,
    );
    await expectNoteNotFound(reader, `${notes}/foreign`);
    await expectNoteNotFound(reader, `${notes}/absent`);
  } finally {
    await server.stop();
  }
});

function seedLinks(db: Database): NoteSummary[] {
  const local = { scope: "org", orgId: "home" } as const;
  seedNote(db, { ...local, id: "target", path: "orgs/home/org/a_b/guide.md", title: "Café guide" });
  seedNote(db, { ...local, id: "other", path: "orgs/home/org/a-b/guide.md", title: "Café guide" });
  seedNote(db, { ...local, id: "local-other", path: "orgs/home/org/a-b/source.md", updated: 9 });
  const targetSource = seedNote(db, {
    ...local,
    id: "local-target",
    path: "orgs/home/org/a_b/source.md",
    updated: 5,
  });
  const global = seedNote(db, {
    id: "global",
    path: "global/source.md",
    scope: "global",
    updated: 6,
  });
  const org = seedNote(db, {
    ...local,
    id: "local",
    path: "orgs/home/org/a_b/local.md",
    updated: 4,
  });
  seedNote(db, {
    id: "foreign",
    path: "orgs/foreign/org/foreign.md",
    scope: "org",
    orgId: "foreign",
    updated: 11,
  });
  seedNote(db, {
    id: "unowned",
    path: "orgs/home/projects/foreign-project/source.md",
    scope: "project",
    orgId: "home",
    projectId: "foreign-project",
    updated: 10,
  });
  db.exec(`
    INSERT INTO note_links (src_id, target) VALUES ('target', 'guide'),
      ('local-other', 'guide'), ('local-target', 'café guide'), ('local-target', 'guide'),
      ('global', 'guide'), ('local', 'guide'), ('foreign', 'guide'), ('unowned', 'guide');
  `);
  return [global, targetSource, org];
}

test("C2-memory-note-backlinks [phase:2] [slice:memory] resolves and deduplicates visible sources", async () => {
  let member: SeededSession | undefined;
  let stranger: SeededSession | undefined;
  let expected: NoteSummary[] = [];
  const server = await boot({
    seed(db) {
      seedOrgs(db);
      member = seedIdentity(db, "home", "viewer");
      stranger = seedIdentity(db, "foreign", "member");
      expected = seedLinks(db);
    },
  });
  const client = api(server, member);
  try {
    expect((await api(server).call("GET", `${notes}/target/backlinks`)).status).toBe(401);
    const denied = await api(server, stranger).call("GET", `${notes}/target/backlinks`);
    expect(denied.status).toBe(404);
    expect(await denied.json()).toEqual({ error: "not_found" });
    expect(await client.json("GET", `${notes}/%74arget/backlinks`)).toEqual(expected);
    expect(await client.json("GET", `${notes}/local/backlinks`)).toEqual([]);
    await expectNoteNotFound(client, `${notes}/foreign/backlinks`);
  } finally {
    await server.stop();
  }
});

test("C2-memory-note-unsafe-path [phase:2] [slice:memory] rejects traversal and symlinks", async () => {
  let member: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      seedOrgs(db);
      member = seedIdentity(db, "home", "member");
    },
  });
  try {
    const text = "# This file is outside the vault\n";
    const outside = join(server.home, "outside.md");
    const vault = join(server.home, "memory");
    writeFileSync(outside, text);
    mkdirSync(join(vault, "global"), { recursive: true, mode: 0o700 });
    symlinkSync(outside, join(vault, "global/symlink.md"));
    symlinkSync(server.home, join(vault, "global/alias"));
    const db = new Database(join(server.home, "harness.db"));
    try {
      seedNote(db, { id: "traverse", path: "global/../../outside.md", scope: "global" }, text);
      seedNote(db, { id: "symlink", path: "global/symlink.md", scope: "global" }, text);
      seedNote(db, { id: "directory", path: "global/alias/outside.md", scope: "global" }, text);
      seedNote(db, { id: "missing", path: "global/missing.md", scope: "global" }, text);
    } finally {
      db.close();
    }
    const client = api(server, member);
    await expectNoteNotFound(client, `${notes}/traverse`);
    for (const id of ["symlink", "directory", "missing"]) {
      const response = await client.call("GET", `${notes}/${id}`);
      expect(response.status).toBe(404);
      expect(await response.json()).toEqual({
        error: "not_found",
        message: "note file is missing",
      });
    }
  } finally {
    await server.stop();
  }
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-memory-note-stale-zig [phase:2] [slice:memory] refuses a vault body that diverges from its index",
  async () => {
    let member: SeededSession | undefined;
    const disk = "global/stale.md";
    const server = await boot({
      seed(db) {
        seedOrgs(db);
        member = seedIdentity(db, "home", "member");
        seedNote(db, { id: "stale", path: disk, scope: "global" });
      },
    });
    try {
      const client = api(server, member);
      expect((await client.json<NoteView>("GET", `${notes}/stale`)).body).toBe("# stale\n");
      writeFileSync(join(server.home, "memory", disk), "# A different note\n");
      const response = await client.call("GET", `${notes}/stale`);
      expect(response.status).toBe(409);
      expect(await response.json()).toEqual({
        error: "conflict",
        message: "note changed since it was indexed",
      });
    } finally {
      await server.stop();
    }
  },
);
