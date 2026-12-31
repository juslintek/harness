import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const peers = "/api/federation/peers";
const shares = "/api/federation/shares";

const first = {
  id: "peer-old",
  name: "Old peer",
  url: "https://old.example.test",
  fingerprint: "2c26b46b68ffc68f",
  pairedAt: 10,
  lastSeenAt: null,
  revokedAt: 20,
};
const second = {
  id: "peer-a",
  name: "Peer A",
  url: "https://a.example.test",
  fingerprint: "db8fed54159afe40",
  pairedAt: 11,
  lastSeenAt: 17,
  revokedAt: 21,
};
const third = {
  id: "peer-b",
  name: "Peer B",
  url: "https://b.example.test",
  fingerprint: "04b8d34e20e604ca",
  pairedAt: 11,
  lastSeenAt: null,
  revokedAt: 22,
};

function seedFederation(db: Database) {
  const instanceAdmin = seedSession(db, { admin: true });
  const owner = seedSession(db);
  const admin = seedSession(db);
  const member = seedSession(db);
  const remoteOwner = seedSession(db);

  const peer = db.query(
    "INSERT INTO peers (id, name, url, public_key, paired_at, last_seen_at, revoked_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
  );
  for (const [row, publicKey] of [
    [third, "-w"],
    [second, " +/8= "],
    [first, "Zm9v"],
  ] as const) {
    peer.run(row.id, row.name, row.url, publicKey, row.pairedAt, row.lastSeenAt, row.revokedAt);
  }

  db.run(`
    INSERT INTO orgs (id, slug, name, created_at, home_instance) VALUES
      ('home', 'home', 'Home', 1, NULL),
      ('other', 'other', 'Other', 1, NULL),
      ('remote-a', 'remote-a', 'Remote A', 1, 'peer-a'),
      ('remote-b', 'remote-b', 'Remote B', 1, 'peer-b'),
      ('remote-absent', 'remote-absent', 'Remote without peer', 1, 'missing')
  `);
  const seat = db.query(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, ?, 'human', ?, ?, ?, ?, 1)",
  );
  seat.run("home-owner", "home", owner.userId, "owner", "Owner", "owner");
  seat.run("home-admin", "home", admin.userId, "admin", "Admin", "admin");
  seat.run("home-member", "home", member.userId, "member", "Member", "member");
  seat.run("remote-owner", "remote-a", remoteOwner.userId, "owner", "Remote owner", "owner");

  db.run(`
    INSERT INTO projects (id, org_id, key, name, created_at, home_instance) VALUES
      ('owned', 'home', 'OWN', 'Owned project', 1, NULL),
      ('unowned', 'other', 'OTHER', 'Other project', 1, NULL),
      ('copy', 'home', 'COPY', 'Remote copy', 1, 'peer-a')
  `);
  db.run(`
    INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at) VALUES
      ('tie-b', 'owned', 'remote-b', 'read', 'home-owner', 5),
      ('tie-a', 'owned', 'remote-a', 'write', 'home-owner', 5),
      ('older', 'owned', 'remote-absent', 'read', 'home-owner', 4),
      ('local', 'owned', 'other', 'write', 'home-owner', 2),
      ('unowned', 'unowned', 'remote-a', 'write', 'home-owner', 2),
      ('copy', 'copy', 'remote-b', 'read', 'home-owner', 2)
  `);
  return { instanceAdmin, owner, admin, member, remoteOwner };
}

test("C2-federation-reads [phase:2] [slice:federation] lists peers and shares to their authorized users", async () => {
  let sessions!: ReturnType<typeof seedFederation>;
  const server = await boot({
    seed(db) {
      sessions = seedFederation(db);
    },
  });
  const { instanceAdmin, owner, admin, member, remoteOwner } = sessions;
  const noOrigin = { headers: { origin: null } };
  try {
    for (const path of [peers, shares]) {
      const anonymous = await api(server).call("GET", path);
      expect(anonymous.status).toBe(401);
      expect(await anonymous.json()).toEqual({ error: "unauthorized" });
    }
    const forbidden = await api(server, owner).call("GET", peers);
    expect(forbidden.status).toBe(403);
    expect(await forbidden.json()).toEqual({ error: "forbidden" });
    expect(await api(server, instanceAdmin).json("GET", peers, noOrigin)).toEqual([
      first,
      second,
      third,
    ]);

    const visible = [
      { peerId: "missing", peerName: null, permission: "read" },
      { peerId: "peer-a", peerName: "Peer A", permission: "write" },
      { peerId: "peer-b", peerName: "Peer B", permission: "read" },
    ].map((row) => ({ projectId: "owned", projectName: "Owned project", ...row }));
    for (const session of [owner, admin]) {
      expect(await api(server, session).json("GET", shares, noOrigin)).toEqual(visible);
    }
    for (const session of [instanceAdmin, member, remoteOwner]) {
      expect(await api(server, session).json("GET", shares, noOrigin)).toEqual([]);
    }
  } finally {
    await server.stop();
  }
});
