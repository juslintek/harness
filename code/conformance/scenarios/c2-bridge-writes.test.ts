import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { type Api, api, headersFor } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/bridge/links";
const uuidV7 = /^[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
const link = { channelId: "general-a", kind: "slack", externalId: "C100" };
const ownLink = `${path}/legacy-a`;

async function fixture() {
  let admin!: SeededSession;
  let owner!: SeededSession;
  let member!: SeededSession;
  let foreign!: SeededSession;
  const server = await boot({
    seed(db) {
      admin = seedSession(db, { stepUp: true });
      owner = seedSession(db, { stepUp: true });
      db.run("UPDATE sessions SET step_up_at = ? WHERE id = ?", [
        Date.now() - 6 * 60_000,
        owner.sessionId,
      ]);
      member = seedSession(db, { admin: true, stepUp: true });
      foreign = seedSession(db, { stepUp: true });
      db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('org-a', 'first', 'First', 1), ('org-b', 'second', 'Second', 2);
        INSERT INTO teams (id, org_id, name, created_at) VALUES ('team-a', 'org-a', 'Team', 1);
        INSERT INTO projects (id, org_id, key, name, created_at) VALUES
          ('project-a', 'org-a', 'project', 'Project', 1);
        INSERT INTO channels (id, org_id, kind, name, team_id, project_id, dm_key, created_at) VALUES
          ('general-a', 'org-a', 'org', 'General', NULL, NULL, NULL, 1),
          ('general-b', 'org-b', 'org', 'General', NULL, NULL, NULL, 1),
          ('group-a', 'org-a', 'group', 'Private', NULL, NULL, NULL, 1),
          ('dm-a', 'org-a', 'dm', 'Direct', NULL, NULL, 'dm-key', 1),
          ('team-channel-a', 'org-a', 'team', 'Team', 'team-a', NULL, NULL, 1),
          ('project-channel-a', 'org-a', 'project', 'Project', NULL, 'project-a', NULL, 1);
        INSERT INTO bridges (id, org_id, channel_id, kind, external_id, created_at) VALUES
          ('legacy-a', 'org-a', 'missing', 'telegram', '-100', 1),
          ('other-b', 'org-b', 'general-b', 'slack', 'C200', 1);
      `);
      db.run(
        `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
         VALUES ('admin-a', 'org-a', 'human', ?, 'admin', 'Admin', 'admin', 1),
                ('owner-a', 'org-a', 'human', ?, 'owner', 'Owner', 'owner', 1),
                ('member-a', 'org-a', 'human', ?, 'member', 'Member', 'member', 1),
                ('owner-b', 'org-b', 'human', ?, 'owner', 'Owner', 'owner', 1)`,
        [admin.userId, owner.userId, member.userId, foreign.userId],
      );
    },
  });
  return {
    server,
    admin: api(server, admin),
    owner: api(server, owner),
    member: api(server, member),
    foreign: api(server, foreign),
  };
}

async function expectError(response: Response, status: number, error: string) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-bridge-writes: retired user mapping requires a link code [phase:2] [slice:bridge]", async () => {
  const usersPath = "/api/bridge/users";
  const body = { kind: "slack", externalUserId: "U42" };
  let actor!: SeededSession;
  const server = await boot({
    seed(db) {
      const owner = seedSession(db);
      actor = seedSession(db);
      db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('org-a', 'first', 'First', 1), ('org-b', 'second', 'Second', 2);
      `);
      db.run(
        `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
         VALUES ('owner-a', 'org-a', 'human', ?, 'owner', 'Owner', 'owner', 1),
                ('owner-b', 'org-b', 'human', ?, 'owner', 'Owner', 'owner', 1)`,
        [owner.userId, actor.userId],
      );
      db.run("INSERT INTO bridge_users (kind, external_user_id, member_id) VALUES (?, ?, ?)", [
        body.kind,
        body.externalUserId,
        "owner-a",
      ]);
    },
  });
  try {
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const mappings = db.query(
      `SELECT hex(kind), hex(external_user_id), hex(member_id)
       FROM bridge_users ORDER BY kind, external_user_id`,
    );
    const before = mappings.values();
    expect(before).toHaveLength(1);

    const signedIn = api(server, actor);
    await expectError(await api(server).call("POST", usersPath, { body }), 401, "unauthorized");
    for (const origin of [null, "https://invalid.example"]) {
      await expectError(
        await signedIn.call("POST", usersPath, { body, headers: { origin } }),
        403,
        "forbidden origin",
      );
    }
    await expectError(await signedIn.call("POST", usersPath, { body }), 410, "link_code_required");
    const malformed = await fetch(`${server.base}${usersPath}`, {
      method: "POST",
      headers: headersFor(server, actor, { "content-type": "application/json" }),
      body: "{",
    });
    await expectError(malformed, 410, "link_code_required");
    expect(mappings.values()).toEqual(before);
  } finally {
    await server.stop();
  }
});

test("C2-bridge-writes: session, Origin, step-up and organization authorization [phase:2] [slice:bridge]", async () => {
  const { server, admin, owner, member, foreign } = await fixture();
  try {
    const anonymous = api(server);
    await expectError(await anonymous.call("POST", path, { body: link }), 401, "unauthorized");
    await expectError(await anonymous.call("DELETE", ownLink), 401, "unauthorized");
    await expectError(
      await admin.call("POST", path, { body: link, headers: { origin: null } }),
      403,
      "forbidden origin",
    );
    await expectError(
      await admin.call("DELETE", ownLink, { headers: { origin: "https://invalid.example" } }),
      403,
      "forbidden origin",
    );
    await expectError(await owner.call("POST", path, { body: null }), 403, "step_up_required");
    await expectError(await member.call("POST", path, { body: link }), 403, "forbidden");
    await expectError(
      await admin.call("POST", `${path}?org=first`, {
        body: { ...link, channelId: "general-b", orgId: "org-a" },
      }),
      403,
      "forbidden",
    );
    await expectError(await foreign.call("DELETE", `${ownLink}?org=second`), 404, "not_found");
    await expectError(await member.call("DELETE", ownLink), 404, "not_found");
    expect(await owner.json("DELETE", `${path}/%6cegacy-a?org=second`)).toEqual({ ok: true });
    await expectError(await owner.call("DELETE", ownLink), 404, "not_found");
    expect(await admin.json("GET", `${path}?org=first`)).toEqual([]);
    expect(await foreign.json("GET", `${path}?org=second`)).toEqual([
      {
        id: "other-b",
        orgId: "org-b",
        channelId: "general-b",
        kind: "slack",
        externalId: "C200",
        createdAt: 1,
      },
    ]);
  } finally {
    await server.stop();
  }
});

async function expectInvalidLinks(admin: Api, long: string) {
  for (const body of [
    undefined,
    null,
    { ...link, channelId: [97] },
    { ...link, channelId: "" },
    { ...link, channelId: `${long}x` },
    { ...link, kind: 0 },
    { ...link, kind: " Slack " },
    { ...link, externalId: "\u00a0\ufeff" },
    { ...link, externalId: `${long}x` },
  ]) {
    await expectError(await admin.call("POST", path, { body }), 400, "invalid body");
  }
  for (const channelId of [" general-a ", "missing", long]) {
    await expectError(
      await admin.call("POST", path, { body: { ...link, channelId } }),
      404,
      "not_found",
    );
  }
  for (const channelId of ["dm-a", "group-a"]) {
    await expectError(
      await admin.call("POST", path, { body: { ...link, channelId } }),
      400,
      "only org, team and project channels can be bridged",
    );
  }
  await expectError(
    await admin.call("POST", path, { body: { ...link, externalId: " C200 " } }),
    409,
    "already linked",
  );
}

test("C2-bridge-writes: link validation, conflicts and persistence [phase:2] [slice:bridge]", async () => {
  const { server, admin, foreign } = await fixture();
  try {
    const long = "🧪".repeat(64);
    await expectInvalidLinks(admin, long);

    const started = Date.now();
    const attempts = await Promise.all([
      admin.call("POST", `${path}?org=second`, {
        body: { ...link, orgId: "org-b", externalId: "\u00a0C100\ufeff" },
      }),
      admin.call("POST", path, { body: link }),
    ]);
    expect(attempts.map(({ status }) => status).sort()).toEqual([201, 409]);
    const created = attempts.find(({ status }) => status === 201);
    const conflict = attempts.find(({ status }) => status === 409);
    if (!created || !conflict) throw new Error("two distinct link responses required");
    const { id } = (await created.json()) as { id: string };
    expect(id).toMatch(uuidV7);
    await expectError(conflict, 409, "already linked");

    const linked = [{ ...link, id }];
    for (const body of [
      { channelId: "team-channel-a", kind: "telegram", externalId: "C100" },
      { channelId: "project-channel-a", kind: "slack", externalId: long },
    ]) {
      const response = await admin.call("POST", path, { body });
      expect(response.status).toBe(201);
      const row = (await response.json()) as { id: string };
      expect(row).toEqual({ id: expect.stringMatching(uuidV7) });
      linked.push({ ...body, id: row.id });
    }
    const rows = await admin.json<
      Array<typeof link & { id: string; orgId: string; createdAt: number }>
    >("GET", `${path}?org=first`);
    expect(rows).toHaveLength(4);
    for (const expected of linked) {
      const row = rows.find((entry) => entry.id === expected.id);
      expect(row).toEqual({ ...expected, orgId: "org-a", createdAt: expect.any(Number) });
      expect(row?.createdAt).toBeGreaterThanOrEqual(started);
      expect(row?.createdAt).toBeLessThanOrEqual(Date.now());
    }
    await expectError(await foreign.call("DELETE", `${path}/${id}`), 404, "not_found");
    expect(await admin.json("DELETE", `${path}/${id}`)).toEqual({ ok: true });
    const relinked = await admin.call("POST", path, { body: link });
    expect(relinked.status).toBe(201);
    expect(await relinked.json()).toEqual({ id: expect.stringMatching(uuidV7) });
  } finally {
    await server.stop();
  }
});
