import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/bridge/links";

test("C2-bridge-reads: only org admins and owners can list their links [phase:2] [slice:bridge]", async () => {
  let admin!: SeededSession;
  let owner!: SeededSession;
  let instanceAdmin!: SeededSession;
  const server = await boot({
    seed(db) {
      admin = seedSession(db);
      owner = seedSession(db);
      instanceAdmin = seedSession(db, { admin: true, stepUp: true });
      db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('org-a', 'first', 'First', 1), ('org-b', 'second', 'Second', 2),
          ('org-c', 'empty', 'Empty', 3);
        INSERT INTO channels (id, org_id, kind, name, created_at) VALUES
          ('channel-a', 'org-a', 'org', 'General', 1),
          ('channel-b', 'org-b', 'org', 'General', 2);
        INSERT INTO bridges (id, org_id, channel_id, kind, external_id, created_at) VALUES
          ('recent', 'org-a', 'channel-a', 'telegram', '-1001', 30),
          ('foreign', 'org-b', 'channel-b', 'slack', 'C200', 20),
          ('earliest', 'org-a', 'channel-a', 'slack', 'C100', 10);
      `);
      db.run(
        `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
         VALUES ('admin-a', 'org-a', 'human', ?, 'admin', 'Admin', 'admin', 1),
                ('owner-a', 'org-a', 'human', ?, 'owner', 'Owner', 'owner', 1),
                ('owner-c', 'org-c', 'human', ?, 'owner', 'Owner', 'owner', 3),
                ('member-a', 'org-a', 'human', ?, 'member', 'Member', 'member', 1)`,
        [admin.userId, owner.userId, owner.userId, instanceAdmin.userId],
      );
    },
  });
  try {
    const first = `${path}?org=first`;
    const adminApi = api(server, admin);
    const ownerApi = api(server, owner);
    const expected = [
      {
        id: "earliest",
        orgId: "org-a",
        channelId: "channel-a",
        kind: "slack",
        externalId: "C100",
        createdAt: 10,
      },
      {
        id: "recent",
        orgId: "org-a",
        channelId: "channel-a",
        kind: "telegram",
        externalId: "-1001",
        createdAt: 30,
      },
    ];
    expect(await adminApi.json("GET", first)).toEqual(expected);
    expect(await ownerApi.json("GET", first)).toEqual(expected);
    expect(await ownerApi.json("GET", `${path}?org=empty`)).toEqual([]);

    for (const target of [path, `${path}?org=`, `${path}?org=missing`, `${path}?org=second`]) {
      const denied = await adminApi.call("GET", target);
      expect(denied.status).toBe(404);
      expect(await denied.json()).toEqual({ error: "not_found" });
    }
    const memberDenied = await api(server, instanceAdmin).call("GET", first);
    expect(memberDenied.status).toBe(404);
    expect(await memberDenied.json()).toEqual({ error: "not_found" });
    expect((await api(server).call("GET", first)).status).toBe(401);
  } finally {
    await server.stop();
  }
});
