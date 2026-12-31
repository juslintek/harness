import { expect, test } from "bun:test";
import { grantProject, listGrantOrgIds, revokeGrant } from "../orgs/api";
import { flushPending } from "./bodies";
import { onReplicatedChat } from "./chat-changes";
import { changesFor, PAGE_LIMIT } from "./feed";
import { messageFixture, stopNodes } from "./pull-chat-fixture";
import { bootNode, cursorOf, type Node, pairNodes, pull, seedProject, shareTo } from "./sync-kit";

async function grantOverflowFixture(a: Node, b: Node, changeAlternate = false) {
  await pairNodes(a, b);
  const seed = seedProject(a);
  expect((await shareTo(a, seed, b, "read")).status).toBe(201);
  const stub = a.db
    .query<{ id: string }, [string]>("SELECT id FROM orgs WHERE home_instance = ?")
    .get(b.instanceId);
  if (!stub) throw new Error("peer stub missing");
  const alternate = Bun.randomUUIDv7();
  a.db.run(
    "INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES (?, 'alternate', 'Alternate', ?, ?)",
    [alternate, Date.now(), b.instanceId],
  );
  grantProject(a.db, seed.projectId, alternate, "read", seed.memberId);
  a.db.run("UPDATE orgs SET name = 'Alternate grantee' WHERE id = ?", [alternate]);
  const { send, editRoot } = messageFixture(a, seed);
  send("existing-chat", null, "existing");
  expect((await pull(b, a)).rejected).toBe(0);
  const grantOrgs = () => listGrantOrgIds(b.db, seed.projectId).sort();
  expect(grantOrgs()).toEqual([alternate, stub.id].sort());
  const revoked = a.db
    .query<{ id: string }, [string, string]>(
      "SELECT id FROM grants WHERE project_id = ? AND org_id = ?",
    )
    .get(seed.projectId, stub.id);
  if (!revoked) throw new Error("original grant missing");
  const tombstone = () =>
    b.db
      .query(
        "SELECT hlc, origin_instance FROM fed_tombstones WHERE table_name = 'grants' AND row_id = ?",
      )
      .get(revoked.id);
  const { accepted, firstBlocked } = queueRevocation(
    a,
    b,
    seed.projectId,
    stub.id,
    revoked.id,
    { send, editRoot },
    changeAlternate
      ? () => grantProject(a.db, seed.projectId, alternate, "write", seed.memberId)
      : undefined,
  );
  return {
    projectId: seed.projectId,
    alternate,
    stubId: stub.id,
    accepted,
    firstBlocked,
    grantOrgs,
    tombstone,
  };
}

function queueRevocation(
  a: Node,
  b: Node,
  projectId: string,
  granteeOrgId: string,
  grantId: string,
  { send, editRoot }: Pick<ReturnType<typeof messageFixture>, "send" | "editRoot">,
  lookaheadGrant?: () => void,
) {
  let accepted = Number(cursorOf(b, a));
  send("root", null, "initial");
  flushPending(a.db, a.home);
  const replies = (from: number, to: number) =>
    a.db.transaction(() => {
      for (let i = from; i < to; i += 1) send(`reply-${i}`, "root", "reply");
    })();
  replies(0, 4 * PAGE_LIMIT);
  flushPending(a.db, a.home);
  revokeGrant(a.db, projectId, granteeOrgId);
  flushPending(a.db, a.home);
  replies(4 * PAGE_LIMIT, 6 * PAGE_LIMIT);
  flushPending(a.db, a.home);
  lookaheadGrant?.();
  flushPending(a.db, a.home);
  replies(6 * PAGE_LIMIT, 13 * PAGE_LIMIT);
  flushPending(a.db, a.home);
  editRoot();
  for (let i = 0; i < 4; i += 1) {
    accepted = changesFor(a.db, b.instanceId, accepted, PAGE_LIMIT).next;
  }
  const firstBlocked = changesFor(a.db, b.instanceId, accepted, 1).changes[0];
  expect(firstBlocked).toMatchObject({ table: "grants", rowId: grantId, op: "del" });
  return { accepted, firstBlocked };
}

function watchRevocation(
  a: Node,
  b: Node,
  { projectId, grantOrgs, tombstone }: Awaited<ReturnType<typeof grantOverflowFixture>>,
) {
  const deliveries: {
    cursor: ReturnType<typeof cursorOf>;
    grants: string[];
    tombstone: unknown;
  }[] = [];
  const off = onReplicatedChat(b.db, (projects) => {
    if (
      projects.get(projectId)?.some((event) => event.type === "chat" && event.messageId === "root")
    ) {
      deliveries.push({ cursor: cursorOf(b, a), grants: grantOrgs(), tombstone: tombstone() });
    }
  });
  return { deliveries, off };
}

test("overflow recovery commits the grant tombstone before publishing recovered chat", async () => {
  const [a, b] = await Promise.all([bootNode(), bootNode()]);
  try {
    const fixture = await grantOverflowFixture(a, b);
    const { accepted, alternate, stubId, firstBlocked, grantOrgs, tombstone } = fixture;
    const { deliveries, off } = watchRevocation(a, b, fixture);
    try {
      expect(await pull(b, a)).toEqual({ applied: 0, rejected: 0, stale: 0 });
      expect(cursorOf(b, a)).toBe(String(accepted));
      expect(grantOrgs()).toEqual([alternate, stubId].sort());
      expect(tombstone()).toBeNull();
      expect(deliveries).toEqual([]);

      expect((await pull(b, a)).rejected).toBe(0);
      expect(grantOrgs()).toEqual([alternate]);
      expect(deliveries).toEqual([
        {
          cursor: String(accepted),
          grants: [alternate],
          tombstone: { hlc: firstBlocked?.hlc, origin_instance: a.instanceId },
        },
      ]);
      expect(b.db.query("SELECT body FROM messages WHERE id = 'root'").get()).toEqual({
        body: "edited root",
      });
      expect(
        b.db.query("SELECT COUNT(*) AS n FROM messages WHERE thread_root_id = 'root'").get(),
      ).toEqual({
        n: 13 * PAGE_LIMIT,
      });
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

test("a later grant change keeps overflow recovery fenced across a scan checkpoint", async () => {
  const [a, b] = await Promise.all([bootNode(), bootNode()]);
  try {
    const fixture = await grantOverflowFixture(a, b, true);
    const { accepted, alternate, stubId, grantOrgs, tombstone } = fixture;
    const { deliveries, off } = watchRevocation(a, b, fixture);
    try {
      expect(await pull(b, a)).toEqual({ applied: 0, rejected: 0, stale: 0 });
      expect(cursorOf(b, a)).toBe(String(accepted));
      await expect(pull(b, a)).rejects.toThrow("peer project chat inbox is full");
      expect(cursorOf(b, a)).toBe(String(accepted));
      expect(grantOrgs()).toEqual([alternate, stubId].sort());
      expect(tombstone()).toBeNull();
      expect(deliveries).toEqual([]);
    } finally {
      off();
    }
  } finally {
    stopNodes(a, b);
  }
}, 20_000);
