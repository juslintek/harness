import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { WakeupView } from "../../src/shared/heartbeat";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

function seedWakeups(db: Database, sessions: Record<string, SeededSession>): void {
  db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('home', 'home', 'Home', 1), ('shared', 'shared', 'Shared', 1), ('private', 'private', 'Private', 1);
        INSERT INTO projects (id, org_id, key, name, created_at) VALUES
          ('shared-project', 'shared', 'SH', 'Shared Project', 1),
          ('private-project', 'private', 'PR', 'Private Project', 1);
        INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES
          ('shared-task', 'shared', 'shared-project', 7, 'Shared task', '', 'todo', 1, 'participant', 1, 1),
          ('private-task', 'private', 'private-project', 8, 'Private task', '', 'todo', 1, 'participant', 1, 1);
        INSERT INTO channels (id, org_id, kind, name, dm_key, created_at) VALUES
          ('dm', 'home', 'dm', 'Direct Message', 'participant:recipient', 1);
      `);
  for (const [member, org, role] of [
    ["participant", "home", "member"],
    ["viewer", "home", "viewer"],
    ["recipient", "home", "viewer"],
    ["outsider", "private", "owner"],
    ["grantor", "shared", "owner"],
  ] as const) {
    const session = seedSession(db);
    sessions[member] = session;
    db.run(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
      [member, org, session.userId, member, member, role],
    );
  }
  db.exec(`
        INSERT INTO channel_members (channel_id, member_id) VALUES ('dm', 'participant'), ('dm', 'recipient');
        INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
          VALUES ('grant', 'shared-project', 'home', 'read', 'grantor', 1);
        INSERT INTO wakeups (id, member_id, reason, task_id, channel_id, message_id, detail, caused_by, status, run_id, created_at, started_at, ended_at) VALUES
          ('foreign', 'outsider', 'schedule', NULL, NULL, NULL, NULL, NULL, 'done', NULL, 3, NULL, NULL),
          ('z', 'recipient', 'approval_resolved', 'private-task', 'dm', 'message', '{"excerpt":"hidden text","kind":"command","reason":"hidden command","outcome":"denied"}', 'participant', 'done', 'run', 2, 4, 5),
          ('a', 'recipient', 'assignment', 'shared-task', NULL, NULL, NULL, NULL, 'done', NULL, 2, NULL, NULL);
      `);
}

const newest: WakeupView = {
  id: "z",
  memberId: "recipient",
  reason: "approval_resolved",
  taskId: null,
  taskNumber: null,
  channelId: null,
  channelName: null,
  messageId: null,
  detail: { kind: "command", outcome: "denied" },
  causedBy: "participant",
  status: "done",
  runId: "run",
  createdAt: 2,
  startedAt: 4,
  endedAt: 5,
};

test("org wakeups preserve scope, limit, and redact private references", async () => {
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({
    seed: (db) => seedWakeups(db, sessions),
  });
  const path = "/api/orgs/home/wakeups";
  const viewer = api(server, sessions.viewer);
  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    expect((await api(server, sessions.outsider).call("GET", `${path}?limit=0`)).status).toBe(404);
    for (const query of ["limit", "limit=0", "limit=201", "limit=1.5", "limit=%GG"]) {
      const bad = await viewer.call("GET", `${path}?${query}`);
      expect(bad.status).toBe(400);
      expect(await bad.json()).toEqual({ error: "invalid query" });
    }
    expect(await viewer.json("GET", `${path}?ignored=%GG&%6cimit=0x1&limit=2`)).toEqual([newest]);
    expect(await api(server, sessions.participant).json("GET", `${path}?limit=1e0`)).toEqual([
      { ...newest, channelId: "dm", channelName: "Direct Message", messageId: "message" },
    ]);
    const wakeups = await viewer.json<WakeupView[]>("GET", path);
    expect(wakeups).toEqual([
      newest,
      {
        id: "a",
        memberId: "recipient",
        reason: "assignment",
        taskId: "shared-task",
        taskNumber: 7,
        channelId: null,
        channelName: null,
        messageId: null,
        detail: {},
        causedBy: null,
        status: "done",
        runId: null,
        createdAt: 2,
        startedAt: null,
        endedAt: null,
      },
    ]);
  } finally {
    await server.stop();
  }
});
