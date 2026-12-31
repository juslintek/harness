import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/quota";
const body = { provider: "codex", window: "day", usedPercent: 78 };
const namedAccount = "account-🧪";

test("C2-quota-write [phase:2] [slice:usage] preserves named and default account observations", async () => {
  let session: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      session = seedSession(db, { admin: true });
    },
  });
  const admin = api(server, session);
  try {
    expect(await admin.json("POST", path, { body: { ...body, accountId: namedAccount } })).toEqual({
      ok: true,
    });
    expect(await admin.json("POST", path, { body: { ...body, usedPercent: 37 } })).toEqual({
      ok: true,
    });
    expect(await admin.json("GET", path)).toMatchObject([
      {
        provider: "codex",
        accountId: namedAccount,
        window: "day",
        usedPercent: 78,
        source: "manual",
      },
      {
        provider: "codex",
        accountId: "default:codex",
        window: "day",
        usedPercent: 37,
        source: "manual",
      },
      { provider: "claude", accountId: "default:claude", window: "unknown" },
      { provider: "agy", accountId: "default:agy", window: "unknown" },
    ]);
    for (const accountId of [null, "", "default:claude", "🧪".repeat(101)]) {
      const response = await admin.call("POST", path, { body: { ...body, accountId } });
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ error: "invalid body" });
    }
  } finally {
    await server.stop();
  }
});
