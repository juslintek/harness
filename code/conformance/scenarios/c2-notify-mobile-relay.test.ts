import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { join } from "node:path";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const org = "native-relay";
const relaySecret = "synthetic-relay-signature-secret";
const sensitiveText = "fixture content ghp_abcdefghijklmnopqrstuvwxyz0123456789";

interface Device {
  id: string;
  bearer: string;
}

function seedDevice(db: Database, userId: string, sessionId: string, token: string): Device {
  const bearer = `hmob_${token}`;
  const digest = new Bun.CryptoHasher("sha256").update(bearer).digest("hex");
  const id = Bun.randomUUIDv7();
  const now = Date.now();
  db.run("UPDATE sessions SET method = 'mobile', token_hash = ? WHERE id = ?", [digest, sessionId]);
  db.run("INSERT INTO mobile_devices VALUES (?, ?, ?, 'Fixture', 'ios', 'fixture-public', ?, ?)", [
    id,
    userId,
    sessionId,
    now,
    now,
  ]);
  return { id, bearer };
}

function seedWorld(db: Database) {
  const author = seedSession(db);
  const recipient = seedSession(db);
  db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES ('relay-org', ?, 'Relay', 1)", [
    org,
  ]);
  db.run(
    "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES " +
      "('ada', 'relay-org', 'human', ?, 'ada', 'Ada', 'member', 1), " +
      "('ben', 'relay-org', 'human', ?, 'ben', 'Ben', 'member', 1)",
    [author.userId, recipient.userId],
  );
  const first = seedDevice(db, recipient.userId, recipient.sessionId, recipient.token);
  const id = Bun.randomUUIDv7();
  const now = Date.now();
  db.run(
    "INSERT INTO sessions (id, user_id, token_hash, method, created_at, last_seen_at, expires_at) " +
      "VALUES (?, ?, 'temporary-fixture-hash', 'passkey', ?, ?, ?)",
    [id, recipient.userId, now, now, now + 60_000],
  );
  return {
    author,
    first,
    second: seedDevice(db, recipient.userId, id, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"),
  };
}

function listenRelay(reply: (request: Request) => number | Promise<number> = () => 201) {
  const packets: { body: string; headers: Headers }[] = [];
  const listener = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      expect(request.method).toBe("POST");
      expect(new URL(request.url).pathname).toBe("/relay");
      packets.push({ body: await request.text(), headers: request.headers });
      return new Response(null, { status: await reply(request) });
    },
  });
  return {
    url: `http://127.0.0.1:${listener.port}/relay`,
    packets,
    [Symbol.asyncDispose]: () => listener.stop(true),
  };
}

async function register(server: Booted, device: Device, relayUrl: string, pushToken: string) {
  const response = await api(server).call("POST", `/api/notify/push/mobile?org=${org}`, {
    headers: { authorization: `Bearer ${device.bearer}`, origin: null },
    body: { relayUrl, platform: "ios", appId: "dev.harness.fixture", pushToken, relaySecret },
  });
  expect(response.status).toBe(201);
  return ((await response.json()) as { id: string }).id;
}

async function direct(author: Api, message: string) {
  const channel = await author.json<{ id: string }>("POST", `/api/orgs/${org}/dms`, {
    body: { memberId: "ben" },
  });
  const result = await author.json<{ id: string }>("POST", `/api/channels/${channel.id}/messages`, {
    body: { body: message },
  });
  return { channel: channel.id, tag: `message:${result.id}` };
}

async function fixture(seedExtra?: (db: Database) => void) {
  const sessions = {} as { author: SeededSession; first: Device; second: Device };
  const server = await boot({
    seed(db) {
      Object.assign(sessions, seedWorld(db));
      seedExtra?.(db);
    },
  });
  return { server, sessions, author: api(server, sessions.author) };
}

test("C2-notify-mobile-relay [phase:2][slice:notify] sends a signed v1 envelope to a fixture relay", async () => {
  await using relay = listenRelay();
  const { server, sessions, author } = await fixture();
  try {
    const pushToken = "first-synthetic-device-token";
    const target = await register(server, sessions.first, relay.url, pushToken);
    const started = Date.now();
    const message = await direct(author, sensitiveText);
    const packet = await until(() => relay.packets[0], "mobile relay delivery", 4500);
    expect(packet.headers.get("content-type")).toContain("application/json");
    expect(packet.headers.get("user-agent")).toBe("harness-push-relay");
    expect(packet.headers.get("x-harness-push-signature")).toEqual(
      `sha256=${createHmac("sha256", relaySecret).update(packet.body).digest("hex")}`,
    );
    expect(packet.body).not.toContain(sensitiveText);
    const body = JSON.parse(packet.body) as { ts: number; [field: string]: unknown };
    expect(body).toEqual({
      version: 1,
      platform: "ios",
      appId: "dev.harness.fixture",
      pushToken,
      kind: "dm",
      urgency: "active",
      tag: message.tag,
      deepLink: `harness://chat/${org}/${message.channel}`,
      instanceOrigin: server.origin,
      ts: expect.any(Number),
    });
    expect(body.ts).toBeGreaterThanOrEqual(started);
    expect(body.ts).toBeLessThanOrEqual(Date.now());
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const receipt = db.query("SELECT target_id, status, attempts FROM notify_log WHERE tag = ?");
    expect(await until(() => receipt.get(message.tag), "native relay receipt", 4500)).toEqual({
      target_id: target,
      status: "sent",
      attempts: 1,
    });
  } finally {
    await server.stop();
  }
});

test("C2-notify-mobile-relay [phase:2][slice:notify] stops delivering after the registering device is revoked", async () => {
  await using relay = listenRelay();
  const { server, sessions, author } = await fixture();
  try {
    const revokedToken = "revoked-synthetic-device-token";
    const currentToken = "current-synthetic-device-token";
    const revoked = await register(server, sessions.first, relay.url, revokedToken);
    const current = await register(server, sessions.second, relay.url, currentToken);
    const result = await api(server).call(
      "DELETE",
      `/api/auth/mobile/devices/${sessions.first.id}`,
      {
        headers: { authorization: `Bearer ${sessions.first.bearer}`, origin: null },
      },
    );
    expect(result.status).toBe(200);
    const message = await direct(author, "native binding fixture");
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const receipt = db.query(
      "SELECT target_id, status FROM notify_log WHERE tag = ? AND target_id = ?",
    );
    expect(
      await until(() => receipt.get(message.tag, current), "current device receipt", 4500),
    ).toEqual({
      target_id: current,
      status: "sent",
    });
    expect(relay.packets.map(({ body }) => JSON.parse(body).pushToken)).toEqual([currentToken]);
    expect(receipt.get(message.tag, revoked)).not.toEqual({ target_id: revoked, status: "sent" });
    expect(db.query("SELECT id FROM notify_targets WHERE id = ?").get(revoked)).toEqual({
      id: revoked,
    });
  } finally {
    await server.stop();
  }
});

test("C2-notify-mobile-relay [phase:2][slice:notify] rebinds a legacy registration before sending", async () => {
  await using relay = listenRelay(() => 410);
  const pushToken = "legacy-synthetic-device-token";
  const { server, sessions, author } = await fixture((db) => {
    db.run("INSERT INTO notify_targets VALUES ('legacy-push', 'ben', 'push', ?, 1)", [
      JSON.stringify({
        kind: "mobile_relay",
        platform: "ios",
        appId: "dev.harness.fixture",
        relayUrl: relay.url,
        pushToken,
      }),
    ]);
  });
  try {
    const target = await register(server, sessions.first, relay.url, pushToken);
    expect(target).toBe("legacy-push");
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const persisted = db.query<{ value: string }, [string]>(
      "SELECT value FROM notify_targets WHERE id = ?",
    );
    const value = JSON.parse(persisted.get(target)?.value ?? "{}") as {
      sessionId: string;
      secretName: string;
    };
    expect(value.sessionId).toBeTruthy();
    const secrets = Bun.file(join(server.home, "secrets.json"));
    expect((await secrets.json())[value.secretName]).toBe(relaySecret);
    const message = await direct(author, "gone receiver fixture");
    const receipt = db.query(
      "SELECT target_id, status, reason, attempts FROM notify_log WHERE tag = ?",
    );
    expect(await until(() => receipt.get(message.tag), "gone target receipt", 4500)).toEqual({
      target_id: target,
      status: "failed",
      reason: "push relay answered 410",
      attempts: 1,
    });
    expect(relay.packets).toHaveLength(1);
    expect(persisted.get(target)).toBeNull();
    expect((await secrets.json())[value.secretName]).toBeUndefined();
  } finally {
    await server.stop();
  }
});
