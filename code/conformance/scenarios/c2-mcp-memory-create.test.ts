import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { existsSync, readdirSync, readFileSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import { type Booted, boot } from "../kit/server";

const bearer = crypto.randomUUID();
const bearerHash = new Bun.CryptoHasher("sha256").update(bearer).digest("hex");
const body = "# Garden entry\n\nFern care\n";
const redacted = `${body}Authorization: [REDACTED:bearer]\n`;
const secretBody = redacted.replace("[REDACTED:bearer]", "Bearer fixturegardenbodysecret");

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at)
    VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
    VALUES ('writer', 'home', 'agent', 'codex', 'gardener', 'Gardener', 'member', 1);
    INSERT INTO projects (id, org_id, key, name, created_at)
    VALUES ('local', 'home', 'GARDEN', 'Local', 1), ('shared', 'foreign', 'SHARED', 'Shared', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
    VALUES ('grant', 'shared', 'home', 'write', 'foreign', 1);
    INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, member_id, project_id)
    VALUES ('garden-run', 'codex', '/fixture', 'Garden', 'active', 1, 'writer', NULL);
  `);
  db.run(
    "INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id) VALUES (?, 'garden-run', '[\"memory\"]', 1, 'writer', 'home')",
    [bearerHash],
  );
}

async function memory(server: Booted, args: Record<string, unknown>) {
  const response = await fetch(`${server.base}/mcp`, {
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

function create(server: Booted, path: string, file_text = body) {
  return memory(server, { action: "create", path, file_text });
}

const reply = (text: string) => ({ content: [{ type: "text", text }] });
const denied = (text: string) => ({ ...reply(text), isError: true });

const notes = [
  {
    path: "agent/personal.md",
    disk: "agents/writer/personal.md",
    scope: "agent",
    member: "writer",
  },
  { path: "org/team.md", disk: "org/team.md", scope: "org", redact: true },
  {
    path: "project/GARDEN/bed.md",
    disk: "projects/local/bed.md",
    scope: "project",
    project: "local",
  },
  {
    input: "loose.md",
    path: "agent/loose.md",
    disk: "agents/writer/loose.md",
    scope: "agent",
    member: "writer",
    redact: true,
  },
];

function classifier(received: string[]) {
  return Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.method !== "POST" || new URL(request.url).pathname !== "/api/decide") {
        return new Response(null, { status: 404 });
      }
      const payload = (await request.json()) as { state: { text: string } };
      received.push(payload.state.text);
      return Response.json({
        model: "laya",
        answers: {
          type: { type: "choice", choice: "reference", probabilities: { reference: 1 } },
          scope: { type: "choice", choice: "project", probabilities: { project: 1 } },
        },
      });
    },
  });
}

function expectStored(server: Booted) {
  using db = new Database(join(server.home, "harness.db"), { readonly: true });
  const rows = db
    .query(
      `SELECT notes.disk, notes.scope, notes.project_id, notes.member_id AS owner, notes.type,
        writes.org_id, writes.op, writes.actor, writes.member_id, writes.run_id, writes.after_text
       FROM note_writes writes JOIN notes ON notes.id = writes.note_id AND notes.disk = writes.disk
       ORDER BY notes.disk`,
    )
    .all();
  const expected = notes.map((note) => {
    const disk = `orgs/home/${note.disk}`;
    const text = readFileSync(join(server.home, "memory", disk), "utf8");
    expect(text.endsWith(note.redact ? redacted : body)).toBe(true);
    return {
      disk,
      scope: note.scope,
      project_id: note.project ?? null,
      owner: note.member ?? null,
      type: "reference",
      org_id: "home",
      op: "create",
      actor: "gardener",
      member_id: "writer",
      run_id: "garden-run",
      after_text: text,
    };
  });
  expect(rows).toEqual(expected.sort((a, b) => a.disk.localeCompare(b.disk)));
  expect(db.query("SELECT COUNT(*) AS count FROM note_writes").get()).toEqual({ count: 4 });
  expect(db.query("SELECT COUNT(*) AS count FROM notes").get()).toEqual({ count: 4 });
}

test("C2-mcp-memory-create: scopes, classifies, and audits agent note creates [phase:2] [slice:mcp]", async () => {
  const received: string[] = [];
  const laya = classifier(received);
  try {
    const server = await boot({ seed, env: { OLLAYA_URL: laya.url.origin } });
    try {
      const notice = "\nNote: secrets were redacted before saving.";
      for (const note of notes) {
        expect(
          await create(
            server,
            `/memories/${note.input ?? note.path}`,
            note.redact ? secretBody : body,
          ),
        ).toEqual(reply(`created /memories/${note.path}${note.redact ? notice : ""}`));
      }
      expect(received).toEqual([body.trim(), redacted.trim(), body.trim(), redacted.trim()]);
      expect(await create(server, "/memories/org/team.md", "replacement")).toEqual(
        denied("a note already exists there"),
      );
      expect(await create(server, "/memories/global/denied.md")).toEqual(
        denied("you are not allowed to do that here"),
      );
      expect(await create(server, "/memories/project/SHARED/denied.md")).toEqual(
        denied("invalid path"),
      );
      expectStored(server);
    } finally {
      await server.stop();
    }
  } finally {
    laya.stop(true);
  }
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-mcp-memory-create: revocation after reservation prevents publication [phase:2] [slice:mcp]",
  async () => {
    const server = await boot({
      env: { OLLAYA_URL: "http://127.0.0.1:1" },
      seed(db) {
        seed(db);
        db.exec(`
          CREATE TRIGGER fixture_revoke_bearer AFTER INSERT ON pending_note_creates
          BEGIN DELETE FROM run_tokens WHERE hash = '${bearerHash}'; END
        `);
      },
    });
    try {
      expect(await create(server, "/memories/org/revoked.md")).toEqual(
        denied("run token is no longer valid"),
      );
      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      expect(db.query("SELECT hash FROM run_tokens WHERE hash = ?").get(bearerHash)).toBeNull();
      expect(db.query("SELECT disk FROM pending_note_creates").all()).toEqual([]);
      expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
      expect(db.query("SELECT id FROM notes").all()).toEqual([]);
      const orgVault = join(server.home, "memory/orgs/home/org");
      expect(existsSync(orgVault) ? readdirSync(orgVault) : []).toEqual([]);
    } finally {
      await server.stop();
    }
  },
);

test("C2-mcp-memory-edit: replaces literal text, inserts lines and audits the current run [phase:2] [slice:mcp]", async () => {
  const server = await boot({ seed });
  const path = "/memories/agent/edits.md";
  try {
    expect(await create(server, path, "# Title\n\nFern fern\ngreen\n")).toEqual(
      reply(`created ${path}`),
    );
    const edit = (args: Record<string, unknown>) => memory(server, { path, ...args });
    expect(await edit({ action: "str_replace", old_str: "ern", new_str: "no" })).toEqual(
      denied("old_str appears 2 times, make it unique"),
    );
    expect(await edit({ action: "str_replace", old_str: "not present" })).toEqual(
      denied("old_str not found in the note"),
    );
    expect(await edit({ action: "str_replace", old_str: "green", new_str: "$& fern" })).toEqual(
      reply(`edited ${path}`),
    );
    expect(await edit({ action: "insert", insert_line: 40, insert_text: "no" })).toEqual(
      denied("insert_line must be 0..4"),
    );
    expect(await edit({ action: "insert", insert_line: 0, insert_text: "first\nsecond" })).toEqual(
      reply(`edited ${path}`),
    );
    expect(await edit({ action: "insert", insert_line: 6, insert_text: "last" })).toEqual(
      reply(`edited ${path}`),
    );
    using db = new Database(join(server.home, "harness.db"));
    db.run("UPDATE members SET role = 'viewer' WHERE id = 'writer'");
    expect(
      (await edit({ action: "insert", insert_line: 0, insert_text: "forbidden" })).isError,
    ).toBe(true);
    const rows = db
      .query("SELECT actor, member_id, run_id FROM note_writes WHERE op = 'update'")
      .all();
    expect(rows).toEqual(
      Array.from({ length: 3 }, () => ({
        actor: "gardener",
        member_id: "writer",
        run_id: "garden-run",
      })),
    );
    const stored = readFileSync(
      join(server.home, "memory/orgs/home/agents/writer/edits.md"),
      "utf8",
    );
    expect(stored.endsWith("first\nsecond\n# Title\n\nFern fern\n$& fern\nlast\n")).toBe(true);
    db.run("UPDATE members SET role = 'member' WHERE id = 'writer'");
    unlinkSync(join(server.home, "memory/orgs/home/agents/writer/edits.md"));
    expect(await edit({ action: "insert", insert_line: 0, insert_text: "gone" })).toEqual(
      denied("note not found"),
    );
  } finally {
    await server.stop();
  }
});
