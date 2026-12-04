import { expect, test } from "bun:test";
import { type ApiKit, bootApi } from "../../test-support/api-kit";
import { onTaskChange } from "../board/api";
import { addAgentMember, createProject } from "../orgs/api";
import { setup } from "./kit";
import { onTask, runNow, WakeCapError } from "./triggers";

const heartbeatEventCount = (db: ApiKit["db"]): number =>
  db
    .query<{ count: number }, []>("SELECT COUNT(*) AS count FROM events WHERE source = 'heartbeat'")
    .get()?.count ?? 0;

function taskAssignee(db: ApiKit["db"], taskId: string): string | null | undefined {
  return db
    .query<{ assignee_id: string | null }, [string]>("SELECT assignee_id FROM tasks WHERE id = ?")
    .get(taskId)?.assignee_id;
}

function taskWakeupCount(db: ApiKit["db"], taskId: string, memberId: string): number {
  return (
    db
      .query<{ count: number }, [string, string]>(
        "SELECT COUNT(*) AS count FROM wakeups WHERE task_id = ? AND member_id = ?",
      )
      .get(taskId, memberId)?.count ?? 0
  );
}

function taskWakeupStatus(
  db: ApiKit["db"],
  taskId: string,
  memberId: string,
): string | null | undefined {
  return db
    .query<{ status: string | null }, [string, string]>(
      "SELECT status FROM wakeups WHERE task_id = ? AND member_id = ?",
    )
    .get(taskId, memberId)?.status;
}

function installDeferredCommitFailure(k: ApiKit, agentId: string): void {
  k.db.query("CREATE TABLE task_commit_parent (id TEXT PRIMARY KEY) STRICT").run();
  k.db
    .query(
      "CREATE TABLE task_commit_child (id TEXT NOT NULL REFERENCES task_commit_parent(id) DEFERRABLE INITIALLY DEFERRED) STRICT",
    )
    .run();
  k.db
    .query(
      `CREATE TRIGGER fail_task_commit AFTER UPDATE OF assignee_id ON tasks WHEN NEW.assignee_id = '${agentId}' BEGIN INSERT INTO task_commit_child (id) VALUES ('missing'); END`,
    )
    .run();
}

test("failed task commits leave heartbeat effects for a valid retry", async () => {
  const k = bootApi();
  const owner = await k.user();
  const org = k.org(owner, "acme");
  const project = createProject(k.db, { orgId: org.id, key: "web", name: "Web" });
  const agent = addAgentMember(k.db, org.id, {
    agentId: "fixture",
    handle: "capped",
    displayName: "Capped",
    specialties: [],
  });
  const made = await (
    await k.call(owner, "POST", `/api/projects/${project.id}/tasks`, {
      title: "t",
      assigneeId: org.owner.id,
    })
  ).json();
  const now = Date.now();
  k.db
    .query(
      "INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES ('agent-cap', 'agent', ?, 'heartbeat.maxRunsPerHour', '1', ?, ?)",
    )
    .run(agent.id, org.owner.id, now);
  k.db
    .query(
      "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('prior-run', ?, 'assignment', 'done', 'prior-run', ?, ?)",
    )
    .run(agent.id, now, now);
  installDeferredCommitFailure(k, agent.id);
  const changes: string[] = [];
  const off = onTaskChange((change) => {
    changes.push(change.kind);
    onTask(k.db, change);
  });
  try {
    const failed = await k.call(owner, "PATCH", `/api/tasks/${made.id}`, {
      assigneeId: agent.id,
    });
    expect(failed.status).toBe(400);
    expect(taskAssignee(k.db, made.id)).toBe(org.owner.id);
    expect(heartbeatEventCount(k.db)).toBe(0);
    expect(taskWakeupCount(k.db, made.id, agent.id)).toBe(0);
    k.db.query("DROP TRIGGER fail_task_commit").run();
    const retried = await k.call(owner, "PATCH", `/api/tasks/${made.id}`, {
      assigneeId: agent.id,
    });
    expect(retried.status).toBe(200);
    expect(heartbeatEventCount(k.db)).toBe(1);
    expect(taskWakeupStatus(k.db, made.id, agent.id)).toBe("skipped");
    expect(changes).toEqual(["assigned"]);
  } finally {
    off();
  }
});

test("a failed cap event insert does not memoize the hour", () => {
  const k = setup();
  const agent = k.agent("bob");
  const now = Date.now();
  for (let i = 0; i < 20; i++) {
    k.db.run(
      "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES (?, ?, 'schedule', 'done', ?, ?, ?)",
      [Bun.randomUUIDv7(), agent.id, Bun.randomUUIDv7(), now - 1000, now - 1000],
    );
  }
  k.db
    .query(
      "CREATE TRIGGER reject_heartbeat_event BEFORE INSERT ON events WHEN NEW.source = 'heartbeat' BEGIN SELECT RAISE(ABORT, 'cap event insert failed'); END",
    )
    .run();
  expect(() => runNow(k.db, agent.id, k.human.id)).toThrow("cap event insert failed");
  k.db.query("DROP TRIGGER reject_heartbeat_event").run();
  expect(() => runNow(k.db, agent.id, k.human.id)).toThrow(WakeCapError);
  expect(heartbeatEventCount(k.db)).toBe(1);
});
