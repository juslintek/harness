import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { NoteSummary } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const visibleNotes = [
  [
    "guide",
    "orgs/home/projects/own/guide.md",
    "project",
    "home",
    "own",
    null,
    "Café guide",
    "Café checkout rules",
    4,
  ],
  [
    "agent",
    "orgs/home/agents/assistant/tip.md",
    "agent",
    "home",
    null,
    "assistant",
    "Assistant tip",
    "Checkout tip",
    3,
  ],
  ["org", "orgs/home/org/guide.md", "org", "home", null, null, "Org guide", "Café guide", 2],
  ["global", "global/guide.md", "global", null, null, null, "Global guide", "Global tip", 1],
] as const;

const hiddenNotes = [
  [
    "granted",
    "orgs/shared/projects/granted/guide.md",
    "project",
    "shared",
    "granted",
    null,
    "Shared guide",
    "Café checkout rules",
    10,
  ],
  [
    "unowned",
    "orgs/home/projects/granted/guide.md",
    "project",
    "home",
    "granted",
    null,
    "Unowned guide",
    "Café checkout rules",
    9,
  ],
  [
    "deleted",
    "orgs/home/projects/deleted/guide.md",
    "project",
    "home",
    "deleted",
    null,
    "Deleted guide",
    "Café checkout rules",
    8,
  ],
  [
    "private",
    "orgs/foreign/org/guide.md",
    "org",
    "foreign",
    null,
    null,
    "Private guide",
    "Café checkout rules",
    7,
  ],
] as const;

const created = "1969-12-31T23:59:59.999Z";

type Fixture = (typeof visibleNotes)[number] | (typeof hiddenNotes)[number];

function writeVaultNote(db: Database, path: string, text: string): string {
  const file = join(dirname(db.filename), "memory", path);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, text, { mode: 0o600 });
  return new Bun.CryptoHasher("sha256").update(text).digest("hex");
}

function seedNote(db: Database, fixture: Fixture): NoteSummary {
  const [id, path, scope, orgId, projectId, memberId, title, body, ts] = fixture;
  const featured = id === "guide";
  const type = featured ? "howto" : "fact";
  const tags = featured ? ["work", "checkout"] : id === "org" ? ["work"] : [];
  const sourceAgent = featured ? "writer" : null;
  const confidence = featured ? 0.75 : null;
  const updated = new Date(ts).toISOString();
  const text = `---\nid: ${id}\ntype: ${type}\nscope: ${scope}\ntags: ${JSON.stringify(tags)}\ncreated: "${created}"\nupdated: "${updated}"\n${featured ? "source_agent: writer\nconfidence: 0.75\n" : ""}---\n\n# ${title}\n\n${body}\n`;
  const hash = writeVaultNote(db, path, text);
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, project_id, member_id, type, title, tags,
      source_agent, confidence, created, updated, hash, slug, title_key)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    [
      id,
      path,
      scope,
      orgId,
      projectId,
      memberId,
      type,
      title,
      JSON.stringify(tags),
      sourceAgent,
      confidence,
      -1,
      ts,
      hash,
      id,
      title.toLowerCase(),
    ],
  );
  db.run(
    "INSERT INTO notes_fts (rowid, title, body, tags) SELECT seq, ?, ?, ? FROM notes WHERE id = ?",
    [title, body, tags.join(" "), id],
  );
  return {
    id,
    path,
    scope,
    orgId,
    projectId,
    memberId,
    type,
    title,
    tags,
    sourceAgent: sourceAgent ?? "outside",
    confidence: confidence ?? 1,
    created,
    updated,
    hash,
  };
}

function seedVault(db: Database): NoteSummary {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('shared', 'shared', 'Shared', 1), ('foreign', 'foreign', 'Private', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('own', 'home', 'OWN', 'Owned', 1), ('granted', 'shared', 'SH', 'Granted', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('assistant', 'home', 'agent', 'claude', 'assistant', 'Assistant', 'member', 1);
  `);
  const [featured, ...otherNotes] = visibleNotes;
  const guide = seedNote(db, featured);
  for (const note of [...otherNotes, ...hiddenNotes]) seedNote(db, note);
  return guide;
}

function seedMember(db: Database, org: string, session = seedSession(db)): SeededSession {
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, 'viewer', 1)",
    [org, org, session.userId, org, org],
  );
  return session;
}

const path = "/api/orgs/home/memory/notes";

async function expectInvalidQueries(member: Api): Promise<void> {
  for (const query of [
    "limit",
    "limit=0",
    "limit=101",
    "limit=1.5",
    "limit=%GG",
    "scope=",
    "type=invalid",
  ]) {
    const bad = await member.call("GET", `${path}?${query}`);
    expect(bad.status).toBe(400);
    expect(await bad.json()).toEqual({ error: "invalid query" });
  }
}

async function expectFacets(member: Api, anonymous: Api, stranger: Api): Promise<void> {
  const facets = "/api/orgs/home/memory/facets";
  expect((await anonymous.call("GET", facets)).status).toBe(401);
  const deniedFacets = await stranger.call("GET", facets);
  expect(deniedFacets.status).toBe(404);
  expect(await deniedFacets.json()).toEqual({ error: "not_found" });
  const homeFacets = await member.call("GET", facets);
  expect(homeFacets.status).toBe(200);
  expect(await homeFacets.json()).toEqual({
    scopes: { agent: 1, global: 1, org: 1, project: 1 },
    types: { fact: 3, howto: 1 },
    tags: { checkout: 1, work: 2 },
    sources: { outside: 3, writer: 1 },
  });
  expect(await member.json("GET", "/api/orgs/shared/memory/facets")).toEqual({
    scopes: { global: 1, project: 1 },
    types: { fact: 2 },
    tags: {},
    sources: { outside: 2 },
  });
}

test("org memory lists the persisted vault index with Bun search and visibility rules", async () => {
  let viewer: SeededSession | undefined;
  let stranger: SeededSession | undefined;
  let guide: NoteSummary | undefined;
  const server = await boot({
    seed(db) {
      guide = seedVault(db);
      viewer = seedMember(db, "home");
      seedMember(db, "shared", viewer);
      stranger = seedMember(db, "foreign");
      db.run(
        "INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES ('read-shared', 'granted', 'home', 'read', 'shared', 1)",
      );
    },
  });
  const member = api(server, viewer);
  try {
    if (!guide) throw new Error("Missing guide fixture");
    expect((await api(server).call("GET", path)).status).toBe(401);
    const hidden = await api(server, stranger).call("GET", `${path}?limit=0`);
    expect(hidden.status).toBe(404);
    expect(await hidden.json()).toEqual({ error: "not_found" });
    await expectInvalidQueries(member);

    const list = (query = "") =>
      member.json<NoteSummary[]>("GET", `${path}${query ? `?${query}` : ""}`);
    const ids = async (query?: string) => (await list(query)).map((note) => note.id);
    expect(await ids()).toEqual(["guide", "agent", "org", "global"]);
    const shared = await member.json<NoteSummary[]>("GET", "/api/orgs/shared/memory/notes");
    expect(shared.map((note) => note.id)).toEqual(["granted", "global"]);
    expect(await list("%6cimit=0x1&limit=2&q=%C2%A0")).toEqual([guide]);
    expect(await ids("scope=agent&type=fact&source=outside")).toEqual(["agent"]);
    expect(await ids("project=granted")).toEqual([]);
    expect(await ids("project=own&tag=checkout&scope=project&type=howto&source=writer")).toEqual([
      "guide",
    ]);
    expect(await ids("source=&tag=&project=&scope=global")).toEqual(["global"]);
    expect(await ids("q=guide")).toEqual(["org", "global", "guide"]);
    expect(await list("q=%F0%9F%94%8D")).toEqual([]);
    expect(await list("q=Caf%C3%A9%F0%9F%94%8Dcheckout")).toEqual([
      { ...guide, snippet: "[Café] [checkout] rules" },
    ]);
    await expectFacets(member, api(server), api(server, stranger));
  } finally {
    await server.stop();
  }
});
