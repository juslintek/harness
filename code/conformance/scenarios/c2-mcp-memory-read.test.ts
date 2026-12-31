import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { type Booted, boot } from "../kit/server";

const tokens = {
  reader: crypto.randomUUID(),
  unscoped: crypto.randomUUID(),
  moved: crypto.randomUUID(),
};

function seedNote(
  db: Database,
  note: {
    id: string;
    disk: string;
    scope: string;
    org?: string;
    project?: string;
    member?: string;
    title: string;
    body: string;
    updated: number;
  },
) {
  const { id, disk, scope, org, project, member, title, body, updated } = note;
  const instant = new Date(updated).toISOString();
  const text = `---\nid: ${id}\ntype: fact\nscope: ${scope}\ntags: [field]\ncreated: "${instant}"\nupdated: "${instant}"\n---\n\n${body}`;
  const file = join(dirname(db.filename), "memory", disk);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, text, { mode: 0o600 });
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, project_id, member_id, type, title,
      tags, created, updated, hash, slug, title_key)
      VALUES (?, ?, ?, ?, ?, ?, 'fact', ?, '["field"]', ?, ?, ?, ?, ?)`,
    [
      id,
      disk,
      scope,
      org ?? null,
      project ?? null,
      member ?? null,
      title,
      updated,
      updated,
      new Bun.CryptoHasher("sha256").update(text).digest("hex"),
      disk.split("/").at(-1)?.slice(0, -3) ?? id,
      title.toLowerCase(),
    ],
  );
  db.run(
    "INSERT INTO notes_fts (rowid, title, body, tags) SELECT seq, ?, ?, 'field' FROM notes WHERE id = ?",
    [title, body.replace("bearer fixture-secret-123", "[REDACTED:bearer]"), id],
  );
}

function seedActors(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at)
    VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
    VALUES ('reader', 'home', 'agent', 'codex', 'reader', 'Reader', 'viewer', 1),
           ('peer', 'home', 'agent', 'codex', 'peer', 'Peer', 'member', 1),
           ('moved', 'foreign', 'agent', 'codex', 'moved', 'Moved', 'member', 1);
    INSERT INTO projects (id, org_id, key, name, created_at)
    VALUES ('local', 'home', 'WORK', 'Local', 1), ('shared', 'foreign', 'SHARED', 'Shared', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
    VALUES ('share', 'shared', 'home', 'read', 'foreign', 1);
  `);
  for (const [bearer, member, scopes] of [
    [tokens.reader, "reader", '["memory"]'],
    [tokens.unscoped, "reader", '["report"]'],
    [tokens.moved, "moved", '["memory"]'],
  ] as const) {
    db.run(
      "INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id) VALUES (?, 'memory-run', ?, 1, ?, 'home')",
      [new Bun.CryptoHasher("sha256").update(bearer).digest("hex"), scopes, member],
    );
  }
}

function seed(db: Database) {
  seedActors(db);
  seedNote(db, {
    id: "manual",
    disk: "orgs/home/projects/local/beds_dir/manual.md",
    scope: "project",
    org: "home",
    project: "local",
    title: "Garden manual",
    body: "fern care\nbearer fixture-secret-123\nfinal line\n",
    updated: 1,
  });
  seedNote(db, {
    id: "different-folder",
    disk: "orgs/home/projects/local/bedsxdir/other.md",
    scope: "project",
    org: "home",
    project: "local",
    title: "Other bed",
    body: "Plant bulbs",
    updated: 4,
  });
  seedNote(db, {
    id: "org-link",
    disk: "orgs/home/org/cross-reference.md",
    scope: "org",
    org: "home",
    title: "Cross reference",
    body: "See [[manual]]",
    updated: 2,
  });
  seedNote(db, {
    id: "hidden-agent",
    disk: "orgs/home/agents/peer/private.md",
    scope: "agent",
    org: "home",
    member: "peer",
    title: "Private notes",
    body: "fern [[manual]]",
    updated: 6,
  });
  seedNote(db, {
    id: "hidden-grant",
    disk: "orgs/foreign/projects/shared/shared.md",
    scope: "project",
    org: "foreign",
    project: "shared",
    title: "Shared by grant",
    body: "fern [[manual]]",
    updated: 7,
  });
  db.exec(
    "INSERT INTO note_links (src_id,target) VALUES ('org-link','manual'),('hidden-agent','manual'),('hidden-grant','manual')",
  );
}

async function call(server: Booted, args: Record<string, unknown>, bearer = tokens.reader) {
  const response = await fetch(`http://127.0.0.1:${server.port}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${bearer}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "memory", arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

const reply = (text: string) => ({ content: [{ type: "text", text }] });
const denied = (text: string) => ({ ...reply(text), isError: true });
const manual = "/memories/project/WORK/beds_dir/manual.md";

test("C2-mcp-memory-read: lists literal paths and verifies run scoped audit [phase:2] [slice:mcp]", async () => {
  const server = await boot({ seed });
  try {
    expect(await call(server, { action: "view", path: "/memories/" })).toEqual(
      reply("/memories/agent/\n/memories/org/\n/memories/global/\n/memories/project/"),
    );
    expect(await call(server, { action: "view", path: "/memories/project" })).toEqual(
      reply("/memories/project/WORK/"),
    );
    expect(await call(server, { action: "view", path: "/memories/project/WORK/beds_dir" })).toEqual(
      reply(`${manual} — Garden manual`),
    );
    expect(await call(server, { action: "view", path: manual, view_range: [2, -1] })).toEqual(
      reply("     2\t[REDACTED:bearer]\n     3\tfinal line\n     4\t"),
    );
    expect(
      await call(server, { action: "search", query: "fern", scope: "project", tag: "field" }),
    ).toEqual(reply(`${manual} — Garden manual — [fern] care [REDACTED:bearer] final line`));
    expect(await call(server, { action: "backlinks", path: manual })).toEqual(
      reply("/memories/org/cross-reference.md — Cross reference"),
    );
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expect(
      db
        .query(
          "SELECT note_id, run_id, member_id, via FROM note_reads WHERE via IN ('view', 'search') ORDER BY via",
        )
        .all(),
    ).toEqual([
      { note_id: "manual", run_id: "memory-run", member_id: "reader", via: "search" },
      { note_id: "manual", run_id: "memory-run", member_id: "reader", via: "view" },
    ]);
  } finally {
    await server.stop();
  }
});

test("C2-mcp-memory-read: rejects other tenants, traversal, and stale bindings [phase:2] [slice:mcp]", async () => {
  const server = await boot({ seed });
  try {
    expect(await call(server, { action: "view", path: manual }, tokens.unscoped)).toEqual(
      denied("token lacks memory scope"),
    );
    expect(await call(server, { action: "view", path: manual }, tokens.moved)).toEqual(
      denied("token does not match the member's org"),
    );
    for (const path of [
      "/memories/project/SHARED/shared.md",
      "/memories/org/../agent/private.md",
    ]) {
      expect(await call(server, { action: "view", path })).toEqual(denied("invalid path"));
    }
    expect(await call(server, { action: "view", path: "/memories/agent/private.md" })).toEqual(
      denied("note not found"),
    );
    expect(await call(server, { action: "view", path: manual, view_range: [8, 9] })).toEqual(
      denied("invalid view_range"),
    );
    using db = new Database(join(server.home, "harness.db"));
    db.run("DELETE FROM members WHERE id = 'reader'");
    expect(await call(server, { action: "view", path: manual })).toEqual(
      denied("this token's member no longer exists"),
    );
  } finally {
    await server.stop();
  }
});
