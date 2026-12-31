import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const providers = "/api/auth/oidc/providers";
const issuer = "https://oidc.example.test";
const fixtureSecret = "synthetic-oidc-client-secret";
const base = { name: "Synthetic provider", issuer, clientId: "harness-fixture" };
const input = { ...base, name: " Synthetic provider ", clientSecret: fixtureSecret };
const existingKey = { openai: "synthetic-unrelated-secret" };
type Provider = typeof base & {
  id: string;
  createdAt: number;
  enabled: boolean;
  hasSecret: boolean;
};

function seed(db: Database) {
  const admin = seedSession(db, { admin: true, stepUp: true });
  const unverified = seedSession(db, { admin: true });
  const stale = seedSession(db, { admin: true, stepUp: true });
  const member = seedSession(db, { stepUp: true });
  db.run("UPDATE sessions SET step_up_at = ? WHERE id = ?", [1, stale.sessionId]);
  db.run("INSERT INTO oidc_identities (user_id, issuer, sub, created_at) VALUES (?, ?, ?, ?)", [
    member.userId,
    issuer,
    "synthetic-subject",
    10,
  ]);
  return { admin, unverified, stale, member };
}

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

async function expectRefusals(
  server: Booted,
  sessions: ReturnType<typeof seed>,
  identityPath: string,
): Promise<void> {
  const { admin, unverified, stale, member } = sessions;
  const anon = api(server);
  const steppedUp = api(server, admin);
  const missingProvider = `${providers}/unknown-provider`;
  for (const [method, path, body] of [
    ["POST", providers, input],
    ["DELETE", missingProvider, undefined],
    ["DELETE", identityPath, undefined],
  ] as const) {
    await expectError(await anon.call(method, path, { body }), 401, "unauthorized");
    await expectError(await api(server, member).call(method, path, { body }), 403, "forbidden");
    for (const session of [unverified, stale]) {
      await expectError(
        await api(server, session).call(method, path, { body }),
        403,
        "step_up_required",
      );
    }
    for (const origin of [null, "https://foreign.example.test"]) {
      await expectError(
        await steppedUp.call(method, path, { body, headers: { origin } }),
        403,
        "forbidden origin",
      );
    }
  }

  for (const patch of [
    { issuer: "http://oidc.example.test" },
    { issuer: "https://user:password@oidc.example.test" },
    { issuer: "https://oidc.example.test/#fragment" },
    { name: " " },
    { name: "a".repeat(81) },
    { clientId: "" },
    { clientSecret: null },
    { clientSecret: "" },
    { enabled: "true" },
  ]) {
    await expectError(
      await steppedUp.call("POST", providers, { body: { ...input, ...patch } }),
      400,
      "invalid body",
    );
  }
  expect(await anon.json("GET", `${providers}/public`)).toEqual([]);
}

async function createDisabledProvider(client: Api): Promise<string> {
  const disabled = await client.call("POST", providers, {
    body: { ...base, issuer: "http://127.0.0.1:49152", enabled: false },
  });
  expect(disabled.status).toBe(201);
  const disabledProvider = (await disabled.json()) as { id: string };
  expect(disabledProvider).toMatchObject({
    issuer: "http://127.0.0.1:49152",
    enabled: false,
    hasSecret: false,
  });
  return disabledProvider.id;
}

test("C2-oidc-admin: provider writes and issuer pin management [phase:2] [slice:auth]", async () => {
  let sessions!: ReturnType<typeof seed>;
  const server = await boot({
    seed: (db) => {
      sessions = seed(db);
    },
  });
  try {
    const { admin, member } = sessions;
    const anon = api(server);
    const steppedUp = api(server, admin);
    const identityPath = `/api/auth/oidc/users/%${member.userId.charCodeAt(0).toString(16)}${member.userId.slice(1)}/identity`;
    await expectRefusals(server, sessions, identityPath);

    const store = join(server.home, "secrets.json");
    writeFileSync(store, JSON.stringify(existingKey), { mode: 0o600 });
    const creation = await steppedUp.call("POST", providers, { body: input });
    expect(creation.status).toBe(201);
    const created = (await creation.json()) as Provider;
    expect(created.id).toMatch(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/);
    expect(created.createdAt).toBeGreaterThan(0);
    expect(created).toEqual({
      ...base,
      id: created.id,
      createdAt: created.createdAt,
      enabled: true,
      hasSecret: true,
    });
    expect(JSON.parse(readFileSync(store, "utf8"))).toEqual({
      ...existingKey,
      [`oidc.${created.id}`]: fixtureSecret,
    });
    expect(await steppedUp.json("GET", providers)).toEqual([created]);
    expect(await anon.json("GET", `${providers}/public`)).toEqual([
      { id: created.id, name: base.name },
    ]);

    const disabledId = await createDisabledProvider(steppedUp);
    expect(await anon.json("GET", `${providers}/public`)).toEqual([
      { id: created.id, name: base.name },
    ]);

    const providerPath = `${providers}/%${created.id.charCodeAt(0).toString(16)}${created.id.slice(1)}`;
    expect(await steppedUp.json("DELETE", providerPath)).toEqual({ ok: true });
    expect(JSON.parse(readFileSync(store, "utf8"))).toEqual(existingKey);
    await expectError(await steppedUp.call("DELETE", providerPath), 404, "unknown provider");
    expect(await anon.json("GET", `${providers}/public`)).toEqual([]);
    expect(await steppedUp.json("GET", identityPath)).toEqual([
      { userId: member.userId, issuer, sub: "synthetic-subject", createdAt: 10 },
    ]);

    expect(await steppedUp.json("DELETE", `${providers}/${disabledId}`)).toEqual({
      ok: true,
    });
    expect(await steppedUp.json("DELETE", identityPath)).toEqual({ ok: true });
    expect(await steppedUp.json("GET", identityPath)).toEqual([]);
    await expectError(await steppedUp.call("DELETE", identityPath), 404, "no pin");
  } finally {
    await server.stop();
  }
});

async function expectRevokedMutationRollsBack(steppedUp: Api, store: string): Promise<void> {
  const created = await steppedUp.json<Provider>("POST", providers, {
    body: { ...input, name: "Revoke admin during delete" },
  });
  const originalStore = readFileSync(store, "utf8");
  await expectError(
    await steppedUp.call("DELETE", `${providers}/${created.id}`),
    401,
    "unauthorized",
  );
  expect(await steppedUp.json<Provider[]>("GET", providers)).toContainEqual(created);
  expect(JSON.parse(readFileSync(store, "utf8"))).toEqual(JSON.parse(originalStore));
}

async function expectCleanupCanRetry(steppedUp: Api, store: string): Promise<void> {
  const before = JSON.parse(readFileSync(store, "utf8"));
  const created = await steppedUp.json<Provider>("POST", providers, {
    body: { ...input, name: "Retry credential cleanup" },
  });
  const after = readFileSync(store, "utf8");
  const path = `${providers}/${created.id}`;
  writeFileSync(store, "{malformed-synthetic-store");
  expect((await steppedUp.call("DELETE", path)).status).toBe(500);
  writeFileSync(store, after);
  expect(await steppedUp.json<Provider[]>("GET", providers)).not.toContainEqual(created);
  await expectError(await steppedUp.call("DELETE", path), 404, "unknown provider");
  expect(JSON.parse(readFileSync(store, "utf8"))).toEqual(before);
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-oidc-admin: Zig rolls back database and secret failures [phase:2] [slice:auth]",
  async () => {
    let sessions!: ReturnType<typeof seed>;
    const server = await boot({
      seed: (db) => {
        sessions = seed(db);
        db.exec(`
          CREATE TABLE oidc_commit_guard (user_id TEXT REFERENCES users(id) DEFERRABLE INITIALLY DEFERRED);
          CREATE TRIGGER reject_oidc_insert AFTER INSERT ON oidc_providers WHEN NEW.name = 'Reject commit'
          BEGIN INSERT INTO oidc_commit_guard VALUES ('missing-user'); END;
          CREATE TRIGGER reject_oidc_delete AFTER DELETE ON oidc_providers WHEN OLD.name = 'Synthetic provider'
          BEGIN INSERT INTO oidc_commit_guard VALUES ('missing-user'); END;
          CREATE TRIGGER revoke_oidc_admin AFTER DELETE ON oidc_providers
          WHEN OLD.name = 'Revoke admin during delete'
          BEGIN UPDATE sessions SET revoked_at = 1
            WHERE user_id IN (SELECT id FROM users WHERE instance_admin = 1); END;
        `);
      },
    });
    try {
      const steppedUp = api(server, sessions.admin);
      const anon = api(server);
      const store = join(server.home, "secrets.json");
      writeFileSync(store, JSON.stringify(existingKey), { mode: 0o600 });
      const rejectInsert = await steppedUp.call("POST", providers, {
        body: { ...input, name: "Reject commit" },
      });
      expect(rejectInsert.status).toBe(500);
      expect(await rejectInsert.text()).toBe("Internal Server Error");
      expect(await anon.json("GET", `${providers}/public`)).toEqual([]);
      expect(JSON.parse(readFileSync(store, "utf8"))).toEqual(existingKey);

      const created = await steppedUp.json<{ id: string }>("POST", providers, { body: input });
      const expectedPublic = [{ id: created.id, name: base.name }];
      const originalStore = readFileSync(store, "utf8");
      writeFileSync(store, "{malformed-synthetic-store");
      expect((await steppedUp.call("POST", providers, { body: input })).status).toBe(500);
      expect((await steppedUp.call("DELETE", `${providers}/${created.id}`)).status).toBe(500);
      expect(await anon.json("GET", `${providers}/public`)).toEqual(expectedPublic);
      writeFileSync(store, originalStore);

      const rejectDelete = await steppedUp.call("DELETE", `${providers}/${created.id}`);
      expect(rejectDelete.status).toBe(500);
      expect(await rejectDelete.text()).toBe("Internal Server Error");
      expect(await anon.json("GET", `${providers}/public`)).toEqual(expectedPublic);
      expect(JSON.parse(readFileSync(store, "utf8"))).toEqual(JSON.parse(originalStore));

      await expectCleanupCanRetry(steppedUp, store);
      await expectRevokedMutationRollsBack(steppedUp, store);
    } finally {
      await server.stop();
    }
  },
);
