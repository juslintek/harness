import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { NoteWriteFeedItem } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/orgs/home/memory/writes";

function member(db: Database, org: string, role: "member" | "viewer", admin = false) {
  const session = seedSession(db, { admin });
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES (?, ?, 'human', ?, ?, ?, ?, 1)`,
    [session.userId, org, session.userId, session.userId, org, role],
  );
  return session;
}

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('owned', 'home', 'OWN', 'Owned', 1), ('granted', 'foreign', 'FOR', 'Foreign', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('grant', 'granted', 'home', 'write', 'foreign', 1);
    INSERT INTO note_writes
      (id, note_id, disk, org_id, op, actor, run_id, at, before_hash, after_hash, before_text, after_text)
    VALUES
      ('foreign', 'n', 'global/shared.md', 'foreign', 'update', 'human', NULL, 9, NULL, NULL, NULL, 'foreign'),
      ('foreign-disk', 'n', 'orgs/foreign/org/private.md', 'home', 'update', 'human', NULL, 8, NULL, NULL, NULL, 'foreign disk'),
      ('granted', 'n', 'orgs/home/projects/granted/private.md', 'home', 'update', 'human', NULL, 7, NULL, NULL, NULL, 'granted project'),
      ('outside', 'n', 'global/shared.md', NULL, 'outside', 'outside', NULL, 6, NULL, NULL, NULL, 'outside'),
      ('project', 'n', 'orgs/home/projects/owned/note.md', 'home', 'update', 'agent', 'run', 5,
        'old', 'new', 'token=legacyfixturesecret', 'Authorization: Bearer legacyauditfixture'),
      ('global', 'n', 'global/shared.md', 'home', 'update', 'human', NULL, 5, NULL, NULL, NULL, 'shared'),
      ('rename', 'n', 'orgs/home/agents/agent/note.md', 'home', 'rename', 'agent', 'run', 4, NULL, NULL, NULL, NULL);
  `);
  return {
    writer: member(db, "home", "member"),
    admin: member(db, "home", "member", true),
    viewer: member(db, "home", "viewer", true),
    stranger: member(db, "foreign", "member", true),
  };
}

async function expectError(client: Api, query: string, status: number, error: string) {
  const response = await client.call("GET", `${path}${query}`);
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-memory-write-audit [phase:2] [slice:memory] filters visible writes before the limit and redacts legacy text", async () => {
  let sessions: ReturnType<typeof seed> | undefined;
  const server = await boot({
    seed(db) {
      sessions = seed(db);
    },
  });
  try {
    if (!sessions) throw new Error("Missing session fixtures");
    const writer = api(server, sessions.writer);
    await expectError(api(server), "", 401, "unauthorized");
    await expectError(api(server, sessions.stranger), "?limit=0", 404, "not_found");
    await expectError(api(server, sessions.viewer), "?limit=0", 403, "forbidden");
    for (const invalid of ["?limit=", "?limit=0", "?limit=201", "?limit=1.5", "?agentsOnly=true"]) {
      await expectError(writer, invalid, 400, "invalid query");
    }

    const rows = await writer.json<NoteWriteFeedItem[]>("GET", path);
    expect(rows.map(({ id, canRevert }) => ({ id, canRevert }))).toEqual([
      { id: "project", canRevert: true },
      { id: "global", canRevert: false },
      { id: "rename", canRevert: false },
    ]);
    expect(rows[0]).toEqual({
      id: "project",
      noteId: "n",
      path: "orgs/home/projects/owned/note.md",
      op: "update",
      actor: "agent",
      runId: "run",
      at: 5,
      beforeHash: "old",
      afterHash: "new",
      before: "token=[REDACTED:secret]",
      after: "Authorization: [REDACTED:bearer]",
      canRevert: true,
    });
    expect(await writer.json("GET", `${path}?limit=2e0&limit=1`)).toEqual(rows.slice(0, 2));
    expect(await writer.json("GET", `${path}?agentsOnly=%31&limit=200`)).toEqual([
      rows[0],
      rows[2],
    ]);

    const admin = api(server, sessions.admin);
    const adminRows = await admin.json<NoteWriteFeedItem[]>("GET", path);
    expect(adminRows.map(({ id, canRevert }) => ({ id, canRevert }))).toEqual([
      { id: "outside", canRevert: false },
      { id: "project", canRevert: true },
      { id: "global", canRevert: true },
      { id: "rename", canRevert: false },
    ]);
  } finally {
    await server.stop();
  }
});
