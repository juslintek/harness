// Run with bun: bun seed.ts <home dir>. Writes the user and session into harness.db before the server
// opens it, the way the conformance suite does. Also prints the fake agents (for HARNESS_TEST_AGENTS),
// a scratch git repo to run them in, and one pending approval that no live run waits on.
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { fakeAgent, scratchRepo } from "../../../../code/conformance/kit/fixtures.ts";
import { applyMigrations, openSeedDb, seedSession } from "../../../../code/conformance/kit/seed.ts";

const home = process.argv[2];
if (!home) throw new Error("usage: seed.ts <home dir>");
mkdirSync(home, { recursive: true });
const db = openSeedDb(join(home, "harness.db"));
applyMigrations(db);
const { userId, cookie } = seedSession(db, { admin: true, stepUp: true });

const now = Date.now();
db.query(
  `INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, ended_at, member_id, project_id)
   VALUES ('run-seeded', 'fake', '/r', 'seeded', 'completed', ?, ?, NULL, NULL)`,
).run(now - 1000, now - 500);
db.query(
  `INSERT INTO approvals (id, run_id, action, l1, l2, status, decided_by, created_at, expires_at, decided_at)
   VALUES ('ap-seeded', 'run-seeded', ?, ?, NULL, 'pending', NULL, ?, ?, NULL)`,
).run(
  JSON.stringify({ kind: "execute", command: "npm test", paths: [] }),
  JSON.stringify({ verdict: "ask", rule: "shell.unknown", reason: "needs ok", category: "shell" }),
  now,
  now + 24 * 60 * 60 * 1000,
);
db.close();

const marker = `macos-test-${crypto.randomUUID()}`;
const agents = [
  fakeAgent("fake", [{ say: "hello from the fake agent" }], marker),
  fakeAgent("hang", [{ say: "still here" }, { hang: true }], marker),
];
const repo = scratchRepo();
console.log(JSON.stringify({ userId, cookie, repo: repo.path, agents }));
