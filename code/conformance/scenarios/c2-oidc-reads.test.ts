import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const providersPath = "/api/auth/oidc/providers";
const providers = [
  {
    id: "z-first",
    name: "First",
    issuer: "https://first.example.test",
    clientId: "first-client",
    enabled: true,
    createdAt: 10,
  },
  {
    id: "a-disabled",
    name: "Disabled",
    issuer: "https://disabled.example.test",
    clientId: "disabled-client",
    enabled: false,
    createdAt: 20,
  },
  {
    id: "b-second",
    name: "Second",
    issuer: "https://second.example.test",
    clientId: "second-client",
    enabled: true,
    createdAt: 20,
  },
] as const;
const identity = { issuer: providers[0].issuer, sub: "example-subject", createdAt: 30 };

function seed(db: Database) {
  const admin = seedSession(db, { admin: true, stepUp: true });
  const stale = seedSession(db, { admin: true, stepUp: true });
  const unverified = seedSession(db, { admin: true });
  const member = seedSession(db, { stepUp: true });
  db.run("UPDATE sessions SET step_up_at = ? WHERE id = ?", [1, stale.sessionId]);
  for (const provider of [...providers].reverse()) {
    db.run(
      "INSERT INTO oidc_providers (id, name, issuer, client_id, enabled, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      [
        provider.id,
        provider.name,
        provider.issuer,
        provider.clientId,
        Number(provider.enabled),
        provider.createdAt,
      ],
    );
  }
  db.run("INSERT INTO oidc_identities (user_id, issuer, sub, created_at) VALUES (?, ?, ?, ?)", [
    member.userId,
    identity.issuer,
    identity.sub,
    identity.createdAt,
  ]);
  return { admin, stale, unverified, member };
}

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-oidc-reads: provider projections and step-up protected pins [phase:2] [slice:auth]", async () => {
  let sessions!: ReturnType<typeof seed>;
  const server = await boot({
    seed: (db) => {
      sessions = seed(db);
    },
  });

  try {
    const { admin, stale, unverified, member } = sessions;
    const anon = api(server);
    const steppedUp = api(server, admin);
    const userId = `%${member.userId.charCodeAt(0).toString(16)}${member.userId.slice(1)}`;
    const identityPath = `/api/auth/oidc/users/${userId}/identity`;
    for (const path of [providersPath, identityPath]) {
      await expectError(await anon.call("GET", path), 401, "unauthorized");
      await expectError(await api(server, member).call("GET", path), 403, "forbidden");
      await expectError(await api(server, unverified).call("GET", path), 403, "step_up_required");
      await expectError(await api(server, stale).call("GET", path), 403, "step_up_required");
    }

    expect(await steppedUp.json("GET", providersPath, { headers: { origin: null } })).toEqual(
      providers.map((provider) => ({ ...provider, hasSecret: false })),
    );
    const secretStore = join(server.home, "secrets.json");
    writeFileSync(
      secretStore,
      JSON.stringify({
        "oidc.z-first": "synthetic-first-secret",
        "oidc.b-second": "",
        "oidc.a-disabled": "synthetic-disabled-secret",
      }),
      { mode: 0o600 },
    );
    expect(await steppedUp.json("GET", providersPath)).toEqual(
      providers.map((provider) => ({ ...provider, hasSecret: provider.id !== "b-second" })),
    );
    writeFileSync(secretStore, "{invalid-synthetic-store");
    const unreadable = await steppedUp.call("GET", providersPath);
    expect(unreadable.status).toBe(500);
    expect(await unreadable.text()).toBe("Internal Server Error");
    expect(
      await anon.json("GET", `${providersPath}/public`, {
        headers: { origin: "https://foreign.example.test" },
      }),
    ).toEqual([
      { id: "z-first", name: "First" },
      { id: "b-second", name: "Second" },
    ]);

    expect(await steppedUp.json("GET", identityPath)).toEqual([
      { ...identity, userId: member.userId },
    ]);
    expect(await steppedUp.json("GET", "/api/auth/oidc/users/unknown-user/identity")).toEqual([]);
  } finally {
    await server.stop();
  }
});
