import { expect, test } from "bun:test";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { fakeAgents } from "../../test-support/agents-kit";
import { updateTask } from "../board/api";
import { addAgentMember, createOrg, grantProject, revokeGrant } from "../orgs/api";
import { setup, until, wakes } from "./kit";
import { parkWakes } from "./park";
import { recordWake } from "./triggers";

function grantGuest({ db, projectId, human }: ReturnType<typeof setup>) {
  const grantee = createOrg(db, {
    name: "Grantee",
    slug: "grantee",
    ownerUserId: "u2",
    ownerName: "Owner",
    ownerHandle: "owner",
  });
  const guest = addAgentMember(db, grantee.id, {
    agentId: "fake",
    handle: "guest",
    displayName: "Guest",
    specialties: [],
  });
  grantProject(db, projectId, grantee.id, "write", human.id);
  return guest;
}

test("withdrawing a project grant during wake routing skips the batch without starting a run", async () => {
  const k = setup();
  using db = k.db;
  const guest = grantGuest(k);
  const agents = fakeAgents("fake");
  const resumeRouting = Promise.withResolvers<void>();
  let routing = false;
  const stop = k.start({
    routeDeps: {
      async agents() {
        routing = true;
        await resumeRouting.promise;
        return agents.agents();
      },
    },
  });
  try {
    for (const title of ["First task", "Second task"]) {
      updateTask(db, k.task(title).id, { assigneeId: guest.id }, k.human.id);
    }
    await until(() => routing, 3000);
    expect(wakes(db, guest.id).map((w) => w.status)).toEqual(["started", "started"]);
    revokeGrant(db, k.projectId, guest.orgId);
  } finally {
    resumeRouting.resolve();
    await stop();
  }
  const skipped = { status: "skipped", runId: null, detail: { reason: "no_access" } };
  expect(
    wakes(db, guest.id).map((w) => ({
      status: w.status,
      runId: w.run_id,
      detail: JSON.parse(w.detail ?? "{}"),
    })),
  ).toEqual([skipped, skipped]);
  expect(db.query("SELECT id FROM runs").all()).toEqual([]);
  expect(k.seen).toHaveLength(0);
});

test("a parked wake cannot resume a run after its task and project grant are gone", async () => {
  const k = setup();
  using db = k.db;
  const guest = grantGuest(k);
  const task = k.task("Parked assignment");
  updateTask(db, task.id, { assigneeId: guest.id }, k.human.id);
  const worktree = join(k.home, "parked-checkout");
  mkdirSync(worktree);
  const priorRun = "prior-run";
  db.run(
    `INSERT INTO runs (id, task_id, agent_id, repo, worktree, branch, prompt, state, created_at,
      ended_at, member_id, project_id)
     VALUES (?, ?, 'fake', ?, ?, 'prior-branch', 'Prior work', 'failed', 1, 2, ?, ?)`,
    [priorRun, task.id, k.home, worktree, guest.id, k.projectId],
  );
  const wake = recordWake(db, {
    memberId: guest.id,
    reason: "assignment",
    taskId: task.id,
    causedBy: k.human.id,
  });
  if (!wake) throw new Error("fixture wake was refused before unsharing");
  parkWakes(db, guest, [wake], Date.now() - 1, priorRun);
  db.run("DELETE FROM tasks WHERE id = ?", [task.id]);
  expect(db.query("SELECT task_id FROM wakeups WHERE id = ?").get(wake)).toEqual({ task_id: null });
  revokeGrant(db, k.projectId, guest.orgId);

  const stop = k.start({ routeDeps: fakeAgents("fake") });
  try {
    await until(() => wakes(db, guest.id)[0]?.status === "skipped", 3000);
    expect(wakes(db, guest.id)).toEqual([
      expect.objectContaining({ status: "skipped", run_id: null }),
    ]);
    expect(JSON.parse(wakes(db, guest.id)[0]?.detail ?? "{}")).toMatchObject({
      reason: "no_access",
      parkedFromRunId: priorRun,
    });
    expect(db.query("SELECT id FROM runs").all()).toEqual([{ id: priorRun }]);
    expect(k.seen).toHaveLength(0);
  } finally {
    await stop();
  }
});
