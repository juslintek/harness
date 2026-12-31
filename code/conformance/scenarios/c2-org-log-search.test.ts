import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { OrgLogHit } from "../../src/shared/logs";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO projects (id, org_id, key, name, created_at) VALUES
      ('home-project', 'home', 'HOME', 'Home', 1), ('hidden', 'foreign', 'HID', 'Hidden', 1),
      ('shared', 'foreign', 'SHR', 'Shared', 1);
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('grant', 'shared', 'home', 'read', 'foreign-admin', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
      ('agent', 'home', 'agent', 'fake', 'helper', 'Helper', 'member', 1);
    INSERT INTO tasks
      (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
      VALUES ('task', 'home', 'home-project', 6, 'Example', 'todo', 1, 'user', 1, 1);
    INSERT INTO runs (id, org_id, project_id, task_id, member_id, repo, agent_id, prompt, state, created_at) VALUES
      ('home-run', 'home', 'home-project', 'task', 'agent', '/home/repo', 'fake', '', 'completed', 1),
      ('shared-run', 'home', 'shared', NULL, 'agent', '/shared/repo', 'fake', '', 'completed', 1),
      ('hidden-run', 'home', 'hidden', NULL, 'agent', '/hidden/repo', 'fake', '', 'completed', 1),
      ('dm-run', 'home', NULL, NULL, NULL, '/scratch', 'fake', '', 'completed', 1),
      ('foreign-run', 'foreign', 'shared', NULL, 'agent', '/shared/repo', 'fake', '', 'completed', 1);
    INSERT INTO events (rowid, id, run_id, kind, ts, command) VALUES
      (11, 'build', 'home-run', 'tool_call', 8, NULL),
      (12, 'transcript', 'home-run', 'message', 9, NULL),
      (13, 'command', 'shared-run', 'tool_call', 8, 'make predeploycheck'),
      (14, 'hidden', 'hidden-run', 'tool_call', 10, NULL),
      (15, 'dm', 'dm-run', 'tool_call', 10, NULL),
      (16, 'foreign', 'foreign-run', 'tool_call', 10, NULL);
    INSERT INTO pending_payloads (event_rowid, run_id, body) SELECT rowid, run_id, id || ' deploy' FROM events;
    INSERT INTO events_fts (rowid, body) SELECT event_rowid, body FROM pending_payloads;
    INSERT INTO commands_fts (rowid, text) VALUES (13, 'make predeploycheck');
    WITH RECURSIVE seq(n) AS (VALUES(100) UNION ALL SELECT n + 1 FROM seq WHERE n < 5100)
      INSERT INTO events (rowid, id, run_id, kind, ts) SELECT n, 'noise-' || n, 'foreign-run', 'tool_call', n FROM seq;
    INSERT INTO events_fts (rowid, body) SELECT rowid, 'deploy' FROM events WHERE rowid >= 100;
  `);
  const sessions: Record<string, SeededSession> = {};
  for (const [member, org, role] of [
    ["admin", "home", "admin"],
    ["member", "home", "member"],
    ["viewer", "home", "viewer"],
    ["foreign-admin", "foreign", "owner"],
  ] as const) {
    const session = seedSession(db);
    sessions[member] = session;
    db.run(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
      [member, org, session.userId, member, member, role],
    );
  }
  return sessions;
}

const path = "/api/orgs/home/logs/search";
test("C2-org-log-search [phase:2] [slice:logs] filters both indexes before pagination", async () => {
  let sessions: ReturnType<typeof seed> = {};
  const server = await boot({ seed: (db) => (sessions = seed(db)) });
  const admin = api(server, sessions.admin);
  const member = api(server, sessions.member);
  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    expect(
      (await api(server, sessions["foreign-admin"]).call("GET", `${path}?kind=bad`)).status,
    ).toBe(404);
    expect((await api(server, sessions.viewer).call("GET", `${path}?kind=bad`)).status).toBe(403);
    for (const [query, error] of [
      ["kind=bad&before=", "invalid kind"],
      ["before=", "invalid before"],
      ["beforeRowid=9007199254740992", "invalid before"],
    ]) {
      const bad = await admin.call("GET", `${path}?${query}`);
      expect(bad.status).toBe(400);
      expect(await bad.json()).toEqual({ error });
    }
    const ids = (hits: OrgLogHit[]) => hits.map((hit) => hit.id);
    expect(ids(await admin.json("GET", `${path}?q=deploy`))).toEqual([
      "dm",
      "transcript",
      "command",
      "build",
    ]);
    const matches = await member.json<OrgLogHit[]>("GET", `${path}?q=deploy`);
    expect(ids(matches)).toEqual(["command", "build"]);
    expect(ids(await member.json("GET", `${path}?q=predeploy`))).toEqual(["command"]);
    expect(matches[1]).toEqual({
      rowid: 11,
      id: "build",
      runId: "home-run",
      kind: "tool_call",
      ts: 8,
      snippet: "build deploy",
      memberHandle: "helper",
      taskId: "task",
      projectId: "home-project",
      taskNumber: 6,
    });
    expect(ids(await member.json("GET", `${path}?q=deploy&before=8e0&beforeRowid=0xd`))).toEqual([
      "build",
    ]);
    expect(await member.json("GET", `${path}?q=deploy&kind=message`)).toEqual([]);
    expect(ids(await admin.json("GET", `${path}?q=deploy&member=agent&kind=message`))).toEqual([
      "transcript",
    ]);
    expect(await admin.json("GET", path)).toEqual([]);
  } finally {
    await server.stop();
  }
});
