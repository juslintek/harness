import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { copyFileSync, mkdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { LessonView } from "../../src/shared/memory";
import { type Api, api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const vaultEnv = { OLLAYA_URL: "http://127.0.0.1:1" };
const bearer = crypto.randomUUID();
const original = "Record the original checkout before reviewing.";
const edited = "Verify the isolated checkout before publishing.";
const deny = "you cannot review this lesson";
const base = "/api/orgs/home/memory/lessons";

function seed(db: Database) {
  const admin = seedSession(db);
  const ordinary = seedSession(db);
  db.exec(`
    INSERT INTO orgs (id,slug,name,created_at)
      VALUES ('home','home','Home',1), ('foreign','foreign','Foreign',1);
    INSERT INTO projects (id,org_id,key,name,created_at)
      VALUES ('local','home','LOCAL','Local',1), ('remote','foreign','REMOTE','Remote',1);
    INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at)
      VALUES ('author','home','agent','codex','writer','Writer','member',1),
             ('reviewer','home','agent','codex','reviewer','Reviewer','member',1),
             ('outsider','foreign','agent','codex','outsider','Outsider','member',1);
    INSERT INTO tasks
      (id,org_id,project_id,number,title,status,rank,assignee_id,created_by,created_at,updated_at)
      VALUES ('local-task','home','local',7,'Checkout','done',1,'author','author',1,1),
             ('foreign-task','foreign','remote',8,'Private checkout','done',1,'outsider','outsider',1,1);
    INSERT INTO runs (id,agent_id,repo,prompt,state,created_at,member_id,project_id)
      VALUES ('review-run','codex','/fixture','Review','active',1,'reviewer','local');
  `);
  db.run(
    `INSERT INTO members (id,org_id,kind,user_id,handle,display_name,role,created_at)
     VALUES ('admin','home','human',?,'admin','Administrator','admin',1),
            ('ordinary','home','human',?,'ordinary','Ordinary member','member',1)`,
    [admin.userId, ordinary.userId],
  );
  db.run(
    `INSERT INTO run_tokens (hash,run_id,scopes,created_at,member_id,org_id)
     VALUES (?,'review-run','["memory"]',1,'reviewer','home')`,
    [new Bun.CryptoHasher("sha256").update(bearer).digest("hex")],
  );
  db.run(
    `WITH fixtures(id,task_id,org_id,project_id,author_id,author_handle) AS (
       VALUES ('reject-0001','local-task','home','local','author','writer'),
              ('accept-0002','local-task','home','local','author','writer'),
              ('race-0003','local-task','home','local','author','writer'),
              ('self-0004','local-task','home','local','reviewer','reviewer'),
              ('foreign-0005','foreign-task','foreign','remote','outsider','outsider')
     )
     INSERT INTO lessons
       (id,task_id,org_id,project_id,author_id,author_handle,body,scope,type,confidence,status,created_at)
     SELECT id,task_id,org_id,project_id,author_id,author_handle,?,'project','lesson',.75,'pending',1
     FROM fixtures`,
    [original],
  );
  return { admin, ordinary };
}

interface Review {
  decision: "accept" | "reject";
  reason: string;
  body?: string;
}

function human(client: Api, id: string, review: Review) {
  return client.call("POST", `${base}/${id}`, { body: review });
}

async function agent(server: Booted, lessonId: string, review: Review) {
  const response = await fetch(`${server.base}/mcp`, {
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
      params: { name: "lesson_review", arguments: { lessonId, ...review } },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

const reply = (text: string) => ({ content: [{ type: "text", text }] });
const denied = (text: string) => ({ ...reply(text), isError: true });

interface StoredDecision {
  status: string;
  reviewer_id: string | null;
  reason: string | null;
  body: string;
  note_id: string | null;
  decided_at: number | null;
}

function lesson(db: Database, id: string) {
  return db
    .query<StoredDecision, [string]>(
      "SELECT status, reviewer_id, reason, body, note_id, decided_at FROM lessons WHERE id = ?",
    )
    .get(id);
}

function expectPromotion(
  server: Booted,
  db: Database,
  id: string,
  reviewer: "admin" | "reviewer",
  reason: string,
  reviewerRemoved = false,
) {
  const disk = `orgs/home/projects/local/lessons/verify-the-isolated-checkout-before-publishing-${id.replaceAll("-", "").slice(-8)}.md`;
  const tags = ["lesson", "task-7", `lesson-${id}`];
  const text = readFileSync(join(server.home, "memory", disk), "utf8");
  const note = db
    .query<{ id: string; tags: string }, [string]>("SELECT * FROM notes WHERE disk = ?")
    .get(disk);
  if (!note) throw new Error(`Missing promoted note at ${disk}: ${server.stderr()}`);
  expect(note).toMatchObject({
    disk,
    scope: "project",
    org_id: "home",
    project_id: "local",
    member_id: null,
    type: "lesson",
    source_agent: "writer",
    confidence: 0.75,
  });
  expect(JSON.parse(note.tags)).toEqual(tags);
  expect(text).toContain(note.id);
  expect(text.trimEnd().endsWith(edited)).toBe(true);
  expect(lesson(db, id)).toEqual({
    status: "accepted",
    reviewer_id: reviewerRemoved ? null : reviewer,
    reason,
    body: edited,
    note_id: note.id,
    decided_at: expect.any(Number),
  });
  expect(
    db
      .query(
        `SELECT note_id, disk, org_id, op, actor, member_id, run_id, after_text, after_hash
     FROM note_writes WHERE note_id = ? OR disk = ?`,
      )
      .all(note.id, disk),
  ).toEqual([
    {
      note_id: note.id,
      disk,
      org_id: "home",
      op: "create",
      actor: "writer",
      member_id: "author",
      run_id: reviewer === "reviewer" ? "review-run" : null,
      after_text: text,
      after_hash: new Bun.CryptoHasher("sha256").update(text).digest("hex"),
    },
  ]);
  return note.id;
}

async function expectRejected(server: Booted, db: Database, admin: Api, ordinaryClient: Api) {
  const reject = {
    decision: "reject",
    reason: "Usage belongs in the runbook.",
    body: edited,
  } as const;

  const ordinary = await human(ordinaryClient, "reject-0001", reject);
  expect(ordinary.status).toBe(403);
  expect(await ordinary.json()).toEqual({ error: "forbidden" });
  const foreign = await human(admin, "foreign-0005", reject);
  expect(foreign.status).toBe(404);
  expect(await foreign.json()).toEqual({ error: "not_found", message: "no such lesson" });
  expect(await agent(server, "foreign-0005", reject)).toEqual(denied(deny));
  expect(await agent(server, "self-0004", reject)).toEqual(denied(deny));
  expect(db.query("SELECT DISTINCT status FROM lessons").all()).toEqual([{ status: "pending" }]);

  const rejected = await human(admin, "reject-0001", reject);
  expect(rejected.status).toBe(200);
  expect(await rejected.json()).toEqual({
    id: "reject-0001",
    taskId: "local-task",
    orgId: "home",
    projectId: "local",
    authorId: "author",
    authorHandle: "writer",
    body: original,
    scope: "project",
    type: "lesson",
    status: "rejected",
    reviewerId: "admin",
    reason: reject.reason,
    noteId: null,
    createdAt: 1,
    decidedAt: expect.any(Number),
  });
  expect(db.query("SELECT id FROM notes").all()).toEqual([]);
  expect(db.query("SELECT id FROM note_writes").all()).toEqual([]);
}

async function expectOneWinner(server: Booted, db: Database, admin: Api, accept: Review) {
  const humanAccept = { ...accept, reason: "Confirmed by a human administrator." };
  const [http, mcp] = await Promise.all([
    human(admin, "race-0003", humanAccept),
    agent(server, "race-0003", accept),
  ]);
  if (http.status === 200) {
    expect(mcp).toEqual(denied("already decided"));
    const noteId = expectPromotion(server, db, "race-0003", "admin", humanAccept.reason);
    expect(((await http.json()) as LessonView).noteId).toBe(noteId);
  } else {
    expect(http.status).toBe(409);
    expect(await http.json()).toEqual({ error: "conflict", message: "already decided" });
    expect(mcp).toEqual(reply("accepted lesson race-0003"));
    expectPromotion(server, db, "race-0003", "reviewer", accept.reason);
  }
  expect(db.query("SELECT COUNT(*) AS count FROM notes").get()).toEqual({ count: 2 });
  expect(db.query("SELECT COUNT(*) AS count FROM note_writes").get()).toEqual({ count: 2 });
}

test("C2-memory-lesson-review: HTTP and MCP enforce review authority and promote a lesson once [phase:2] [slice:memory]", async () => {
  let sessions: ReturnType<typeof seed> | undefined;
  const server = await boot({
    agents: [],
    env: vaultEnv,
    seed(db) {
      sessions = seed(db);
    },
  });
  try {
    if (!sessions) throw new Error("Missing review sessions");
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const admin = api(server, sessions.admin);
    await expectRejected(server, db, admin, api(server, sessions.ordinary));
    const accept = {
      decision: "accept",
      body: edited,
      reason: "Confirmed on the review run.",
    } as const;
    expect(await agent(server, "accept-0002", accept)).toEqual(
      reply("accepted lesson accept-0002"),
    );
    expectPromotion(server, db, "accept-0002", "reviewer", accept.reason);

    await expectOneWinner(server, db, admin, accept);
  } finally {
    await server.stop();
  }
});

function restartPublication(
  backup: string,
  disk: string,
  published?: string,
  reviewerRemoved = false,
) {
  return boot({
    agents: [],
    env: vaultEnv,
    seed(db) {
      seed(db);
      db.run("ATTACH DATABASE ? AS failure", [backup]);
      db.exec(`
            DELETE FROM lessons WHERE id = 'accept-0002';
            INSERT INTO lessons SELECT * FROM failure.lessons WHERE id = 'accept-0002';
            INSERT INTO pending_note_creates SELECT * FROM failure.pending_note_creates;
            DETACH DATABASE failure;
          `);
      if (reviewerRemoved) {
        db.exec("PRAGMA foreign_keys = ON");
        db.run("DELETE FROM members WHERE id = 'reviewer'");
        expect(lesson(db, "accept-0002")?.reviewer_id).toBeNull();
      }
      if (published) {
        const home = dirname(db.filename);
        const target = join(home, "memory", disk);
        mkdirSync(dirname(target), { recursive: true, mode: 0o700 });
        copyFileSync(published, target);
      }
    },
  });
}

function bootWithBlockedLink() {
  return boot({
    agents: [],
    env: vaultEnv,
    seed(db) {
      seed(db);
      db.exec(`
          CREATE TRIGGER fixture_fail_lesson_link BEFORE UPDATE OF note_id ON lessons
          WHEN NEW.id = 'accept-0002' AND NEW.note_id IS NOT NULL
          BEGIN SELECT RAISE(ABORT, 'fixture blocked lesson link'); END
        `);
    },
  });
}

function blockedPublication(failed: Booted, reason: string) {
  const backup = join(failed.home, "harness.db");
  using before = new Database(backup, { readonly: true });
  const decision = lesson(before, "accept-0002");
  if (!decision) throw new Error("Missing failed review");
  expect(decision).toEqual({
    status: "accepted",
    reviewer_id: "reviewer",
    reason,
    body: edited,
    note_id: null,
    decided_at: expect.any(Number),
  });
  const pending = before
    .query<{ disk: string; note_id: string; audit_id: string }, []>(
      "SELECT disk, note_id, audit_id FROM pending_note_creates",
    )
    .all();
  expect(pending).toHaveLength(1);
  const intent = pending[0];
  if (!intent) throw new Error("Missing persisted publication");
  const published = join(failed.home, "memory", intent.disk);
  const bytes = readFileSync(published);
  expect(before.query("SELECT id FROM notes").all()).toEqual([]);
  expect(before.query("SELECT id FROM note_writes").all()).toEqual([]);

  return { backup, decision, intent, published, bytes };
}

for (const { phase, publishedInitially, reviewerRemoved } of [
  { phase: "after publication", publishedInitially: true, reviewerRemoved: false },
  { phase: "before publication", publishedInitially: false, reviewerRemoved: false },
  {
    phase: "before publication after reviewer removal",
    publishedInitially: false,
    reviewerRemoved: true,
  },
  {
    phase: "after publication and reviewer removal",
    publishedInitially: true,
    reviewerRemoved: true,
  },
]) {
  test.skipIf(process.env.HARNESS_TARGET !== "zig")(
    `C2-memory-lesson-review: Zig resumes a committed promotion ${phase} [phase:2] [slice:memory]`,
    async () => {
      const failed = await bootWithBlockedLink();
      let restarted: Booted | undefined;
      try {
        const review = {
          decision: "accept",
          body: edited,
          reason: "Recover the published lesson.",
        } as const;
        const result = await agent(failed, "accept-0002", review);
        expect(result.isError).toBe(true);
        const { backup, decision, intent, published, bytes } = blockedPublication(
          failed,
          review.reason,
        );
        restarted = await restartPublication(
          backup,
          intent.disk,
          publishedInitially ? published : undefined,
          reviewerRemoved,
        );
        using after = new Database(join(restarted.home, "harness.db"), { readonly: true });
        expect(
          expectPromotion(
            restarted,
            after,
            "accept-0002",
            "reviewer",
            review.reason,
            reviewerRemoved,
          ),
        ).toBe(intent.note_id);
        expect(lesson(after, "accept-0002")).toEqual({
          ...decision,
          reviewer_id: reviewerRemoved ? null : decision.reviewer_id,
          note_id: intent.note_id,
        });
        expect(after.query("SELECT id FROM notes").all()).toEqual([{ id: intent.note_id }]);
        expect(after.query("SELECT id FROM note_writes").all()).toEqual([{ id: intent.audit_id }]);
        expect(after.query("SELECT rowid FROM notes_fts").all()).toEqual(
          after.query("SELECT seq AS rowid FROM notes").all(),
        );
        expect(after.query("SELECT disk FROM pending_note_creates").all()).toEqual([]);
        expect(readFileSync(join(restarted.home, "memory", intent.disk))).toEqual(bytes);
        if (!reviewerRemoved) {
          expect(await agent(restarted, "accept-0002", review)).toEqual(denied("already decided"));
        }
      } finally {
        await restarted?.stop();
        await failed.stop();
      }
    },
  );
}
