import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { type Api, api, until } from "../kit/client";
import { fakeAgent, lazyRepo } from "../kit/fixtures";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const unavailableStates = [
  "pending",
  "logged_out",
  "probe_failed",
  "disabled",
  "removing",
  "removed",
];
const managedHome = "/fixture/managed";
const path = "/api/runs";

function seedAccounts(db: Database, zig: boolean): void {
  const insert = db.query(`
    INSERT INTO agent_accounts (id, runtime, kind, label, home, state, created_at, updated_at)
    VALUES (?, ?, ?, ?, ?, ?, 1, 1)
  `);
  insert.run("default:fake", "fake", "login", "default", null, "unknown");
  insert.run("default:other", "other", "login", "default", null, "active");
  insert.run("managed", "fake", "login", "managed", managedHome, "active");
  for (const state of unavailableStates) {
    insert.run(state, "fake", "login", state, managedHome, state);
  }
  if (zig) {
    insert.run("named-no-home", "fake", "login", "named-no-home", null, "active");
    insert.run("default:wrong-kind", "wrong-kind", "api_key", "default", null, "active");
    insert.run("default:wrong-home", "wrong-home", "login", "default", managedHome, "active");
  }
}

async function expectCompleted(owner: Api, db: Database, body: object, accountId: string | null) {
  const response = await owner.call("POST", path, { body });
  expect(response.status).toBe(201);
  const { id } = (await response.json()) as { id: string };
  await until(async () => {
    const list = await owner.json<{ id: string; state: string }[]>("GET", path);
    return list.some((row) => row.id === id && row.state === "completed");
  }, "the fixture run to complete");
  expect(db.query("SELECT account_id FROM runs WHERE id = ?").get(id)).toEqual({
    account_id: accountId,
  });
}

test("C1-run-account-selection: explicit accounts are validated before a run is recorded [phase:1] [slice:runs]", async () => {
  const zig = process.env.HARNESS_TARGET === "zig";
  const repo = lazyRepo();
  let session: SeededSession | undefined;
  const marker = `conformance-account-${crypto.randomUUID()}`;
  const agentIds = ["fake", "unseeded", ...(zig ? ["wrong-kind", "wrong-home"] : [])];
  const checkout = repo.path();
  try {
    const server = await boot({
      env: { HOME: checkout },
      agents: agentIds.map((id) => fakeAgent(id, [{ say: "fixture" }], marker)),
      seed(db) {
        session = seedSession(db, { admin: true, stepUp: true });
        seedAccounts(db, zig);
      },
    });
    try {
      const owner = api(server, session);
      const request = { agentId: "fake", repo: checkout, prompt: "say fixture" };
      const expectRejection = async (
        accountId: unknown,
        status: number,
        error: string,
        agentId = "fake",
      ) => {
        const result = await owner.call("POST", path, { body: { ...request, agentId, accountId } });
        expect(result.status).toBe(status);
        expect(await result.json()).toEqual({ error });
      };
      for (const invalid of [null, 1, [], "", "🙂".repeat(101)]) {
        await expectRejection(invalid, 400, "invalid body");
      }
      await expectRejection("🙂".repeat(100), 404, "account unavailable: unknown");
      await expectRejection("default:unseeded", 404, "account unavailable: unknown", "unseeded");
      await expectRejection(
        "default:other",
        409,
        "account unavailable: belongs to another runtime",
      );
      for (const state of unavailableStates) {
        await expectRejection(state, 409, `account unavailable: ${state}`);
      }
      const isolation = "account unavailable: runtime cannot isolate logins";
      await expectRejection("managed", 409, isolation);
      if (zig) {
        await expectRejection("named-no-home", 409, isolation);
        await expectRejection("default:wrong-kind", 409, isolation, "wrong-kind");
        await expectRejection("default:wrong-home", 409, isolation, "wrong-home");
      }

      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      expect(db.query("SELECT id FROM runs").all()).toEqual([]);
      await expectCompleted(owner, db, { ...request, accountId: "default:fake" }, "default:fake");
      await expectCompleted(owner, db, request, zig ? null : "default:fake");
    } finally {
      await server.stop();
    }
  } finally {
    repo.remove();
  }
});
