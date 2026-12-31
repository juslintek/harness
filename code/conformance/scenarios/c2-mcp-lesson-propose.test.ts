import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { openWs, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const org = "0190c0de-0000-7000-8000-000000000022";
const bearer = crypto.randomUUID();
const fakeSecret = "synthetic_Bearer_value_only_for_a_local_test_012345";
const lessons = [
  `  The deployment checklist printed Bearer ${fakeSecret} in its diagnostic log.  `,
  "Use the fixture status endpoint before starting the deployment checklist.",
];

function seed(db: Database): SeededSession {
  const who = seedSession(db);
  db.run("INSERT INTO orgs (id,slug,name,created_at) VALUES (?,'home','Home',1)", [org]);
  db.run(
    "INSERT INTO members (id,org_id,kind,user_id,handle,display_name,role,created_at) VALUES ('reader',?,'human',?,'reader','Reader','member',1)",
    [org, who.userId],
  );
  for (const [member, time] of [
    ["maker", 3],
    ["manager", 4],
    ["peer", 2],
  ] as const) {
    db.run(
      "INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at) VALUES (?,?,'agent','unlinked',?,?,'member',?)",
      [member, org, member, member, time],
    );
  }
  db.run("INSERT INTO teams (id,org_id,name,created_at) VALUES ('delivery',?,'Delivery',1)", [org]);
  db.exec(
    "INSERT INTO team_members (team_id,member_id) VALUES ('delivery','maker'),('delivery','peer')",
  );
  db.run(
    "INSERT INTO positions (id,org_id,title,member_id,created_at) VALUES ('manager-pos',?,'Manager','manager',1)",
    [org],
  );
  db.run(
    "INSERT INTO positions (id,org_id,title,member_id,reports_to,created_at) VALUES ('maker-pos',?,'Maker','maker','manager-pos',1)",
    [org],
  );
  db.run(
    "INSERT INTO projects (id,org_id,key,name,created_at) VALUES ('project',?,'HOME','Home',1)",
    [org],
  );
  db.run(
    `INSERT INTO tasks
      (id,org_id,project_id,number,title,status,rank,assignee_id,created_by,created_at,updated_at)
      VALUES ('finished',?1,'project',1,'Finished','done',1,'maker','maker',1,1),
             ('old',?1,'project',2,'Old','done',2,'maker','maker',2,2)`,
    [org],
  );
  db.run(
    "INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,'fixture','[\"memory\"]',1,'maker',?)",
    [new Bun.CryptoHasher("sha256").update(bearer).digest("hex"), org],
  );
  db.run(
    `INSERT INTO lessons
      (id,task_id,org_id,project_id,author_id,author_handle,body,scope,type,confidence,status,created_at)
      VALUES ('old-lesson','old',?,'project','maker','maker','A prior lesson awaiting a reviewer','project','lesson',0.5,'pending',1)`,
    [org],
  );
  return who;
}

async function propose(fixture: Booted) {
  const response = await fetch(`${fixture.base}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${bearer}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "lesson_propose", arguments: { taskId: "finished", lessons } },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

function reviews(db: Database, task: string) {
  return db
    .query<{ member_id: string; detail: string }, [string]>(
      "SELECT member_id, detail FROM wakeups WHERE task_id = ? AND reason = 'lesson_review'",
    )
    .all(task)
    .map(({ member_id, detail }) => ({
      member: member_id,
      lessonIds: JSON.parse(detail).lessonIds,
    }));
}

function startClassifier(classifierBodies: string[]) {
  return Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.method !== "POST" || new URL(request.url).pathname !== "/api/decide") {
        return new Response(null, { status: 404 });
      }
      const payload = (await request.json()) as { state: { text?: string } };
      if (payload.state.text) classifierBodies.push(payload.state.text);
      return Response.json({
        model: "laya",
        answers: {
          type: { type: "choice", choice: "howto", probabilities: { howto: 0.83 } },
          scope: { type: "choice", choice: "org", probabilities: { org: 0.72 } },
        },
      });
    },
  });
}

test("C2-mcp-lesson-propose: classifies redacted lessons, wakes a reviewer and publishes the change [phase:2] [slice:mcp]", async () => {
  const classifierBodies: string[] = [];
  const classifier = startClassifier(classifierBodies);
  let session: SeededSession | undefined;
  let fixture: Booted | undefined;
  try {
    fixture = await boot({
      agents: [],
      env: { OLLAYA_URL: classifier.url.origin },
      seed: (db) => {
        session = seed(db);
      },
    });
    if (!session) throw new Error("Missing session fixture");
    const socket = await openWs(fixture, `org:${org}`, session);
    try {
      using db = new Database(join(fixture.home, "harness.db"), { readonly: true });
      expect(reviews(db, "old")).toEqual([{ member: "manager", lessonIds: ["old-lesson"] }]);

      const result = await propose(fixture);
      expect(result).not.toHaveProperty("isError");
      const ids = result.content[0].text.replace(/^proposed 2 lesson\(s\): /, "").split(", ");
      expect(ids).toHaveLength(2);
      const rows = db
        .query<{ id: string; body: string; scope: string; confidence: number; status: string }, []>(
          "SELECT id, body, scope, confidence, status FROM lessons WHERE task_id = 'finished'",
        )
        .all();
      expect(rows).toHaveLength(2);
      expect(new Set(rows.map((row) => row.id))).toEqual(new Set(ids));
      expect(
        rows.every(
          (row) => row.scope === "org" && row.confidence === 0.83 && row.status === "pending",
        ),
      ).toBe(true);
      expect(classifierBodies.sort()).toEqual(rows.map((row) => row.body).sort());
      expect(classifierBodies).toHaveLength(2);
      expect(classifierBodies.join("\n")).not.toContain(fakeSecret);
      expect(reviews(db, "finished")).toEqual([{ member: "manager", lessonIds: ids }]);
      await until(
        () =>
          socket.frames.some(
            (frame) => JSON.stringify(frame) === JSON.stringify({ type: "memory", orgId: org }),
          ),
        "the lesson memory nudge",
      );
      expect(await propose(fixture)).toEqual({
        isError: true,
        content: [{ type: "text", text: "lessons for this task were already proposed" }],
      });
      expect(reviews(db, "finished")).toEqual([{ member: "manager", lessonIds: ids }]);
    } finally {
      socket.close();
    }
  } finally {
    await fixture?.stop();
    classifier.stop(true);
  }
});
