import { expect, test } from "bun:test";
import { join } from "node:path";
import { api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

async function fixture() {
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({
    seed(db) {
      db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
        INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
          ('proposer', 'home', 'agent', 'fake', 'agent', 'Agent', 'member', 1),
          ('outsider', 'foreign', 'agent', 'fake', 'agent', 'Agent', 'member', 1);
        INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
          ('org-autonomy', 'org', 'home', 'autonomy', '"supervised"', 'fixture', 1),
          ('wake-cap', 'agent', 'proposer', 'heartbeat.maxRunsPerHour', '1', 'fixture', 1);
        INSERT INTO policy_proposals (id, org_id, layer, target_id, key, value, reason, proposed_by, status, created_at) VALUES
          ('accept me', 'home', 'agent', 'proposer', 'router.failover', 'false', 'proposal', 'proposer', 'open', 1),
          ('decline', 'home', 'agent', 'proposer', 'router.failover', 'true', 'proposal', 'proposer', 'open', 2),
          ('loosen', 'home', 'agent', 'proposer', 'autonomy', '"full"', 'proposal', 'proposer', 'open', 3),
          ('foreign-target', 'home', 'agent', 'outsider', 'router.failover', 'true', 'proposal', 'proposer', 'open', 4),
          ('foreign-proposer', 'home', 'agent', 'proposer', 'router.failover', 'true', 'proposal', 'outsider', 'open', 5),
          ('private', 'foreign', 'agent', 'outsider', 'router.failover', 'true', 'proposal', 'outsider', 'open', 6);
      `);
      const now = Date.now();
      db.run(
        "INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at) VALUES ('earlier', 'proposer', 'assignment', 'done', 'past-run', ?, ?)",
        [now, now],
      );
      for (const [member, org, role, stepUp] of [
        ["admin", "home", "admin", true],
        ["plain", "home", "admin", false],
        ["viewer", "home", "viewer", true],
        ["foreign", "foreign", "owner", true],
      ] as const) {
        const session = seedSession(db, { stepUp });
        sessions[member] = session;
        db.run(
          "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
          [member, org, session.userId, member, member, role],
        );
      }
    },
  });
  return { server, sessions };
}

const path = (id: string) => `/api/orgs/home/policy-proposals/${encodeURIComponent(id)}/decide`;
const approve = { body: { decision: "approve" } };
const reject = { body: { decision: "reject" } };
const refused = async (result: Promise<Response>, status: number, error: string) => {
  const response = await result;
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
};

async function checkRefusals(server: Booted, sessions: Record<string, SeededSession>) {
  const admin = api(server, sessions.admin);
  for (const [session, status, error] of [
    [undefined, 401, "unauthorized"],
    [sessions.foreign, 404, "not_found"],
    [sessions.viewer, 403, "forbidden"],
    [sessions.plain, 403, "step_up_required"],
  ] as const) {
    await refused(api(server, session).call("POST", path("private")), status, error);
  }
  await refused(admin.call("POST", path("private")), 404, "not_found");
  await refused(
    admin.call("POST", path("accept me"), { ...approve, headers: { origin: null } }),
    403,
    "forbidden origin",
  );
  for (const body of [
    { decision: "approve", extra: true },
    { decision: "approve", reason: null },
    { decision: "approve", reason: "💡".repeat(2001) },
  ]) {
    await refused(admin.call("POST", path("accept me"), { body }), 400, "invalid body");
  }
  await refused(admin.call("POST", path("loosen"), approve), 409, "looser than org");
  await refused(admin.call("POST", path("foreign-target"), approve), 409, "unknown target");
}

function checkRows(server: Booted, userId: string, reason: string) {
  const db = openSeedDb(join(server.home, "harness.db"));
  try {
    expect(
      db.query("SELECT target_id, value, set_by FROM policies WHERE key = 'router.failover'").all(),
    ).toEqual([{ target_id: "proposer", value: "false", set_by: "proposal:accept me" }]);
    expect(
      db
        .query(
          "SELECT id, status, decided_by, decision_reason FROM policy_proposals WHERE id IN ('accept me', 'decline', 'loosen', 'foreign-target') ORDER BY id",
        )
        .all(),
    ).toEqual([
      {
        id: "accept me",
        status: "approved",
        decided_by: userId,
        decision_reason: reason,
      },
      {
        id: "decline",
        status: "rejected",
        decided_by: userId,
        decision_reason: "",
      },
      { id: "foreign-target", status: "open", decided_by: null, decision_reason: null },
      { id: "loosen", status: "open", decided_by: null, decision_reason: null },
    ]);
    const wakes = db
      .query<{ member_id: string; status: string; caused_by: string; detail: string }, []>(
        "SELECT member_id, status, caused_by, detail FROM wakeups WHERE reason = 'approval_resolved' ORDER BY json_extract(detail, '$.proposal')",
      )
      .all();
    expect(wakes.map((wake) => ({ ...wake, detail: JSON.parse(wake.detail) }))).toEqual([
      {
        member_id: "proposer",
        status: "skipped",
        caused_by: userId,
        detail: {
          kind: "policy",
          outcome: "approved",
          reason,
          proposal: "accept me",
          cap: "hourly",
        },
      },
      {
        member_id: "proposer",
        status: "skipped",
        caused_by: userId,
        detail: {
          kind: "policy",
          outcome: "rejected",
          reason: "",
          proposal: "decline",
          cap: "hourly",
        },
      },
    ]);
  } finally {
    db.close();
  }
}

test("C2-policy-proposal-decisions [phase:2] [slice:policies] scopes and settles each proposal once", async () => {
  const { server, sessions } = await fixture();
  try {
    const session = sessions.admin;
    if (!session) throw new Error("Missing admin fixture");
    const admin = api(server, session);
    await checkRefusals(server, sessions);
    const reason = "💡".repeat(1001);
    const approvals = await Promise.all(
      [1, 2].map(() =>
        admin.call("POST", path("accept me"), { body: { decision: "approve", reason } }),
      ),
    );
    approvals.sort((a, b) => a.status - b.status);
    expect(approvals[0]?.status).toBe(200);
    expect(await approvals[0]?.json()).toEqual({ ok: true });
    expect(approvals[1]?.status).toBe(409);
    expect(await approvals[1]?.json()).toEqual({ error: "already decided" });
    expect(await admin.json("POST", path("decline"), reject)).toEqual({ ok: true });
    expect(await admin.json("POST", path("foreign-proposer"), reject)).toEqual({ ok: true });
    checkRows(server, session.userId, reason);
    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      expect(
        db
          .query("SELECT COUNT(*) AS n FROM events WHERE source = 'heartbeat' AND kind = 'error'")
          .get(),
      ).toEqual({ n: 1 });
    } finally {
      db.close();
    }
  } finally {
    await server.stop();
  }
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-policy-proposal-decisions-zig [phase:2] [slice:policies] rolls back a failed wake record",
  async () => {
    const { server, sessions } = await fixture();
    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      db.exec(
        `CREATE TRIGGER broken_wake BEFORE INSERT ON wakeups WHEN NEW.reason = 'approval_resolved' BEGIN SELECT RAISE(FAIL, 'fixture wake failure'); END`,
      );
      const admin = api(server, sessions.admin);
      const proposalStatus = db.query("SELECT status FROM policy_proposals WHERE id = 'accept me'");
      expect((await admin.call("POST", path("accept me"), approve)).ok).toBe(false);
      expect(proposalStatus.get()).toEqual({ status: "open" });
      expect(db.query("SELECT value FROM policies WHERE key = 'router.failover'").get()).toBeNull();
      db.exec("DROP TRIGGER broken_wake");
      expect(await admin.json("POST", path("accept me"), approve)).toEqual({ ok: true });
      expect(proposalStatus.get()).toEqual({ status: "approved" });
    } finally {
      db.close();
      await server.stop();
    }
  },
);
