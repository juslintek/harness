import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const root = "/api/selfupdate/requests";
const id = "update:fixture";
const path = `${root}/${encodeURIComponent(id)}`;

async function fixture() {
  let admin!: SeededSession;
  let stepped!: SeededSession;
  let member!: SeededSession;
  const expected = {
    id,
    repo: "https://example.test/fixture.git",
    branch: "fixture",
    commitSha: "a".repeat(40),
    status: "awaiting_approval",
    reason: null,
    flaggedPaths: ["code/fixture.json"],
    createdBy: "",
    createdAt: 12,
    decidedBy: null,
    decidedAt: null,
    log: "fixture step completed\n",
  };
  const server = await boot({
    seed(db) {
      admin = seedSession(db, { admin: true });
      stepped = seedSession(db, { admin: true, stepUp: true });
      member = seedSession(db);
      expected.createdBy = admin.userId;
      db.run(
        `INSERT INTO update_requests (id, repo, branch, commit_sha, status, flagged_paths, created_by, created_at, log)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [
          id,
          expected.repo,
          expected.branch,
          expected.commitSha,
          expected.status,
          JSON.stringify(expected.flaggedPaths),
          expected.createdBy,
          expected.createdAt,
          expected.log,
        ],
      );
    },
  });
  return { server, admin, stepped, member, expected };
}

test("C2-selfupdate-status [phase:2] [slice:selfupdate] reads a request and permits one stepped-up denial", async () => {
  const { server, admin, stepped, member, expected } = await fixture();
  try {
    const plain = api(server, admin);
    const fresh = api(server, stepped);
    const deny = `${path}/deny`;
    expect((await api(server).call("GET", path)).status).toBe(401);
    expect((await api(server, member).call("GET", path)).status).toBe(403);
    expect((await plain.call("GET", `${root}/missing`)).status).toBe(404);
    expect(await plain.json("GET", path)).toEqual(expected);
    const old = await plain.call("POST", deny);
    expect(old.status).toBe(403);
    expect(await old.json()).toEqual({ error: "step_up_required" });
    const foreign = await fresh.call("POST", deny, { headers: { origin: "https://outside.test" } });
    expect(foreign.status).toBe(403);
    expect(await foreign.json()).toEqual({ error: "forbidden origin" });
    expect(await plain.json("GET", path)).toEqual(expected);
    const result = await fresh.json("POST", deny);
    expect(result).toEqual({
      ...expected,
      status: "denied",
      decidedBy: stepped.userId,
      decidedAt: expect.any(Number),
    });
    const replay = await fresh.call("POST", deny);
    expect(replay.status).toBe(409);
    expect(await replay.json()).toEqual({ error: "not_awaiting_approval" });
    expect(await plain.json("GET", path)).toEqual(result);
  } finally {
    await server.stop();
  }
});

test("C2-selfupdate-status [phase:2] [slice:selfupdate] checks authority and step-up before a missing denial", async () => {
  const { server, admin, stepped, member, expected } = await fixture();
  try {
    const missing = `${root}/missing/deny`;
    expect((await api(server).call("POST", missing)).status).toBe(401);
    expect((await api(server, member).call("POST", missing)).status).toBe(403);
    const stale = await api(server, admin).call("POST", missing);
    expect(stale.status).toBe(403);
    expect(await stale.json()).toEqual({ error: "step_up_required" });
    const fresh = await api(server, stepped).call("POST", missing);
    expect(fresh.status).toBe(404);
    expect(await fresh.json()).toEqual({ error: "not_found" });
    expect(await api(server, admin).json("GET", path)).toEqual(expected);
  } finally {
    await server.stop();
  }
});
