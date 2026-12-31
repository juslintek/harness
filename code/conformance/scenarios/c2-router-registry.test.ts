import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

test("C2-router-registry lists priced models for instance admins [phase:2] [slice:router]", async () => {
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({
    seed(db) {
      sessions.admin = seedSession(db, { admin: true });
      sessions.member = seedSession(db);
      db.exec(`
        INSERT INTO model_registry VALUES
          ('zed lab', 'z', 'Zed', 0.1, 0.25, 0, 100000, 1, 0, 7),
          ('alpha', 'b', 'Beta', 2, 4, NULL, NULL, 0, 1, 8),
          ('alpha', 'a', 'First', 2, 4, NULL, NULL, 0, 1, 8);
      `);
    },
  });
  const path = "/api/router/registry";
  const alpha = {
    provider: "alpha",
    modelId: "a",
    name: "First",
    inputUsdMtok: 2,
    outputUsdMtok: 4,
    cacheReadUsdMtok: null,
    contextWindow: null,
    toolCall: false,
    reasoning: true,
    fetchedAt: 8,
  };
  const zed = {
    provider: "zed lab",
    modelId: "z",
    name: "Zed",
    inputUsdMtok: 0.1,
    outputUsdMtok: 0.25,
    cacheReadUsdMtok: 0,
    contextWindow: 100000,
    toolCall: true,
    reasoning: false,
    fetchedAt: 7,
  };

  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    expect((await api(server, sessions.member).call("GET", path)).status).toBe(403);
    const admin = api(server, sessions.admin);
    const refresh = `${path}/refresh`;
    expect((await api(server).call("POST", refresh)).status).toBe(401);
    expect((await api(server, sessions.member).call("POST", refresh)).status).toBe(403);
    const rejected = await admin.call("POST", refresh, {
      headers: { origin: "http://example.test" },
    });
    expect(rejected.status).toBe(403);
    expect(await admin.json("GET", `${path}?extra=1`)).toEqual([
      alpha,
      { ...alpha, modelId: "b", name: "Beta" },
      zed,
    ]);
    expect(await admin.json("GET", `${path}?%70rovider=zed+lab&provider=alpha`)).toEqual([zed]);
    expect(await admin.json("GET", `${path}?provider&provider=alpha`)).toEqual([]);
    expect(await admin.json("GET", `${path}?provider=%GG`)).toEqual([]);
  } finally {
    await server.stop();
  }
});
