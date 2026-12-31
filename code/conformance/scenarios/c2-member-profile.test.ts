import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { ProfileView } from "../../src/shared/profiles";
import { api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const profile: ProfileView = {
  id: "profile",
  orgId: "home",
  runtime: "codex",
  model: "model",
  persona: "Reviews releases",
  skills: ["logs", "CI"],
  scope: { readOnly: true },
  fallbacks: [{ runtime: "claude", model: null }],
  card: {
    summary: "Reviews CI logs",
    specialties: ["devops"],
    strengths: ["Troubleshooting"],
    limits: ["No deploys"],
    preferredTaskTypes: ["ops"],
  },
  cardAt: 123,
};

const basic: ProfileView = {
  id: "basic-profile",
  orgId: "home",
  runtime: "claude",
  model: null,
  persona: "",
  skills: [],
  scope: { readOnly: false },
  fallbacks: [],
  card: null,
  cardAt: null,
};

function addViewer(db: Database, org: string, session: SeededSession): void {
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
      VALUES (?, ?, 'human', ?, ?, ?, 'viewer', 1)`,
    [`${org}-viewer`, org, session.userId, org, org],
  );
}

function seedProfiles(db: Database): void {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO profiles (id, org_id, runtime, created_at, updated_at) VALUES
      ('foreign-profile', 'foreign', 'secret-runtime', 1, 1),
      ('deleted-profile', 'home', 'unattached-runtime', 1, 1),
      ('invalid-profile', 'home', 'invalid-runtime', 1, 1);
    UPDATE profiles SET card = '{"summary":"Incomplete"}' WHERE id = 'invalid-profile';
  `);
  for (const p of [profile, basic]) {
    db.run(
      `INSERT INTO profiles (id, org_id, runtime, model, persona, skills, scope, fallbacks,
        card, card_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 1)`,
      [
        p.id,
        p.orgId,
        p.runtime,
        p.model,
        p.persona,
        JSON.stringify(p.skills),
        JSON.stringify(p.scope),
        JSON.stringify(p.fallbacks),
        p.card ? JSON.stringify(p.card) : null,
        p.cardAt,
      ],
    );
  }
  db.exec(`
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at, profile_id)
    VALUES
      ('café', 'home', 'agent', 'codex', 'full', 'Full', 'member', 1, 'profile'),
      ('basic', 'home', 'agent', 'claude', 'basic', 'Basic', 'member', 1, 'basic-profile'),
      ('legacy', 'home', 'agent', 'claude', 'legacy', 'Legacy', 'member', 1, NULL),
      ('crosslinked', 'home', 'agent', 'claude', 'crosslinked', 'Crosslinked', 'member', 1, 'foreign-profile'),
      ('only-foreign', 'foreign', 'agent', 'claude', 'only-foreign', 'Foreign', 'member', 1, 'foreign-profile'),
      ('invalid', 'home', 'agent', 'codex', 'invalid', 'Invalid', 'member', 1, 'invalid-profile'),
      ('deleted', 'home', 'agent', 'codex', 'deleted', 'Deleted', 'member', 1, 'deleted-profile');
    DELETE FROM members WHERE id = 'deleted';
  `);
}

function path(org: string, member: string): string {
  return `/api/orgs/${org}/members/${encodeURIComponent(member)}/profile`;
}

test("C2-member-profile: viewer reads existing profiles without disclosing foreign members [phase:2] [slice:profiles]", async () => {
  let home: SeededSession | undefined;
  let foreign: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      seedProfiles(db);
      home = seedSession(db);
      foreign = seedSession(db);
      addViewer(db, "home", home);
      addViewer(db, "foreign", foreign);
    },
  });
  const viewer = api(server, home);
  try {
    expect(await viewer.json("GET", path("home", "café"), { headers: { origin: null } })).toEqual(
      profile,
    );
    expect(await viewer.json("GET", path("home", "basic"))).toEqual(basic);
    const unauthenticated = await api(server).call("GET", path("home", "café"));
    expect(unauthenticated.status).toBe(401);
    expect(await unauthenticated.json()).toEqual({ error: "unauthorized" });

    for (const [client, endpoint] of [
      [viewer, path("home", "legacy")],
      [viewer, path("home", "home-viewer")],
      [viewer, path("home", "deleted")],
      [viewer, path("home", "missing")],
      [viewer, path("home", "only-foreign")],
      [viewer, path("home", "crosslinked")],
      [viewer, path("foreign", "only-foreign")],
      [viewer, path("missing", "café")],
      [api(server, foreign), path("home", "café")],
      [api(server, foreign), path("home", "invalid")],
    ] as const) {
      const response = await client.call("GET", endpoint);
      expect(response.status).toBe(404);
      expect(await response.json()).toEqual({ error: "not_found" });
    }

    const invalid = await viewer.call("GET", path("home", "invalid"));
    expect(invalid.status).toBe(400);
    expect(await invalid.json()).toEqual({ error: "invalid" });

    const db = openSeedDb(`${server.home}/harness.db`);
    try {
      expect(db.query("SELECT profile_id FROM members WHERE id = 'legacy'").get()).toEqual({
        profile_id: null,
      });
      expect(db.query("SELECT id FROM profiles WHERE id = 'deleted-profile'").get()).toEqual({
        id: "deleted-profile",
      });
      expect(db.query("SELECT count(*) AS count FROM profiles").get()).toEqual({ count: 5 });
    } finally {
      db.close();
    }
  } finally {
    await server.stop();
  }
});
