import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { ProfileView, SelfCard } from "../../src/shared/profiles";
import { type Api, api, headersFor } from "../kit/client";
import { fakeAgent } from "../kit/fixtures";
import { openSeedDb, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const input = {
  runtime: "codex",
  model: "configured-model",
  persona: "🧪".repeat(2000),
  skills: ["📦".repeat(60)],
  scope: {},
  fallbacks: [{ runtime: "claude", model: null }],
};

const card: SelfCard = {
  summary: "🧪".repeat(280),
  specialties: ["backend"],
  strengths: ["📦".repeat(80)],
  limits: ["No deploys"],
  preferredTaskTypes: ["review"],
};

function path(member: string, suffix = ""): string {
  return `/api/orgs/home/members/${encodeURIComponent(member)}/profile${suffix}`;
}

function addActor(
  db: Database,
  name: string,
  org: string,
  role: "admin" | "viewer",
  stepUp: boolean,
) {
  const session = seedSession(db, { stepUp, admin: name === "stranger" });
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
    [name, org, session.userId, name, name, role],
  );
  return session;
}

function seedProfiles(db: Database): void {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at)
      VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO profiles (id, org_id, runtime, created_at, updated_at) VALUES
      ('shared', 'home', 'claude', 1, 1),
      ('foreign-profile', 'foreign', 'claude', 1, 1),
      ('invalid-card', 'home', 'claude', 1, 1),
      ('invalid-json', 'home', 'claude', 1, 1);
    UPDATE profiles SET card = '{"summary":"Incomplete"}' WHERE id = 'invalid-card';
    UPDATE profiles SET skills = '[' WHERE id = 'invalid-json';
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at, profile_id, specialties)
    VALUES
      ('café', 'home', 'agent', 'claude', 'first', 'First', 'member', 1, 'shared', '["writing"]'),
      ('peer', 'home', 'agent', 'claude', 'peer', 'Peer', 'member', 1, 'shared', '["writing"]'),
      ('foreign-agent', 'foreign', 'agent', 'claude', 'foreign', 'Foreign', 'member', 1, 'shared', '["mobile"]'),
      ('crosslinked', 'home', 'agent', 'claude', 'crosslinked', 'Crosslinked', 'member', 1, 'foreign-profile', '[]'),
      ('legacy', 'home', 'agent', 'claude', 'legacy', 'Legacy', 'member', 1, NULL, '[]'),
      ('legacy-profile', 'home', 'agent', 'claude', 'legacy-profile', 'Legacy profile', 'member', 1, NULL, '[]'),
      ('invalid-card', 'home', 'agent', 'claude', 'bad-card', 'Bad card', 'member', 1, 'invalid-card', '[]'),
      ('invalid-json', 'home', 'agent', 'claude', 'bad-json', 'Bad JSON', 'member', 1, 'invalid-json', '[]');
  `);
}

async function refused(response: Promise<Response>, status: number, error: string): Promise<void> {
  const res = await response;
  expect(res.status).toBe(status);
  expect(await res.json()).toEqual({ error });
}

function put(client: Api, id: string, value: unknown, suffix = ""): Promise<Response> {
  return client.call("PUT", path(id, suffix), { body: value });
}

async function checkWriteGuards(
  server: Booted,
  owner: Api,
  admin: Api,
  viewer: Api,
  stranger: Api,
): Promise<void> {
  await refused(put(api(server), "café", input), 401, "unauthorized");
  await refused(put(api(server), "café", card, "/card"), 401, "unauthorized");
  await refused(
    owner.call("PUT", path("café"), { body: input, headers: { origin: null } }),
    403,
    "forbidden origin",
  );
  await refused(
    admin.call("PUT", path("café", "/card"), { body: card, headers: { origin: null } }),
    403,
    "forbidden origin",
  );
  await refused(put(admin, "missing", null), 403, "step_up_required");
  for (const suffix of ["", "/card"]) {
    await refused(put(viewer, "missing", null, suffix), 403, "forbidden");
    await refused(put(stranger, "café", null, suffix), 404, "not_found");
    await refused(put(owner, "foreign-agent", null, suffix), 404, "not_found");
  }
  await refused(put(owner, "owner", input), 400, "not an agent member");
  await refused(put(admin, "owner", null, "/card"), 400, "not an agent member");
  await refused(put(owner, "crosslinked", input), 400, "no profile");
  await refused(put(admin, "crosslinked", null, "/card"), 400, "no profile");
  await refused(put(owner, "invalid-card", null), 400, "invalid body");
  await refused(put(owner, "invalid-card", input), 400, "invalid");
  await refused(put(admin, "invalid-card", null, "/card"), 400, "invalid");
  await refused(put(owner, "invalid-json", input), 500, "internal");
  await refused(put(admin, "invalid-json", card, "/card"), 500, "internal");
}

async function checkLegacyProfileWrite(owner: Api): Promise<void> {
  await refused(
    put(owner, "legacy-profile", { ...input, runtime: "missing" }),
    400,
    "unknown agent",
  );
  await refused(
    put(owner, "legacy-profile", { ...input, fallbacks: [{ runtime: "missing", model: null }] }),
    400,
    "unknown agent",
  );
  for (const invalid of [
    { ...input, model: undefined },
    { ...input, persona: `${input.persona}🧪` },
    { ...input, scope: { readOnly: null } },
    { ...input, scope: { include: [] } },
    { ...input, fallbacks: [{ runtime: "codex", model: null, accountId: null }] },
  ]) {
    await refused(put(owner, "legacy-profile", invalid), 400, "invalid body");
  }
  await refused(owner.call("GET", path("legacy-profile")), 404, "not_found");
  const updated = await owner.json<ProfileView>("PUT", path("legacy-profile"), {
    body: { ...input, model: null },
  });
  expect(updated).toEqual({
    ...input,
    id: expect.any(String),
    orgId: "home",
    model: null,
    scope: { readOnly: false },
    card: null,
    cardAt: null,
  });
}

async function checkLegacyCardWrite(
  server: Booted,
  admin: Api,
  adminSession: ReturnType<typeof seedSession> | undefined,
): Promise<void> {
  const malformed = await fetch(`${server.base}${path("legacy", "/card")}`, {
    method: "PUT",
    body: "{",
    headers: headersFor(server, adminSession, { "content-type": "application/json" }),
  });
  expect(malformed.status).toBe(400);
  expect(await malformed.json()).toEqual({
    error: "invalid card",
    issues: ["card: Invalid input: expected object, received null"],
  });
  expect(await admin.json("GET", path("legacy"))).toEqual({
    id: expect.any(String),
    orgId: "home",
    runtime: "claude",
    model: null,
    persona: "",
    skills: [],
    scope: { readOnly: false },
    fallbacks: [],
    card: null,
    cardAt: null,
  });

  const badCard = await put(
    admin,
    "legacy",
    {
      ...card,
      summary: `${card.summary}🧪`,
      strengths: [false, ""],
      limits: [],
      preferredTaskTypes: ["other"],
      other: true,
    },
    "/card",
  );
  expect(badCard.status).toBe(400);
  expect(await badCard.json()).toEqual({
    error: "invalid card",
    issues: [
      "summary: Too big: expected string to have <=280 characters",
      "strengths.0: Invalid input: expected string, received boolean",
      "strengths.1: Too small: expected string to have >=1 characters",
      "limits: Too small: expected array to have >=1 items",
      'preferredTaskTypes.0: Invalid option: expected one of "feature"|"bugfix"|"refactor"|"test"|"docs"|"review"|"ops"|"research"',
      'card: Unrecognized key: "other"',
    ],
  });
}

test("C2-member-profile-write enforces access order and preserves legacy and invalid profiles [phase:2] [slice:profiles]", async () => {
  let ownerSession: ReturnType<typeof seedSession> | undefined;
  let adminSession: ReturnType<typeof seedSession> | undefined;
  let viewerSession: ReturnType<typeof seedSession> | undefined;
  let strangerSession: ReturnType<typeof seedSession> | undefined;
  const server = await boot({
    seed(db) {
      seedProfiles(db);
      ownerSession = addActor(db, "owner", "home", "admin", true);
      adminSession = addActor(db, "admin", "home", "admin", false);
      viewerSession = addActor(db, "viewer", "home", "viewer", true);
      strangerSession = addActor(db, "stranger", "foreign", "admin", true);
    },
  });
  const owner = api(server, ownerSession);
  const admin = api(server, adminSession);

  try {
    await checkWriteGuards(
      server,
      owner,
      admin,
      api(server, viewerSession),
      api(server, strangerSession),
    );
    await checkLegacyProfileWrite(owner);
    await checkLegacyCardWrite(server, admin, adminSession);
  } finally {
    await server.stop();
  }
});

test("C2-member-profile-write propagates into the owning org and rolls back coupled writes [phase:2] [slice:profiles]", async () => {
  let session: ReturnType<typeof seedSession> | undefined;
  const server = await boot({
    seed(db) {
      seedProfiles(db);
      session = addActor(db, "admin", "home", "admin", true);
    },
  });
  const client = api(server, session);
  const db = openSeedDb(`${server.home}/harness.db`);
  try {
    const updated = await client.json<ProfileView>("PUT", path("café"), { body: input });
    expect(updated).toEqual({
      ...input,
      id: "shared",
      orgId: "home",
      scope: { readOnly: false },
      card: null,
      cardAt: null,
    });
    expect(await client.json("PUT", path("café", "/card"), { body: card })).toEqual(card);
    const withCard = await client.json("GET", path("peer"));
    expect(withCard).toEqual({ ...updated, card, cardAt: expect.any(Number) });
    expect(
      db
        .query(
          "SELECT id, agent_id, model, specialties FROM members WHERE profile_id = 'shared' ORDER BY id",
        )
        .all(),
    ).toEqual([
      { id: "café", agent_id: "codex", model: "configured-model", specialties: '["backend"]' },
      { id: "foreign-agent", agent_id: "claude", model: null, specialties: '["mobile"]' },
      { id: "peer", agent_id: "codex", model: "configured-model", specialties: '["backend"]' },
    ]);

    db.exec(`
      CREATE TRIGGER reject_engine BEFORE UPDATE OF agent_id ON members
      WHEN OLD.id = 'peer' BEGIN SELECT RAISE(ABORT, 'engine rejected'); END;
      CREATE TRIGGER reject_specialty BEFORE UPDATE OF specialties ON members
      WHEN OLD.id = 'peer' BEGIN SELECT RAISE(ABORT, 'specialty rejected'); END;
      CREATE TRIGGER reject_attach BEFORE UPDATE OF profile_id ON members
      WHEN OLD.id = 'legacy' BEGIN SELECT RAISE(ABORT, 'attach rejected'); END;
    `);
    await refused(put(client, "café", { ...input, runtime: "claude" }), 400, "invalid");
    await refused(
      put(client, "café", { ...card, specialties: ["devops"] }, "/card"),
      400,
      "invalid",
    );
    await refused(put(client, "legacy", card, "/card"), 400, "invalid");
    expect(await client.json("GET", path("café"))).toEqual(withCard);
    expect(db.query("SELECT agent_id, specialties FROM members WHERE id = 'café'").get()).toEqual({
      agent_id: "codex",
      specialties: '["backend"]',
    });
    expect(db.query("SELECT COUNT(*) AS count FROM profiles").get()).toEqual({ count: 4 });
    await refused(client.call("GET", path("legacy")), 404, "not_found");

    const empty = { ...card, specialties: [] };
    expect(await client.json("PUT", path("café", "/card"), { body: empty })).toEqual(empty);
    expect(db.query("SELECT specialties FROM members WHERE id = 'peer'").get()).toEqual({
      specialties: '["backend"]',
    });
  } finally {
    db.close();
    await server.stop();
  }
});

test("C2-member-profile-write validates configured primary and fallback runtimes [phase:2] [slice:profiles]", async () => {
  let session: ReturnType<typeof seedSession> | undefined;
  const server = await boot({
    agents: [
      fakeAgent("primary", [], "profile-write-primary"),
      fakeAgent("fallback", [], "profile-write-fallback"),
    ],
    seed(db) {
      seedProfiles(db);
      session = addActor(db, "admin", "home", "admin", true);
    },
  });
  const client = api(server, session);
  try {
    await refused(put(client, "café", input), 400, "unknown agent");
    await refused(put(client, "café", { ...input, runtime: "primary" }), 400, "unknown agent");
    const configured = {
      ...input,
      runtime: "primary",
      fallbacks: [{ runtime: "fallback", model: null }],
    };
    expect(await client.json("PUT", path("café"), { body: configured })).toMatchObject(configured);
  } finally {
    await server.stop();
  }
});
