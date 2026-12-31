import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const path = "/api/deploy/requests";
const createdAt = 1_800_000_000_000;
const binaryPath = "/fixture/dist/harness";
const binarySha256 = "a".repeat(64);
const loopback = { id: "ssh:local", kind: "ssh", name: "Local", address: "::1" };
const remote = {
  id: "tailscale:fixture",
  kind: "tailscale",
  name: "Remote fixture",
  address: "fixture.invalid",
  user: "fixture",
  port: 2222,
  note: "Seeded snapshot",
};

function seedRequests(db: Database, adminId: string): void {
  const insert = db.query(
    "INSERT INTO deploy_requests (id, target, binary_path, binary_sha256, port, status, requested_by, decided_by, created_at, decided_at, result) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
  );
  insert.run(
    "same-b",
    JSON.stringify({ ...loopback, unknown: "stripped" }),
    binaryPath,
    binarySha256,
    4100,
    "pending",
    adminId,
    null,
    createdAt,
    null,
    null,
  );
  insert.run(
    "same-a/ü +%",
    JSON.stringify(remote),
    binaryPath,
    binarySha256,
    65535,
    "failed",
    adminId,
    adminId,
    createdAt,
    createdAt + 1,
    '{"error":"fixture failure","details":[{"code":1,"code":3},1e999]}',
  );
  insert.run(
    "older",
    JSON.stringify(loopback),
    binaryPath,
    binarySha256,
    1,
    "denied",
    adminId,
    adminId,
    createdAt - 1,
    createdAt,
    null,
  );
}

async function assertAccess(server: Booted, member: SeededSession, paths: string[]): Promise<void> {
  for (const route of paths) {
    const anonymous = await api(server).call("GET", route);
    expect(anonymous.status).toBe(401);
    expect(await anonymous.json()).toEqual({ error: "unauthorized" });

    const forbidden = await api(server, member).call("GET", route);
    expect(forbidden.status).toBe(403);
    expect(await forbidden.json()).toEqual({ error: "forbidden" });
  }
}

function assertPending(row: unknown, adminId: string): void {
  expect(row).toEqual({
    id: "same-b",
    target: loopback,
    binaryPath,
    binarySha256,
    port: 4100,
    status: "pending",
    requestedBy: adminId,
    decidedBy: null,
    createdAt,
    decidedAt: null,
    result: null,
    steps: {
      copy: { from: binaryPath, to: "/home/USER/.harness/bin/harness", mode: "0755" },
      unit: {
        linux: {
          path: "/home/USER/.config/systemd/user/harness.service",
          text: expect.stringContaining(
            "ExecStart=/home/USER/.harness/bin/harness\nEnvironment=HARNESS_HOME=/home/USER/.harness/home\nEnvironment=HARNESS_PORT=4100\nEnvironment=HARNESS_HOST=127.0.0.1\n",
          ),
        },
        darwin: {
          path: "/Users/USER/Library/LaunchAgents/dev.harness.instance.plist",
          text: expect.stringContaining(
            "<key>HARNESS_PORT</key>\n    <string>4100</string>\n    <key>HARNESS_HOST</key>\n    <string>127.0.0.1</string>",
          ),
        },
      },
      invite: {
        path: "/home/USER/.harness/home/pair-invite",
        mode: "0600",
        note: "random one-time pairing code; the new instance reads it at boot and deletes the file",
      },
      commands: {
        linux: [
          ["systemctl", "--user", "daemon-reload"],
          ["systemctl", "--user", "enable", "--now", "harness.service"],
        ],
        darwin: [
          [
            "launchctl",
            "load",
            "-w",
            "/Users/USER/Library/LaunchAgents/dev.harness.instance.plist",
          ],
        ],
      },
      health: "http://localhost:4100/api/health",
      pairing:
        "this instance pairs with the new one using that code; no key, login or database is copied",
    },
  });
}

function assertFailed(row: unknown, adminId: string): void {
  expect(row).toMatchObject({
    target: remote,
    port: 65535,
    status: "failed",
    decidedBy: adminId,
    decidedAt: createdAt + 1,
    result: { error: "fixture failure", details: [{ code: 3 }, null] },
    steps: {
      unit: {
        linux: { text: expect.stringContaining("Environment=HARNESS_PORT=65535\n") },
        darwin: { text: expect.stringContaining("<string>65535</string>") },
      },
      health: "curl http://localhost:65535/api/health, run on the target over the same connection",
      pairing:
        "not done for a remote target (no code is written): pairing needs https, so give the new instance a tunnel and pair from Federation; no key, login or database is copied",
    },
  });
}

test("C2-deploy-requests lists and reads stored previews for instance admins [phase:2] [slice:deploy]", async () => {
  let admin!: SeededSession;
  let member!: SeededSession;
  const server = await boot({
    seed(db) {
      admin = seedSession(db, { admin: true });
      member = seedSession(db);
      seedRequests(db, admin.userId);
    },
  });
  try {
    const detail = `${path}/${encodeURIComponent("same-a/ü +%")}`;
    await assertAccess(server, member, [path, detail, `${path}/missing`]);

    const client = api(server, admin);
    const rows = await client.json<{ id: string }[]>("GET", path, { headers: { origin: null } });
    expect(rows.map(({ id }) => id)).toEqual(["same-b", "same-a/ü +%", "older"]);
    assertPending(rows[0], admin.userId);
    assertFailed(rows[1], admin.userId);
    expect(await client.json("GET", detail)).toEqual(rows[1]);

    const missing = await client.call("GET", `${path}/missing`);
    expect(missing.status).toBe(404);
    expect(await missing.json()).toEqual({ error: "not_found" });
  } finally {
    await server.stop();
  }
});
