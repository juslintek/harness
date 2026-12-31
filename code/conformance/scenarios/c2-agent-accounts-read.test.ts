import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/agents/codex/accounts";
const storedDefault = {
  id: "default:codex",
  runtime: "codex",
  kind: "login",
  label: "default",
  home: null,
  state: "unknown",
  identityHint: null,
  maxConcurrent: 1,
  priority: 0,
  exhaustedUntil: null,
  lastProbeAt: null,
  createdAt: 10,
  updatedAt: 10,
};
const named = {
  ...storedDefault,
  id: "named-a",
  kind: "api_key",
  label: "Fixture account",
  home: "/fixture/account-home",
  state: "active",
  identityHint: "fixture@example.test",
  maxConcurrent: 3,
  priority: 2,
  exhaustedUntil: 30,
  lastProbeAt: 24,
  createdAt: 20,
  updatedAt: 25,
};
const removed = { ...named, id: "named-b", label: "Removed fixture", state: "removed" };
const newer = { ...named, id: "named-0", label: "Newer fixture", createdAt: 21 };

test("C2-agent-accounts-read [phase:2] [slice:agents] returns only stored rows to an instance admin", async () => {
  let admin: SeededSession | undefined;
  let plain: SeededSession | undefined;
  const server = await boot({
    seed(db) {
      admin = seedSession(db, { admin: true });
      plain = seedSession(db);
      const insert = db.query(`
        INSERT INTO agent_accounts (id, runtime, kind, label, home, state, identity_hint,
          max_concurrent, priority, exhausted_until, last_probe_at, created_at, updated_at,
          exhaustion_streak)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 7)
      `);
      for (const row of [
        storedDefault,
        removed,
        newer,
        named,
        { ...named, id: "hidden", runtime: "missing" },
      ]) {
        insert.run(
          row.id,
          row.runtime,
          row.kind,
          row.label,
          row.home,
          row.state,
          row.identityHint,
          row.maxConcurrent,
          row.priority,
          row.exhaustedUntil,
          row.lastProbeAt,
          row.createdAt,
          row.updatedAt,
        );
      }
    },
  });
  const owner = api(server, admin);
  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    const forbidden = await api(server, plain).call("GET", path);
    expect(forbidden.status).toBe(403);
    expect(await forbidden.json()).toEqual({ error: "forbidden" });
    expect(await owner.json("GET", path)).toEqual([named, removed, newer, storedDefault]);
    expect(await owner.json("GET", "/api/agents/%63odex/accounts")).toEqual([
      named,
      removed,
      newer,
      storedDefault,
    ]);
    expect(await owner.json("GET", "/api/agents/claude/accounts")).toEqual([]);
    const unknown = await owner.call("GET", "/api/agents/missing/accounts");
    expect(unknown.status).toBe(404);
    expect(await unknown.json()).toEqual({ error: "unknown agent" });
  } finally {
    await server.stop();
  }
});
