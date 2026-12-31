import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import type { EffectivePolicy, PolicyKey } from "../../src/shared/policies";
import { type Api, api } from "../kit/client";
import { type SeedOpts, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/orgs/home/policies";
const harnessPath = "/api/policies/harness";
const autonomy = { layer: "org", targetId: "home", key: "autonomy", value: "supervised" };

function orgSession(db: Database, org: string, role: "admin" | "member", opts: SeedOpts) {
  const session = seedSession(db, opts);
  const memberId = Bun.randomUUIDv7();
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, 'Tester', ?, 1)",
    [memberId, org, session.userId, memberId, role],
  );
  return { ...session, memberId };
}

function seed(db: Database) {
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 1);
    INSERT INTO teams (id, org_id, name, created_at) VALUES ('home team', 'home', 'Home team', 1), ('foreign-team', 'foreign', 'Foreign team', 1);
    INSERT INTO projects (id, org_id, team_id, key, name, created_at) VALUES
      ('project', 'home', 'home team', 'HOME', 'Home', 1), ('foreign-project', 'foreign', 'foreign-team', 'FOR', 'Foreign', 1),
      ('plain-project', 'home', NULL, 'PLAIN', 'No team', 1);
    INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at) VALUES
      ('agent', 'home', 'agent', 'fake', 'agent', 'Agent', 'member', 1),
      ('foreign-agent', 'foreign', 'agent', 'fake', 'agent', 'Agent', 'member', 1);
    INSERT INTO team_members (team_id, member_id) VALUES ('home team', 'agent');
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('grant', 'project', 'foreign', 'write', 'home', 1), ('reverse-grant', 'foreign-project', 'home', 'write', 'foreign', 1);
    INSERT INTO tasks
      (id, org_id, project_id, number, title, description, status, rank, assignee_id, created_by, created_at, updated_at)
      VALUES ('task', 'home', 'project', 1, 'Home task', '', 'todo', 1, 'agent', 'user', 1, 1),
             ('plain-task', 'home', 'plain-project', 2, 'No team task', '', 'todo', 1, 'agent', 'user', 1, 1),
             ('delegated', 'home', 'project', 3, 'Delegated task', '', 'todo', 2, 'foreign-agent', 'user', 1, 1),
             ('foreign-task', 'foreign', 'foreign-project', 1, 'Foreign task', '', 'todo', 1, 'foreign-agent', 'user', 1, 1);
    INSERT INTO policies (id, layer, target_id, key, value, set_by, updated_at) VALUES
      ('foreign-autonomy', 'agent', 'foreign-agent', 'autonomy', '"strict"', 'foreign', 1);
  `);
  const stale = orgSession(db, "home", "admin", { admin: true, stepUp: true });
  db.run("UPDATE sessions SET step_up_at = ? WHERE id = ?", [
    Date.now() - 3_600_000,
    stale.sessionId,
  ]);
  return {
    admin: orgSession(db, "home", "admin", { stepUp: true }),
    member: orgSession(db, "home", "member", { admin: true, stepUp: true }),
    outsider: orgSession(db, "foreign", "admin", { admin: true }),
    instance: seedSession(db, { admin: true, stepUp: true }),
    stale,
  };
}

async function fixture() {
  let sessions: ReturnType<typeof seed> | undefined;
  const server = await boot({ seed: (db) => (sessions = seed(db)) });
  if (!sessions) {
    await server.stop();
    throw new Error("Missing session fixtures");
  }
  return {
    admin: api(server, sessions.admin),
    member: api(server, sessions.member),
    outsider: api(server, sessions.outsider),
    instance: api(server, sessions.instance),
    stale: api(server, sessions.stale),
    anonymous: api(server),
    instanceId: sessions.instance.userId,
    adminId: sessions.admin.memberId,
    stop: server.stop,
  };
}

async function expectError(response: Promise<Response>, status: number, error: string) {
  const result = await response;
  expect(result.status).toBe(status);
  expect(await result.json()).toEqual({ error });
}

function clearPath(layer: string, targetId: string, key = "autonomy") {
  return `${path}?${new URLSearchParams({ layer, targetId, key })}`;
}

async function policy(client: Api, key: PolicyKey, query = "") {
  const rows = await client.json<EffectivePolicy[]>("GET", `${path}${query ? `?${query}` : ""}`);
  const row = rows.find((item) => item.key === key);
  if (!row) throw new Error(`Missing effective policy ${key}`);
  return row;
}

test("C2-policy-writes [phase:2] [slice:policies] checks session, origin, role and step-up before input", async () => {
  const f = await fixture();
  try {
    for (const [client, status, error] of [
      [f.anonymous, 401, "unauthorized"],
      [f.outsider, 404, "not_found"],
      [f.member, 403, "forbidden"],
      [f.stale, 403, "step_up_required"],
    ] as const) {
      await expectError(client.call("PUT", path), status, error);
      await expectError(client.call("DELETE", path), status, error);
    }
    await expectError(f.anonymous.call("PUT", harnessPath), 401, "unauthorized");
    await expectError(f.admin.call("PUT", harnessPath), 403, "forbidden");
    await expectError(f.stale.call("PUT", harnessPath), 403, "step_up_required");
    await expectError(f.instance.call("PUT", path, { body: autonomy }), 404, "not_found");
    for (const [method, route, client] of [
      ["PUT", path, f.admin],
      ["DELETE", path, f.admin],
      ["PUT", harnessPath, f.instance],
    ] as const) {
      for (const origin of [null, "https://other.invalid"]) {
        await expectError(
          client.call(method, route, { headers: { origin } }),
          403,
          "forbidden origin",
        );
      }
    }
  } finally {
    await f.stop();
  }
});

test("C2-policy-writes [phase:2] [slice:policies] validates write shapes and policy values", async () => {
  const f = await fixture();
  try {
    for (const body of [
      null,
      { ...autonomy, key: "unknown" },
      { ...autonomy, layer: "harness" },
      { ...autonomy, targetId: "" },
      { ...autonomy, value: undefined },
      { ...autonomy, extra: true },
    ])
      await expectError(f.admin.call("PUT", path, { body }), 400, "invalid body");
    await expectError(f.instance.call("PUT", harnessPath, { body: autonomy }), 400, "invalid body");
    await expectError(
      f.instance.call("PUT", harnessPath, { body: { key: "autonomy" } }),
      400,
      "invalid body",
    );
    for (const [key, value] of [
      ["autonomy", "relaxed"],
      ["hiring.decision", "approve"],
      ["hiring.autoMinScore", 5.01],
      ["hiring.autoMinScore", "3"],
      ["router.allowedRuntimes", [""]],
      ["router.allowedRuntimes", [1]],
      ["router.failover", 1],
      ["router.accountPolicy", "empty"],
      ["heartbeat.maxRunsPerHour", 0],
      ["heartbeat.maxRunsPerHour", 200.01],
      ["heartbeat.maxRunsPerHour", 1.5],
    ]) {
      await expectError(
        f.admin.call("PUT", path, { body: { ...autonomy, key, value } }),
        400,
        "invalid value",
      );
    }
    for (const route of [
      path,
      clearPath("harness", "home"),
      clearPath("org", ""),
      clearPath("org", "home", "unknown"),
      `${clearPath("org", "home")}&extra=1`,
    ])
      await expectError(f.admin.call("DELETE", route), 400, "invalid query");
  } finally {
    await f.stop();
  }
});

test("C2-policy-writes [phase:2] [slice:policies] checks target ownership before value validation", async () => {
  const f = await fixture();
  try {
    for (const [layer, targetId] of [
      ["org", "foreign"],
      ["team", "foreign-team"],
      ["agent", "foreign-agent"],
      ["task", "foreign-task"],
      ["task", "absent"],
    ] as const) {
      await expectError(
        f.admin.call("PUT", path, { body: { ...autonomy, layer, targetId, value: null } }),
        404,
        "not_found",
      );
      await expectError(f.admin.call("DELETE", clearPath(layer, targetId)), 404, "not_found");
    }
  } finally {
    await f.stop();
  }
});

function harnessWrite(client: Api, key: PolicyKey, value: unknown) {
  return client.json("PUT", harnessPath, { body: { key, value } });
}

test("C2-policy-writes [phase:2] [slice:policies] resolves autonomy against the target's parents", async () => {
  const f = await fixture();
  try {
    const orgWrite = (layer: string, targetId: string, value: string) =>
      f.admin.call("PUT", path, { body: { ...autonomy, layer, targetId, value } });
    expect(await harnessWrite(f.instance, "autonomy", "supervised")).toEqual({ ok: true });
    await expectError(orgWrite("org", "home", "full"), 400, "looser than harness");
    expect(await f.admin.json("PUT", path, { body: autonomy })).toEqual({ ok: true });
    await expectError(orgWrite("team", "home team", "full"), 400, "looser than harness");
    expect(
      await f.admin.json("PUT", path, {
        body: { ...autonomy, layer: "agent", targetId: "agent", value: "strict" },
      }),
    ).toEqual({ ok: true });
    for (const task of ["task", "plain-task"]) {
      await expectError(orgWrite("task", task, "supervised"), 400, "looser than agent");
    }
    expect(
      await f.admin.json("PUT", path, {
        body: { ...autonomy, layer: "task", targetId: "delegated" },
      }),
    ).toEqual({ ok: true });

    expect(await harnessWrite(f.instance, "autonomy", "full")).toEqual({ ok: true });
    expect(await policy(f.admin, "autonomy", "task=delegated")).toMatchObject({
      value: "supervised",
      layer: "org",
      chain: [
        { layer: "harness", targetId: "", value: "full" },
        { layer: "org", targetId: "home", value: "supervised" },
        { layer: "task", targetId: "delegated", value: "supervised" },
      ],
    });
    expect(await policy(f.admin, "autonomy", "member=agent")).toMatchObject({
      value: "strict",
      layer: "agent",
      setBy: f.adminId,
      chain: [
        { layer: "harness", targetId: "", value: "full" },
        { layer: "org", targetId: "home", value: "supervised" },
        { layer: "agent", targetId: "agent", value: "strict" },
      ],
    });
    expect(
      await f.admin.json("DELETE", `${clearPath("agent", "agent")}&targetId=foreign-agent`),
    ).toEqual({ ok: true });
    expect(await f.admin.json("DELETE", clearPath("agent", "agent"))).toEqual({ ok: true });
    expect(await policy(f.admin, "autonomy", "member=agent")).toMatchObject({
      value: "supervised",
      layer: "org",
    });
  } finally {
    await f.stop();
  }
});

test("C2-policy-writes [phase:2] [slice:policies] observes valid values and clears team overrides", async () => {
  const f = await fixture();
  try {
    for (const [key, value] of [
      ["hiring.decision", "human"],
      ["hiring.autoMinScore", 4.75],
      ["router.allowedRuntimes", []],
      ["router.allowedRuntimes", ["local", "🧪"]],
      ["router.allowedRuntimes", null],
      ["router.failover", false],
      ["router.accountPolicy", "expiring"],
      ["heartbeat.maxRunsPerHour", 200],
    ] as const) {
      expect(await harnessWrite(f.instance, key, value)).toEqual({ ok: true });
      expect(await policy(f.admin, key)).toMatchObject({
        value,
        layer: "harness",
        targetId: "",
        setBy: f.instanceId,
      });
    }

    const teamCap = {
      layer: "team",
      targetId: "home team",
      key: "heartbeat.maxRunsPerHour",
      value: 18,
    };
    expect(await f.admin.json("PUT", path, { body: teamCap })).toEqual({ ok: true });
    expect(await policy(f.admin, "heartbeat.maxRunsPerHour", "member=agent")).toMatchObject({
      value: 18,
      layer: "team",
    });
    expect(await f.admin.json("DELETE", clearPath("team", "home team", teamCap.key))).toEqual({
      ok: true,
    });
    expect(await policy(f.admin, "heartbeat.maxRunsPerHour", "member=agent")).toMatchObject({
      value: 200,
      layer: "harness",
    });
  } finally {
    await f.stop();
  }
});
