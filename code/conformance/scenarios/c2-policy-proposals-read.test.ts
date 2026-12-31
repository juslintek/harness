import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const approved = {
  id: "z",
  orgId: "home",
  layer: "agent",
  targetId: "agent",
  key: "maxRunsPerHour",
  value: 8,
  reason: "steady usage",
  proposedBy: "agent",
  status: "approved",
  decidedBy: "owner",
  decisionReason: "accepted",
  createdAt: 7,
  decidedAt: 9,
  reviewers: ["admin", "owner"],
  reviews: [
    { reviewerId: "owner", verdict: "approve", comment: null },
    { reviewerId: "admin", verdict: "approve", comment: "ok" },
  ],
};

const open = {
  ...approved,
  id: "a",
  value: 4,
  reason: "low usage",
  status: "open",
  decidedBy: null,
  decisionReason: null,
  decidedAt: null,
  reviewers: [],
  reviews: [],
};

test("org admins list scoped policy proposals with ordered reviews and strict status filtering", async () => {
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({
    seed(db) {
      db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
        INSERT INTO policy_proposals (id, org_id, layer, target_id, key, value, reason, proposed_by, status, decided_by, decision_reason, created_at, decided_at) VALUES
          ('a', 'home', 'agent', 'agent', 'maxRunsPerHour', '4', 'low usage', 'agent', 'open', NULL, NULL, 7, NULL),
          ('z', 'home', 'agent', 'agent', 'maxRunsPerHour', '8', 'steady usage', 'agent', 'approved', 'owner', 'accepted', 7, 9),
          ('private', 'foreign', 'agent', 'agent', 'maxRunsPerHour', '6', 'private', 'agent', 'open', NULL, NULL, 8, NULL);
        INSERT INTO policy_review_requests (proposal_id, reviewer_id) VALUES ('z', 'owner'), ('z', 'admin');
        INSERT INTO policy_reviews (proposal_id, reviewer_id, verdict, comment, created_at) VALUES
          ('z', 'admin', 'approve', 'ok', 9), ('z', 'owner', 'approve', NULL, 8);
      `);
      for (const [member, org, role] of [
        ["admin", "home", "admin"],
        ["viewer", "home", "viewer"],
        ["owner", "foreign", "owner"],
      ] as const) {
        const session = seedSession(db);
        sessions[member] = session;
        db.run(
          "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
          [member, org, session.userId, member, member, role],
        );
      }
    },
  });
  const path = "/api/orgs/home/policy-proposals";
  const admin = api(server, sessions.admin);
  try {
    expect((await api(server).call("GET", path)).status).toBe(401);
    for (const [member, status, error] of [
      ["viewer", 403, "forbidden"],
      ["owner", 404, "not_found"],
    ] as const) {
      const denied = await api(server, sessions[member]).call("GET", `${path}?unexpected=1`);
      expect(denied.status).toBe(status);
      expect(await denied.json()).toEqual({ error });
    }
    for (const query of [
      "unexpected=1",
      "status",
      "status=unknown",
      "status=%GG&status=approved",
    ]) {
      const invalid = await admin.call("GET", `${path}?${query}`);
      expect(invalid.status).toBe(400);
      expect(await invalid.json()).toEqual({ error: "invalid query" });
    }
    expect(await admin.json("GET", `${path}?%73tatus=%61pproved&status=open`)).toEqual([approved]);
    expect(await admin.json("GET", `${path}?status=withdrawn`)).toEqual([]);
    expect(await admin.json("GET", path)).toEqual([approved, open]);
  } finally {
    await server.stop();
  }
});
