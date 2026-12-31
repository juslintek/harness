import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { noteSummarySchema } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const stamp = "1970-01-01T00:00:00.001Z";
const notes = "/api/orgs/home/memory/notes";

function seedReader(db: Database, org: string) {
  const who = seedSession(db);
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, 'viewer', 1)",
    [who.userId, org, who.userId, who.userId, org],
  );
  return who;
}

function seedNote(
  db: Database,
  id: string,
  disk: string,
  scope: "org" | "project" | "global",
  orgId: string | null,
  projectId: string | null,
  title = id,
): void {
  const text = `---\nid: ${id}\ntype: fact\nscope: ${scope}\ntags: []\ncreated: "${stamp}"\nupdated: "${stamp}"\n---\n\n# ${title}\n`;
  const file = join(dirname(db.filename), "memory", disk);
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  writeFileSync(file, text, { mode: 0o600 });
  const slug = disk.slice(disk.lastIndexOf("/") + 1, -3);
  const hash = new Bun.CryptoHasher("sha256").update(text).digest("hex");
  db.run(
    `INSERT INTO notes (id, disk, scope, org_id, project_id, type, title, tags, created, updated,
      hash, slug, title_key) VALUES (?, ?, ?, ?, ?, 'fact', ?, '[]', 1, 1, ?, ?, ?)`,
    [id, disk, scope, orgId, projectId, title, hash, slug, title.toLowerCase()],
  );
}

function seedLinks(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('owned', 'home', 'OWN', 'Owned', 1);
  `);
  const viewer = seedReader(db, "home");
  const outsider = seedReader(db, "foreign");

  seedNote(db, "org-guide", "orgs/home/org/docs/guide.md", "org", "home", null, "Café guide");
  seedNote(db, "org-source", "orgs/home/org/docs/source.md", "org", "home", null);
  seedNote(db, "far-source", "orgs/home/org/source.md", "org", "home", null);
  seedNote(
    db,
    "project-guide",
    "orgs/home/projects/owned/docs/guide.md",
    "project",
    "home",
    "owned",
    "Café guide",
  );
  seedNote(
    db,
    "project-source",
    "orgs/home/projects/owned/docs/source.md",
    "project",
    "home",
    "owned",
  );
  seedNote(db, "global-guide", "global/docs/guide.md", "global", null, null, "Café guide");
  seedNote(db, "global-source", "global/docs/source.md", "global", null, null);
  seedNote(db, "foreign-source", "orgs/foreign/org/source.md", "org", "foreign", null);
  return { viewer, outsider };
}

function link(source: string, target?: string): string {
  const query = target === undefined ? "" : `?${new URLSearchParams({ target })}`;
  return `${notes}/${source}/link${query}`;
}

async function expectResponse(
  client: Api,
  path: string,
  status: number,
  body: { error: string; message?: string },
): Promise<void> {
  const response = await client.call("GET", path);
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual(body);
}

test("C2-memory-note-link [phase:2] [slice:memory] resolves visible notes from the source directory", async () => {
  let sessions: ReturnType<typeof seedLinks> | undefined;
  const server = await boot({
    seed(db) {
      sessions = seedLinks(db);
    },
  });
  const viewer = api(server, sessions?.viewer);
  const outsider = api(server, sessions?.outsider);
  try {
    for (const [source, target, expected] of [
      ["org-source", " CAFÉ GUIDE ", "org-guide"],
      ["project-source", "guide", "project-guide"],
      ["global-source", "guide", "global-guide"],
      ["far-source", "guide", "project-guide"],
    ] as const) {
      const result = await viewer.json("GET", link(source, target));
      const summary = noteSummarySchema.parse(result);
      expect(result).toEqual(summary);
      expect(summary.id).toBe(expected);
    }

    const noMatch = { error: "not_found" };
    const noSource = { ...noMatch, message: "note not found" };
    for (const target of [
      "absent",
      "foreign-source",
      "./guide",
      "guide#heading",
      "guide|alias",
      " ",
    ]) {
      await expectResponse(viewer, link("org-source", target), 404, noMatch);
    }
    await expectResponse(viewer, link("absent", "guide"), 404, noSource);
    await expectResponse(viewer, link("foreign-source", "guide"), 404, noSource);
    await expectResponse(outsider, link("global-source", "guide"), 404, noMatch);
    await expectResponse(api(server), link("org-source", "guide"), 401, { error: "unauthorized" });

    const invalid = { error: "invalid query" };
    await expectResponse(viewer, link("org-source"), 400, invalid);
    await expectResponse(viewer, link("org-source", ""), 400, invalid);
    await expectResponse(viewer, link("org-source", "😀".repeat(200)), 404, noMatch);
    await expectResponse(viewer, link("org-source", "😀".repeat(201)), 400, invalid);
    await expectResponse(viewer, link("absent"), 400, invalid);
    await expectResponse(outsider, link("global-source"), 404, noMatch);
  } finally {
    await server.stop();
  }
});
