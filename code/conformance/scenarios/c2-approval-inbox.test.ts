import { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import type { ApprovalView } from "../../src/shared/runs";
import { type Api, api, openWs, type Socket, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const runId = Bun.randomUUIDv7();
const orgId = Bun.randomUUIDv7();
const agentMemberId = Bun.randomUUIDv7();
const ids = {
  approve: Bun.randomUUIDv7(),
  deny: Bun.randomUUIDv7(),
  late: Bun.randomUUIDv7(),
  sweep: Bun.randomUUIDv7(),
  afterExpiry: Bun.randomUUIDv7(),
};
const createdAt = Date.now();
const pendingUntil = createdAt + 60 * 60 * 1000;
const command = "npm test";
const reason = "needs approval";
let admin: SeededSession;
let member: SeededSession;

const lazy = lazyBoot({
  seed(db) {
    admin = seedSession(db, { admin: true, stepUp: true });
    member = seedSession(db);
    db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES (?, 'inbox', 'Inbox', 1)", [
      orgId,
    ]);
    db.run(
      `INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at)
       VALUES (?, ?, 'human', ?, NULL, 'member', 'Member', 'member', 1),
              (?, ?, 'agent', NULL, 'claude', 'agent', 'Agent', 'member', 1)`,
      [Bun.randomUUIDv7(), orgId, member.userId, agentMemberId, orgId],
    );
    db.run(
      `INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, ended_at, member_id)
       VALUES (?, 'claude', '/r', 'p', 'done', 1, 2, ?)`,
      [runId, agentMemberId],
    );
    const insert = db.query(
      `INSERT INTO approvals (id, run_id, action, l1, status, created_at, expires_at)
       VALUES (?, ?, ?, ?, 'pending', ?, ?)`,
    );
    const action = JSON.stringify({ kind: "execute", command, paths: [] });
    const l1 = JSON.stringify({ verdict: "ask", rule: "shell.unknown", reason, category: "shell" });
    for (const id of Object.values(ids)) insert.run(id, runId, action, l1, createdAt, pendingUntil);
  },
});
afterAll(() => lazy.stop());

test("C2-approval-inbox: a standard org member cannot subscribe [phase:2] [slice:guard]", async () => {
  const server = await lazy.get();
  const memberOrg = await openWs(server, `org:${orgId}`, member);
  try {
    const refused = await api(server, member).call("GET", "/ws?topic=approvals");
    expect(refused.status).toBe(403);
    expect(await refused.json()).toEqual({ error: "forbidden" });
  } finally {
    memberOrg.close();
  }
});

function makeDue(db: Database, id: string): number {
  const expiresAt = Date.now() - 1;
  expect(
    db.run("UPDATE approvals SET expires_at = ? WHERE id = ? AND status = 'pending'", [
      expiresAt,
      id,
    ]).changes,
  ).toBe(1);
  return expiresAt;
}

function committedDecision(db: Database, id: string) {
  return db
    .query<{ status: string; decided_by: string | null; decided_at: number | null }, [string]>(
      "SELECT status, decided_by, decided_at FROM approvals WHERE id = ?",
    )
    .get(id);
}

async function expectApproval(
  me: Api,
  db: Database,
  id: string,
  status: ApprovalView["status"],
  expiresAt: number,
): Promise<ApprovalView> {
  const view = await me.json<ApprovalView>("GET", `/api/approvals/${id}`);
  expect(view).toEqual({
    id,
    runId,
    command,
    reason,
    status,
    decidedBy: status === "expired" ? null : `user:${admin.userId}`,
    createdAt,
    expiresAt,
    decidedAt: status === "expired" ? null : expect.any(Number),
  });
  expect(committedDecision(db, id)).toEqual({
    status,
    decided_by: view.decidedBy,
    decided_at: view.decidedAt,
  });
  return view;
}

async function decide(me: Api, db: Database, id: string, decision: "approve" | "deny") {
  const response = await me.json<ApprovalView>("POST", `/api/approvals/${id}`, {
    body: { decision },
  });
  const status = decision === "approve" ? "approved" : "denied";
  const view = await expectApproval(me, db, id, status, pendingUntil);
  expect(response).toEqual(view);
  return view;
}

async function rejectDecision(me: Api, id: string) {
  const rejected = await me.call("POST", `/api/approvals/${id}`, {
    body: { decision: "approve" },
  });
  expect(rejected.status).toBe(409);
  expect(await rejected.json()).toEqual({ error: "not pending" });
}

test("C2-approval-inbox: committed decisions and expiry each refresh the inbox and run once [phase:2] [slice:guard]", async () => {
  const server = await lazy.get();
  const me = api(server, admin);
  const inbox = await openWs(server, "approvals", admin);
  let run: Socket | undefined;
  const db = new Database(join(server.home, "harness.db"));
  try {
    run = await openWs(server, `run:${runId}`, admin);
    db.run("PRAGMA busy_timeout = 5000");
    const pending = await me.json<ApprovalView>("GET", `/api/approvals/${ids.approve}`);
    expect(pending.status).toBe("pending");

    const approved = await decide(me, db, ids.approve, "approve");
    await rejectDecision(me, ids.approve);
    const denied = await decide(me, db, ids.deny, "deny");

    const lateExpiry = makeDue(db, ids.late);
    await rejectDecision(me, ids.late);
    const late = await expectApproval(me, db, ids.late, "expired", lateExpiry);
    await rejectDecision(me, ids.late);

    const sweepExpiry = makeDue(db, ids.sweep);
    await until(
      () => committedDecision(db, ids.sweep)?.status === "expired",
      "the background approval expiry",
      3000,
    );
    const swept = await expectApproval(me, db, ids.sweep, "expired", sweepExpiry);
    await rejectDecision(me, ids.sweep);

    const afterExpiry = await decide(me, db, ids.afterExpiry, "approve");
    const expected = [approved, denied, late, swept, afterExpiry];
    const runFrames = run.frames;
    await until(
      () => inbox.frames.length >= expected.length && runFrames.length >= expected.length,
      "both approval topics to catch up",
      3000,
    );
    expect(inbox.frames).toEqual(expected.map((approval) => ({ type: "approval", approval })));
    expect(runFrames).toEqual(
      expected.map(() => ({ type: "event", runId, event: { kind: "approval", ts: null } })),
    );
  } finally {
    db.close();
    run?.close();
    inbox.close();
  }
});
