import { expect, test } from "bun:test";
import { createTask } from "../board/api";
import { flushPending } from "./bodies";
import { onReplicatedChat } from "./chat-changes";
import { changesFor, MAX_PAGE_BYTES, PAGE_LIMIT } from "./feed";
import { messageFixture, stopNodes } from "./pull-chat-fixture";
import { bootNode, cursorOf, type Node, pairNodes, pull, seedProject, shareTo } from "./sync-kit";

async function overflowFixture(a: Node, b: Node) {
  await pairNodes(a, b);
  const seed = seedProject(a);
  expect((await shareTo(a, seed, b, "read")).status).toBe(201);
  const { send, editRoot, now } = messageFixture(a, seed);
  send("existing-chat", null, "existing chat");
  await pull(b, a);
  let accepted = Number(cursorOf(b, a));
  a.db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES ('root-author', ?, 'human', 'root-user', 'root-author', 'Original author', 'member', ?)`,
    [seed.orgId, now],
  );
  send("root", null, "initial", "root-author");
  flushPending(a.db, a.home);
  const replies = 13 * PAGE_LIMIT - 1;
  a.db.transaction(() => {
    for (let i = 0; i < replies; i += 1) {
      send(`reply-${i}`, "root", "reply");
    }
  })();
  flushPending(a.db, a.home);
  editRoot();
  const task = createTask(a.db, {
    projectId: seed.projectId,
    createdBy: seed.memberId,
    title: "Later board row",
  });
  send("later-chat", null, "later chat");
  flushPending(a.db, a.home);
  a.db.run("UPDATE members SET display_name = 'Edited author' WHERE id = 'root-author'");
  flushPending(a.db, a.home);

  for (let i = 0; i < 4; i += 1) {
    const page = changesFor(a.db, b.instanceId, accepted, PAGE_LIMIT);
    expect(page.changes.filter((change) => change.data?.thread_root_id !== "root")).toEqual([]);
    accepted = page.next;
  }
  return { accepted, replies, taskId: task.id, projectId: seed.projectId };
}

function watchOverflow(a: Node, b: Node, taskId: string, projectId: string) {
  const inboxCount = () =>
    b.db
      .query(`SELECT json_array_length(value) AS n FROM fed_state WHERE key = ?`)
      .get(`pending:chat:${a.instanceId}`);
  const scanPosition = () =>
    b.db
      .query("SELECT value FROM fed_state WHERE key = ?")
      .get(`cursor:${a.instanceId}:chat-lookahead`);
  const laterTask = () => b.db.query("SELECT id FROM tasks WHERE id = ?").get(taskId);
  const laterChat = () => b.db.query("SELECT id FROM messages WHERE id = 'later-chat'").get();
  const root = () => b.db.query("SELECT body FROM messages WHERE id = 'root'").get();
  const duringRoot: unknown[] = [];
  const off = onReplicatedChat(b.db, (projects) => {
    if (
      projects.get(projectId)?.some((event) => event.type === "chat" && event.messageId === "root")
    ) {
      duringRoot.push({
        cursor: cursorOf(b, a),
        task: laterTask(),
        chat: laterChat(),
        root: root(),
      });
    }
  });
  return {
    inboxCount,
    scanPosition,
    laterTask,
    laterChat,
    duringRoot,
    off,
  };
}

test("the signed feed resumes a bounded chat scan and then imports every skipped row in order", async () => {
  const [a, b] = await Promise.all([bootNode(), bootNode()]);
  try {
    const { accepted, replies, taskId, projectId } = await overflowFixture(a, b);
    const { inboxCount, scanPosition, laterTask, laterChat, duringRoot, off } = watchOverflow(
      a,
      b,
      taskId,
      projectId,
    );
    try {
      expect(await pull(b, a)).toEqual({ applied: 0, rejected: 0, stale: 0 });
      expect(cursorOf(b, a)).toBe(String(accepted));
      expect(inboxCount()).toEqual({ n: 4 * PAGE_LIMIT });
      expect(scanPosition()).not.toBeNull();
      expect(duringRoot).toEqual([]);

      expect((await pull(b, a)).rejected).toBe(0);
      expect(b.db.query("SELECT display_name FROM members WHERE id = 'root-author'").get()).toEqual(
        { display_name: "Edited author" },
      );
      expect(cursorOf(b, a)).toBe(String(accepted));
      expect(duringRoot).toEqual([]);

      expect((await pull(b, a)).rejected).toBe(0);
      expect(duringRoot).toEqual([
        { cursor: String(accepted), task: null, chat: null, root: { body: "edited root" } },
      ]);
      expect(
        b.db.query("SELECT count(*) AS n FROM messages WHERE thread_root_id = 'root'").get(),
      ).toEqual({ n: replies });
      expect(laterTask()).toEqual({ id: taskId });
      expect(laterChat()).toEqual({ id: "later-chat" });
      expect(inboxCount()).toBeNull();
      expect(scanPosition()).toBeNull();
      expect(changesFor(a.db, b.instanceId, Number(cursorOf(b, a)), PAGE_LIMIT).changes).toEqual(
        [],
      );
    } finally {
      off();
    }
  } finally {
    stopNodes(a, b);
  }
}, 20_000);

test("the signed feed can resolve an over-byte-cap reply without an existing inbox", async () => {
  const [a, b] = await Promise.all([bootNode(), bootNode()]);
  try {
    await pairNodes(a, b);
    const seed = seedProject(a);
    expect((await shareTo(a, seed, b, "read")).status).toBe(201);
    const { send, editRoot } = messageFixture(a, seed);
    send("existing-chat", null, "existing");
    await pull(b, a);
    const before = Number(cursorOf(b, a));
    send("root", null, "initial");
    flushPending(a.db, a.home);
    const escaped = "\\".repeat(MAX_PAGE_BYTES / 4 + 128);
    send("big-reply", "root", escaped);
    send("big-filler", null, escaped);
    flushPending(a.db, a.home);
    editRoot();
    const onlyReply = changesFor(a.db, b.instanceId, before, 1);
    expect(onlyReply.changes.map((change) => change.rowId)).toEqual(["big-reply"]);
    expect(Buffer.byteLength(JSON.stringify(onlyReply))).toBeLessThan(MAX_PAGE_BYTES);
    expect(await pull(b, a)).toEqual({ applied: 3, rejected: 0, stale: 1 });
    expect(
      b.db.query("SELECT length(body) AS n FROM messages WHERE id = 'big-reply'").get(),
    ).toEqual({ n: escaped.length });
    expect(
      b.db.query("SELECT 1 FROM fed_state WHERE key = ?").get(`pending:chat:${a.instanceId}`),
    ).toBeNull();
  } finally {
    stopNodes(a, b);
  }
}, 20_000);
