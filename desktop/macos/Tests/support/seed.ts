// Run with bun: bun seed.ts <home dir>. Writes the user and session into harness.db before the server
// opens it, the way the conformance suite does. Also prints the fake agents (for HARNESS_TEST_AGENTS),
// a scratch git repo to run them in, and one pending approval that no live run waits on.
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { fakeAgent, scratchRepo } from "../../../../code/conformance/kit/fixtures.ts";
import { applyMigrations, openSeedDb, seedSession } from "../../../../code/conformance/kit/seed.ts";
import { setHalted } from "../../../../code/src/server/features/runtimes/api.ts";
import { appendEvent } from "../../../../code/src/server/features/logs/api.ts";

const home = process.argv[2];
if (!home) throw new Error("usage: seed.ts <home dir>");
mkdirSync(home, { recursive: true });
const db = openSeedDb(join(home, "harness.db"));
const nowUser = process.argv[3];
if (nowUser) {
  const now = Date.now();
  setHalted(db, true);
  db.query("INSERT INTO orgs (id, slug, name, created_at) VALUES ('now-org', 'now', 'Now fixture', ?), ('other-org', 'other', 'Other fixture', ?)").run(now, now);
  db.query(`INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at)
            VALUES ('now-owner', 'now-org', 'human', ?, NULL, 'owner', 'Owner', 'owner', ?),
                   ('now-agent', 'now-org', 'agent', NULL, 'fake', 'agent', 'Agent', 'member', ?),
                   ('other-agent', 'other-org', 'agent', NULL, 'fake', 'agent', 'Agent', 'member', ?)`).run(nowUser, now, now, now);
  const wakeup = db.query(`INSERT INTO wakeups (id, member_id, reason, status, created_at, started_at, ended_at)
                           VALUES (?, ?, 'schedule', ?, ?, ?, ?)`);
  wakeup.run("queued", "now-agent", "pending", now, null, null);
  wakeup.run("working", "now-agent", "started", now - 1000, now, null);
  wakeup.run("finished", "now-agent", "failed", now - 2000, now - 1000, now);
  wakeup.run("hidden", "other-agent", "pending", now, null, null);
  db.close();
  process.exit(0);
}
applyMigrations(db);
const { userId, cookie } = seedSession(db, { admin: true, stepUp: true });

const { cookie: memberCookie } = seedSession(db);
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
const insertUsage = db.query(
  `INSERT INTO events
   (id, ts, agent, kind, gen_ai_request_model, gen_ai_usage_input_tokens, gen_ai_usage_output_tokens,
    cache_read_tokens, cache_write_tokens, reported_cost_usd)
   VALUES (?, ?, 'fixture-agent', 'usage', ?, ?, ?, ?, ?, ?)`,
);
insertUsage.run("usage-recent", now - 60_000, "recent-model", 100, 25, 10, 5, null);
insertUsage.run("usage-older", now - 8 * 86_400_000, "older-model", 120, 35, 20, 7, 0.00125);
appendEvent(db, {
  kind: "message",
  runId: "run-seeded",
  body: `${"padding ".repeat(20)}native build completed ${"tail ".repeat(30)}`,
  ts: now - 1000,
});
appendEvent(db, { kind: "tool_call", command: "printf build+status", ts: now });
db.close();

const marker = `macos-test-${crypto.randomUUID()}`;
const agents = [
  fakeAgent("fake", [{ say: "hello from the fake agent" }], marker),
  fakeAgent("hang", [{ say: "still here" }, { hang: true }], marker),
];
const repo = scratchRepo();
console.log(JSON.stringify({ userId, cookie, memberCookie, repo: repo.path, agents }));
