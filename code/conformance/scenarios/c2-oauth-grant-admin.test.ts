import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import type { GrantView } from "../../src/shared/oauth";
import { api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const grantsPath = "/api/oauth/grants";
const clientPath = "/api/oauth/clients";
const ownFirst: GrantView = {
  id: "ada-first",
  clientName: "Example Desktop",
  orgId: "first",
  orgName: "First",
  scopes: ["board", "chat"],
  createdAt: 10,
};
const ownSecond: GrantView = {
  ...ownFirst,
  id: "ada-second",
  orgId: "second",
  orgName: "Second",
  createdAt: 20,
};
const foreign: GrantView = {
  ...ownFirst,
  id: "bob-first",
  createdAt: 30,
};

function seedGrants(db: Database, ada: SeededSession, bob: SeededSession): void {
  db.exec(`
    PRAGMA foreign_keys = ON;
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('first', 'first', 'First', 1), ('second', 'second', 'Second', 1);
    INSERT INTO oauth_clients (id, name, redirect_uris, created_at) VALUES
      ('example-client', 'Example Desktop', '[]', 1);
  `);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES ('ada-a', 'first', 'human', ?, 'ada', 'Ada', 'member', 1),
            ('ada-b', 'second', 'human', ?, 'ada', 'Ada', 'viewer', 1),
            ('bob-a', 'first', 'human', ?, 'bob', 'Bob', 'admin', 1),
            ('departed', 'second', 'human', ?, 'departed', 'Departed', 'member', 1)`,
    [ada.userId, ada.userId, bob.userId, bob.userId],
  );
  db.exec(`
    INSERT INTO oauth_tokens
      (hash, kind, client_id, member_id, org_id, scopes, expires_at, revoked_at, created_at, family)
    VALUES
      ('old-access', 'access', 'example-client', 'ada-a', 'first', 'board chat', 1, NULL, 10, 'ada-first'),
      ('live-access', 'access', 'example-client', 'ada-a', 'first', 'board chat', 4102444800000, NULL, 11, 'ada-first'),
      ('live-refresh', 'refresh', 'example-client', 'ada-a', 'first', 'board chat', 4102444800000, NULL, 12, 'ada-first'),
      ('second-org', 'refresh', 'example-client', 'ada-b', 'second', 'board chat', 4102444800000, NULL, 20, 'ada-second'),
      ('other-owner', 'access', 'example-client', 'bob-a', 'first', 'board chat', 4102444800000, NULL, 30, 'bob-first'),
      ('expired', 'refresh', 'example-client', 'ada-a', 'first', 'board chat', 1, NULL, 40, 'expired'),
      ('revoked', 'access', 'example-client', 'ada-a', 'first', 'board chat', 4102444800000, 50, 50, 'revoked'),
      ('departed-token', 'access', 'example-client', 'departed', 'second', 'board chat', 4102444800000, NULL, 60, 'departed');
    DELETE FROM members WHERE id = 'departed';
  `);
}

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

function expectRevocations(home: string): void {
  const db = openSeedDb(join(home, "harness.db"));
  try {
    const rows = db
      .query<{ hash: string; revoked_at: number | null }, []>(
        "SELECT hash, revoked_at FROM oauth_tokens ORDER BY hash",
      )
      .all();
    expect(rows).toEqual([
      { hash: "expired", revoked_at: expect.any(Number) },
      { hash: "live-access", revoked_at: expect.any(Number) },
      { hash: "live-refresh", revoked_at: expect.any(Number) },
      { hash: "old-access", revoked_at: expect.any(Number) },
      { hash: "other-owner", revoked_at: null },
      { hash: "revoked", revoked_at: 50 },
      { hash: "second-org", revoked_at: null },
    ]);
    const firstFamily = rows.filter((row) =>
      ["live-access", "live-refresh", "old-access"].includes(row.hash),
    );
    expect(new Set(firstFamily.map((row) => row.revoked_at)).size).toBe(1);
  } finally {
    db.close();
  }
}

test("C2-oauth-grant-admin: client names, own grants and family revocation [phase:2] [slice:oauth]", async () => {
  let ada!: SeededSession;
  let bob!: SeededSession;
  const server = await boot({
    seed(db) {
      ada = seedSession(db);
      bob = seedSession(db, { admin: true });
      seedGrants(db, ada, bob);
    },
  });
  const mine = api(server, ada);
  const other = api(server, bob);
  const anon = api(server);
  const familyPath = `${grantsPath}/ada-%66irst`;

  try {
    await expectError(await anon.call("GET", grantsPath), 401, "unauthorized");
    await expectError(await anon.call("GET", `${clientPath}/example-client`), 401, "unauthorized");
    await expectError(await anon.call("DELETE", familyPath), 401, "unauthorized");
    expect(
      await mine.json("GET", `${clientPath}/example-%63lient`, { headers: { origin: null } }),
    ).toEqual({ name: "Example Desktop" });
    await expectError(await mine.call("GET", `${clientPath}/unknown`), 404, "not_found");
    await expectError(
      await mine.call("GET", grantsPath, { headers: { authorization: "Bearer fake-oauth-token" } }),
      401,
      "unauthorized",
    );

    expect(await mine.json("GET", grantsPath)).toEqual([ownSecond, ownFirst]);
    expect(await other.json("GET", grantsPath)).toEqual([foreign]);
    await expectError(await other.call("DELETE", familyPath), 404, "not_found");
    await expectError(
      await mine.call("DELETE", familyPath, { headers: { origin: "https://foreign.example" } }),
      403,
      "forbidden origin",
    );
    await expectError(
      await mine.call("DELETE", familyPath, { headers: { origin: null } }),
      403,
      "forbidden origin",
    );
    expect(await mine.json("GET", grantsPath)).toEqual([ownSecond, ownFirst]);

    expect(await mine.json("DELETE", familyPath)).toEqual({ ok: true });
    await expectError(await mine.call("DELETE", familyPath), 404, "not_found");
    await expectError(await mine.call("DELETE", `${grantsPath}/revoked`), 404, "not_found");
    expect(await mine.json("DELETE", `${grantsPath}/expired`)).toEqual({ ok: true });
    expect(await mine.json("GET", grantsPath)).toEqual([ownSecond]);
    expect(await other.json("GET", grantsPath)).toEqual([foreign]);
    expectRevocations(server.home);
  } finally {
    await server.stop();
  }
});
