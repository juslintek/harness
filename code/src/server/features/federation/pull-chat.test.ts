import { expect, test } from "bun:test";
import type { WsMessage } from "../../../shared/realtime";
import { openDb } from "../../db/db";
import type { Change } from "./apply";
import { flushPending } from "./bodies";
import { onReplicatedChat } from "./chat-changes";
import { changesFor, PAGE_LIMIT } from "./feed";
import { formatHlc } from "./hlc";
import { pullPeer } from "./pull";
import { setApplying } from "./schema";
import {
  answerFeed,
  bootNode,
  cursorOf,
  feedOf,
  type Node,
  pairNodes,
  peerChange,
  peerOn,
  pull,
  seedProject,
  shareTo,
  stubMemberOf,
  writePair,
} from "./sync-kit";

async function pullOne(a: Node, b: Node, seq: number, change: Change, db = a.db) {
  const restore = answerFeed((url) => {
    expect(url.searchParams.get("since")).toBe(String(seq - 1));
    return Response.json({ changes: [feedOf(seq, change)], next: seq });
  });
  try {
    return await pullPeer(db, a.home, peerOn(a, b));
  } finally {
    restore();
  }
}

async function reverseChat() {
  const { a, b, seed } = await writePair();
  const channel = a.db
    .query<{ id: string }, [string]>("SELECT id FROM channels WHERE project_id = ?")
    .get(seed.projectId);
  const org = a.db
    .query<{ id: string }, [string]>("SELECT id FROM orgs WHERE home_instance = ?")
    .get(b.instanceId);
  if (!channel || !org) throw new Error("project channel or peer org missing");
  const now = Date.now();
  const message = (id: string, root: string | null, author: string): Change =>
    peerChange(b, "messages", id, seed.projectId, {
      id,
      channel_id: channel.id,
      thread_root_id: root,
      author_id: author,
      body: id,
      created_at: now,
      edited_at: null,
    });
  const reply = message("reply", "root", "new-author");
  const root = message("root", null, "m-bee");
  const author = peerChange(b, "members", "new-author", seed.projectId, {
    id: "new-author",
    org_id: org.id,
    kind: "human",
    handle: "late",
    display_name: "Late Author",
    role: "member",
    created_at: now,
  });
  return { a, b, reply, root, author, channelId: channel.id };
}

test("a reply survives the cursor moving ahead of its edited root and author's revisions", async () => {
  const { a, b, reply, root, author, channelId } = await reverseChat();
  const nudges: WsMessage[] = [];
  const off = onReplicatedChat(a.db, (projects) => {
    nudges.push(...(projects.get(reply.project_id) ?? []));
  });
  try {
    expect(await pullOne(a, b, 1, reply)).toEqual({ applied: 0, rejected: 0, stale: 0 });
    expect(cursorOf(a, b)).toBe("1");
    expect(a.db.query("SELECT id FROM messages WHERE id = 'reply'").get()).toBeNull();
    expect(nudges).toEqual([]);

    await pullOne(a, b, 2, root);
    expect(cursorOf(a, b)).toBe("2");
    expect(a.db.query("SELECT id FROM messages WHERE id = 'root'").get()).toEqual({ id: "root" });
    expect(a.db.query("SELECT id FROM messages WHERE id = 'reply'").get()).toBeNull();

    const reopened = openDb(`${a.home}/harness.db`);
    const offReopened = onReplicatedChat(reopened, (projects) => {
      nudges.push(...(projects.get(reply.project_id) ?? []));
    });
    try {
      expect(await pullOne(a, b, 3, author, reopened)).toEqual({
        applied: 2,
        rejected: 0,
        stale: 0,
      });
    } finally {
      offReopened();
      reopened.close();
    }
    expect(nudges).toEqual([
      { type: "chat", channelId, messageId: "root", threadRootId: null },
      { type: "chat", channelId, messageId: "reply", threadRootId: "root" },
    ]);
    expect((await pullOne(a, b, 4, root)).stale).toBe(1);
    expect(nudges).toHaveLength(2);
    expect(cursorOf(a, b)).toBe("4");
    expect(
      a.db.query("SELECT thread_root_id, author_id FROM messages WHERE id = 'reply'").get(),
    ).toEqual({ thread_root_id: "root", author_id: "new-author" });
  } finally {
    off();
    a.stop();
    b.stop();
  }
});

test("downgrading a grant discards its pending message before later revisions arrive", async () => {
  const { a, b, reply, root, author } = await reverseChat();
  try {
    await pullOne(a, b, 1, reply);
    a.db.run("UPDATE grants SET permission = 'read' WHERE project_id = ?", [reply.project_id]);
    expect(await pullOne(a, b, 2, root)).toEqual({ applied: 0, rejected: 2, stale: 0 });

    a.db.run("UPDATE grants SET permission = 'write' WHERE project_id = ?", [reply.project_id]);
    await pullOne(a, b, 3, root);
    await pullOne(a, b, 4, author);
    expect(a.db.query("SELECT id FROM messages WHERE id = 'reply'").get()).toBeNull();
  } finally {
    a.stop();
    b.stop();
  }
});

test("a root tombstone retires an older pending reply", async () => {
  const { a, b, reply, root, author } = await reverseChat();
  try {
    await pullOne(a, b, 1, reply);
    a.db.run(
      "INSERT INTO fed_tombstones (table_name, row_id, hlc, origin_instance) VALUES ('messages', ?, ?, ?)",
      [root.row_id, reply.hlc, a.instanceId],
    );
    expect(await pullOne(a, b, 2, author)).toEqual({ applied: 1, rejected: 1, stale: 0 });
    const newRoot = {
      ...root,
      hlc: formatHlc(Date.now(), 9999, b.instanceId),
    };
    expect(await pullOne(a, b, 3, newRoot)).toEqual({ applied: 1, rejected: 0, stale: 0 });
    expect(a.db.query("SELECT id FROM messages WHERE id = 'reply'").get()).toBeNull();
  } finally {
    a.stop();
    b.stop();
  }
});

test("the inbox cap leaves the cursor and the rest of the overflowing page unchanged", async () => {
  const { a, b, reply, root } = await reverseChat();
  const maxPending = 4 * PAGE_LIMIT;
  const data = JSON.parse(reply.data ?? "{}");
  const pending = (seq: number) => {
    const id = `pending-${seq}`;
    return feedOf(seq, { ...reply, row_id: id, data: JSON.stringify({ ...data, id }) });
  };
  const restore = answerFeed((url) => {
    const since = Number(url.searchParams.get("since"));
    const changes =
      since === maxPending
        ? [feedOf(since + 1, root), pending(since + 2)]
        : Array.from({ length: PAGE_LIMIT }, (_, i) => pending(since + i + 1));
    return Response.json({ changes, next: changes.at(-1)?.seq });
  });
  try {
    await expect(pull(a, b)).rejects.toThrow("peer project chat inbox is full");
    expect(cursorOf(a, b)).toBe(String(maxPending));
    expect(a.db.query("SELECT id FROM messages WHERE id = 'root'").get()).toBeNull();
  } finally {
    restore();
    a.stop();
    b.stop();
  }
});

function lateChatRevisions(a: Node, seed: ReturnType<typeof seedProject>): void {
  const channel = a.db
    .query<{ id: string }, [string]>("SELECT id FROM channels WHERE project_id = ?")
    .get(seed.projectId);
  if (!channel) throw new Error("project channel missing");
  const now = Date.now();
  const put = a.db.query(`INSERT INTO messages
    (id, channel_id, thread_root_id, author_id, body, created_at) VALUES (?, ?, ?, ?, ?, ?)`);
  put.run("root", channel.id, null, seed.memberId, "initial", now);
  flushPending(a.db, a.home);
  put.run("reply", channel.id, "root", seed.memberId, "reply", now);
  a.db.transaction(() => {
    for (let i = 0; i < PAGE_LIMIT; i += 1) {
      put.run(`filler-${i}`, channel.id, null, seed.memberId, "filler", now);
    }
  })();
  flushPending(a.db, a.home);
  a.db.run("UPDATE messages SET body = 'edited root', edited_at = ? WHERE id = 'root'", [now]);
  a.db.run("UPDATE channels SET name = 'renamed channel' WHERE id = ?", [channel.id]);
  a.db.run("UPDATE members SET display_name = 'edited author' WHERE id = ?", [seed.memberId]);
  flushPending(a.db, a.home);
}

test("the signed home feed restores a thread when current revisions put its dependencies on a later page", async () => {
  const [a, b] = await Promise.all([bootNode(), bootNode()]);
  try {
    await pairNodes(a, b);
    const seed = seedProject(a);
    expect((await shareTo(a, seed, b, "read")).status).toBe(201);
    lateChatRevisions(a, seed);

    const first = changesFor(a.db, b.instanceId, 0, PAGE_LIMIT);
    expect(first.changes).toHaveLength(PAGE_LIMIT);
    expect(first.changes.some((change) => change.rowId === "reply")).toBe(true);
    expect(
      first.changes.some((change) => change.rowId === "root" || change.table === "channels"),
    ).toBe(false);

    expect((await pull(b, a)).rejected).toBe(0);
    expect(b.db.query("SELECT body FROM messages WHERE id = 'root'").get()).toEqual({
      body: "edited root",
    });
    expect(b.db.query("SELECT thread_root_id FROM messages WHERE id = 'reply'").get()).toEqual({
      thread_root_id: "root",
    });
    expect(b.db.query("SELECT COUNT(*) AS n FROM messages").get()).toEqual({ n: PAGE_LIMIT + 2 });
  } finally {
    a.stop();
    b.stop();
  }
});

test.each([
  { name: "empty local placeholder", origin: "local", populated: false, replaces: true },
  { name: "populated local channel", origin: "local", populated: true, replaces: false },
  { name: "empty foreign channel", origin: "foreign", populated: false, replaces: false },
])("a canonical copy channel only replaces an empty local placeholder: $name", async (fixture) => {
  const [a, b] = await Promise.all([bootNode(), bootNode()]);
  try {
    await pairNodes(a, b);
    const seed = seedProject(a);
    await shareTo(a, seed, b, "read");
    await pull(b, a);

    const channel = a.db
      .query<{ id: string }, [string]>("SELECT id FROM channels WHERE project_id = ?")
      .get(seed.projectId);
    if (!channel) throw new Error("project channel missing");
    const origin = fixture.origin === "local" ? b.instanceId : fixture.origin;
    b.db.transaction(() => {
      setApplying(b.db, true);
      b.db.run("UPDATE channels SET id = 'legacy', origin_instance = ? WHERE id = ?", [
        origin,
        channel.id,
      ]);
      setApplying(b.db, false);
    })();
    b.db.run(
      "INSERT INTO channel_members (channel_id, member_id, last_read_at) VALUES ('legacy', ?, 42)",
      [stubMemberOf(b, b.admin.userId)],
    );
    if (fixture.populated) {
      b.db.run(
        "INSERT INTO messages (id, channel_id, body, created_at) VALUES ('legacy-post', 'legacy', 'keep', 1)",
      );
    }
    a.db.run("UPDATE channels SET name = 'canonical' WHERE id = ?", [channel.id]);
    expect((await pull(b, a)).rejected).toBe(fixture.replaces ? 0 : 1);
    const expected = fixture.replaces ? channel.id : "legacy";
    expect(b.db.query("SELECT id FROM channels WHERE project_id = ?").get(seed.projectId)).toEqual({
      id: expected,
    });
    expect(b.db.query("SELECT channel_id, last_read_at FROM channel_members").get()).toEqual({
      channel_id: expected,
      last_read_at: 42,
    });
    if (fixture.populated) {
      expect(b.db.query("SELECT body FROM messages WHERE id = 'legacy-post'").get()).toEqual({
        body: "keep",
      });
    }
  } finally {
    a.stop();
    b.stop();
  }
});
