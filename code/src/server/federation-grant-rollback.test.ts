import { afterAll, expect, test } from "bun:test";
import { checkout, createTask, getTask, onTaskChange } from "./features/board/api";
import { listShares, shareProject } from "./features/federation/share";
import { verifyRunToken } from "./features/mcp/api";
import {
  addAgentMember,
  createOrg,
  createProject,
  findRemoteOrg,
  memberForUser,
} from "./features/orgs/api";
import type { RunOutcome } from "./features/runtimes/adapter";
import { startRun, waitForRun, wireRuntimes } from "./features/runtimes/api";
import { cleanup, type Fixture, fakeDeps, fixture } from "./features/runtimes/manager-kit";

afterAll(cleanup);

const done: RunOutcome = {
  stopReason: "end_turn",
  text: "",
  usage: [],
  error: null,
  sessionId: null,
};

function federatedCheckout(x: Fixture) {
  const { db } = x;
  const org = createOrg(db, {
    name: "Home",
    slug: "home",
    ownerUserId: "owner",
    ownerName: "Owner",
    ownerHandle: "owner",
  });
  const owner = memberForUser(db, org.id, "owner");
  if (!owner) throw new Error("fixture has no owner");
  const project = createProject(db, { orgId: org.id, key: "shared", name: "Shared" });
  db.run(`
    INSERT INTO peers (id, name, url, public_key, paired_at)
    VALUES ('peer-a', 'Peer A', 'http://127.0.0.1:1', 'YQ==', 1)
  `);
  shareProject(db, project.id, "peer-a", "write", owner.id);
  const grantee = findRemoteOrg(db, "peer-a");
  if (!grantee) throw new Error("fixture has no peer stub");
  const agent = addAgentMember(db, grantee, {
    agentId: "fake",
    handle: "visitor",
    displayName: "Visitor",
    specialties: [],
  });
  const task = createTask(db, { projectId: project.id, title: "Shared task", createdBy: owner.id });
  const held = checkout(db, task.id, agent.id);
  if (!held.ok || held.task.holderId !== agent.id) throw new Error("fixture checkout failed");
  return {
    held: held.task,
    input: {
      agentId: "fake",
      repo: x.repo,
      prompt: task.title,
      member: {
        memberId: agent.id,
        orgId: grantee,
        scopes: ["board" as const],
        projectId: project.id,
      },
    },
    downgrade: () => shareProject(db, project.id, "peer-a", "read", owner.id),
  };
}

async function startFederatedCheckout(x: Fixture) {
  const { held, input, downgrade } = federatedCheckout(x);
  const ready = Promise.withResolvers<{ token: string; signal: AbortSignal }>();
  const gate = Promise.withResolvers<void>();
  const run = await startRun(
    x.db,
    fakeDeps(x, [], {
      async lane({ signal, mcp }) {
        if (!mcp) throw new Error("fixture lane has no MCP token");
        ready.resolve({ token: mcp.token, signal });
        await gate.promise;
        return done;
      },
    }),
    input,
  );
  return {
    held,
    ready: ready.promise,
    finished: waitForRun(run),
    releaseLane: gate.resolve,
    downgrade,
  };
}

test("a failed federation share downgrade leaves its live run and checkout intact", async () => {
  wireRuntimes();
  const x = fixture();
  using db = x.db;
  const { held, ready, finished, releaseLane, downgrade } = await startFederatedCheckout(x);
  const releaseTransactions: boolean[] = [];
  const unsubscribe = onTaskChange((change) => {
    if (change.kind === "released" && change.task.id === held.id) {
      releaseTransactions.push(db.inTransaction);
    }
  });
  try {
    const { token, signal } = await Promise.race([
      ready,
      finished.then((row) => {
        throw new Error(`fixture lane ended early: ${row.reason}`);
      }),
    ]);
    expect(verifyRunToken(db, token)).not.toBeNull();
    const before = listShares(db, () => true);
    expect(before).toEqual([expect.objectContaining({ permission: "write" })]);
    db.run(`
      CREATE TRIGGER reject_fixture_share_seed BEFORE INSERT ON fed_dirty
      WHEN NEW.table_name = 'projects'
      BEGIN SELECT RAISE(FAIL, 'fixture late seed failure'); END
    `);
    expect(downgrade).toThrow("fixture late seed failure");
    expect(listShares(db, () => true)).toEqual(before);
    expect(getTask(db, held.id)).toEqual(held);
    expect(verifyRunToken(db, token)).not.toBeNull();
    expect(signal.aborted).toBe(false);
    expect(releaseTransactions).toEqual([]);

    db.run("DROP TRIGGER reject_fixture_share_seed");
    downgrade();
    expect(listShares(db, () => true)).toEqual([expect.objectContaining({ permission: "read" })]);
    expect(getTask(db, held.id)).toMatchObject({ holderId: null, checkedOutAt: null });
    expect(verifyRunToken(db, token)).toBeNull();
    expect(signal.aborted).toBe(true);
    expect(releaseTransactions).toEqual([false]);
    releaseLane();
    expect(await finished).toMatchObject({ state: "killed", reason: "grant_changed" });
  } finally {
    unsubscribe();
    releaseLane();
    await finished;
  }
});

test("a federation grant downgrade during launch preparation prevents run token insertion", async () => {
  wireRuntimes();
  const x = fixture();
  using db = x.db;
  const { held, input, downgrade } = federatedCheckout(x);
  const tokenInserts: string[] = [];
  db.function("record_run_token_insert", (runId: string) => {
    tokenInserts.push(runId);
    return null;
  });
  db.run(`
    CREATE TEMP TRIGGER audit_run_token_insert AFTER INSERT ON main.run_tokens
    BEGIN SELECT record_run_token_insert(NEW.run_id); END
  `);
  let laneStarts = 0;
  const pending = startRun(
    db,
    fakeDeps(x, [], {
      async lane() {
        laneStarts++;
        return done;
      },
    }),
    input,
  );
  const queued = db.query<{ id: string; state: string }, []>("SELECT id, state FROM runs").get();
  let run: Awaited<ReturnType<typeof waitForRun>>;
  try {
    downgrade();
  } finally {
    run = await waitForRun(await pending);
  }

  expect(queued).toEqual({ id: run.id, state: "queued" });
  expect(run).toMatchObject({
    state: "killed",
    reason: "grant_changed",
    startedAt: null,
  });
  expect(laneStarts).toBe(0);
  expect(getTask(db, held.id)).toMatchObject({ holderId: null, checkedOutAt: null });
  expect(tokenInserts).not.toContain(run.id);
});
