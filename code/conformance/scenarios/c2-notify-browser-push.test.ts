import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import {
  createDecipheriv,
  createECDH,
  createPublicKey,
  hkdfSync,
  randomBytes,
  verify,
} from "node:crypto";
import { join } from "node:path";
import type { Socket } from "bun";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const org = "push-wire";
const host = "127.0.0.1";
const syntheticToken = "ghp_abcdefghijklmnopqrstuvwxyz0123456789";
const audienceLifetime = 12 * 60 * 60 - 60;
const subscribePath = `/api/notify/push/subscribe?org=${org}`;
const targetsPath = `/api/notify/targets?org=${org}`;

interface Packet {
  at: number;
  headers: Headers;
  method: string;
  url: string;
  body: Buffer;
}

function listenPush(
  reply: (count: number) => number | Promise<number> = (count) => (count === 1 ? 201 : 410),
) {
  const packets: Packet[] = [];
  const listener = Bun.serve({
    hostname: host,
    port: 0,
    async fetch(request) {
      const body = Buffer.from(await request.arrayBuffer());
      packets.push({
        at: Math.floor(Date.now() / 1000),
        method: request.method,
        headers: request.headers,
        url: request.url,
        body,
      });
      return new Response(null, { status: await reply(packets.length) });
    },
  });
  const origin = `http://${host}:${listener.port}`;
  return {
    endpoint: `${origin}/push/browser%2Freceiver?channel=fixture%2Btest`,
    origin,
    packets,
    [Symbol.asyncDispose]: () => listener.stop(true),
  };
}

function browserReceiver(encoding: "base64" | "base64url" = "base64url") {
  const curve = createECDH("prime256v1");
  const receiverPoint = curve.generateKeys();
  const auth = randomBytes(16);
  if (encoding === "base64") auth.set([0xfb, 0xff, 0xff]);
  return {
    keys: { p256dh: receiverPoint.toString(encoding), auth: auth.toString(encoding) },
    decrypt(body: Buffer) {
      expect(body.length).toBeLessThanOrEqual(4096);
      expect(body.readUInt32BE(16)).toBe(4096);
      expect(body[20]).toBe(65);
      const senderPoint = body.subarray(21, 86);
      expect(senderPoint[0]).toBe(4);
      const secret = curve.computeSecret(senderPoint);
      const context = Buffer.concat([Buffer.from("WebPush: info\x00"), receiverPoint, senderPoint]);
      const ikm = Buffer.from(hkdfSync("sha256", secret, auth, context, 32));
      const salt = body.subarray(0, 16);
      const key = Buffer.from(hkdfSync("sha256", ikm, salt, "Content-Encoding: aes128gcm\x00", 16));
      const nonce = Buffer.from(hkdfSync("sha256", ikm, salt, "Content-Encoding: nonce\x00", 12));
      const decipher = createDecipheriv("aes-128-gcm", key, nonce);
      decipher.setAuthTag(body.subarray(-16));
      const clear = Buffer.concat([decipher.update(body.subarray(86, -16)), decipher.final()]);
      expect(clear.at(-1)).toBe(2);
      return JSON.parse(clear.subarray(0, -1).toString("utf8")) as unknown;
    },
  };
}

interface Claims {
  aud: string;
  exp: number;
  sub: string;
}

function expectVapid(packet: Packet, audience: string, advertisedKey: string) {
  const pattern = /^vapid t=([\w-]+)\.([\w-]+)\.([\w-]+), k=([\w-]+)$/;
  const [, header, claims, signature, publicPoint] =
    pattern.exec(packet.headers.get("authorization") ?? "") ?? [];
  if (!(header && claims && signature && publicPoint))
    throw new Error("Missing VAPID authorization");
  expect(publicPoint).toBe(advertisedKey);
  const raw = Buffer.from(publicPoint, "base64url");
  expect(raw).toHaveLength(65);
  expect(raw[0]).toBe(4);
  const key = createPublicKey({
    format: "jwk",
    key: {
      kty: "EC",
      crv: "P-256",
      x: raw.subarray(1, 33).toString("base64url"),
      y: raw.subarray(33).toString("base64url"),
    },
  });
  const sig = Buffer.from(signature, "base64url");
  expect(sig).toHaveLength(64);
  expect(
    verify("sha256", Buffer.from(`${header}.${claims}`), { key, dsaEncoding: "ieee-p1363" }, sig),
  ).toBe(true);
  expect(JSON.parse(Buffer.from(header, "base64url").toString())).toEqual({
    typ: "JWT",
    alg: "ES256",
  });
  const decodedClaims = JSON.parse(Buffer.from(claims, "base64url").toString()) as Claims;
  const { exp } = decodedClaims;
  expect(decodedClaims).toEqual({
    aud: audience,
    exp,
    sub: "mailto:push@localhost",
  });
  expect(Number.isInteger(exp)).toBe(true);
  expect(exp).toBeGreaterThanOrEqual(packet.at + audienceLifetime - 15);
  expect(exp).toBeLessThanOrEqual(packet.at + audienceLifetime);
}

type Recipient = "ada" | "ben";
type Sessions = Record<Recipient, SeededSession>;

function seedActors(db: Database, sessions: Sessions) {
  db.run("INSERT INTO orgs (id, slug, name, created_at) VALUES ('push-org', ?, 'Push', 1)", [org]);
  for (const [member, name] of [
    ["ada", "Ada"],
    ["ben", "Ben"],
  ] as const) {
    const session = seedSession(db, { admin: member === "ada", stepUp: member === "ada" });
    sessions[member] = session;
    db.run(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, 'push-org', 'human', ?, ?, ?, 'member', 1)",
      [member, session.userId, member, name],
    );
  }
}

async function register(
  client: Api,
  endpoint: string,
  keys: ReturnType<typeof browserReceiver>["keys"],
) {
  const response = await client.call("POST", subscribePath, { body: { endpoint, keys } });
  expect(response.status).toBe(201);
  return (await response.json()) as { id: string };
}

interface Outcome {
  status: "sent" | "failed";
  reason: string | null;
}

async function expectReceipt(
  db: Database,
  id: string,
  target: string,
  kind: "dm" | "mention",
  outcome: Outcome,
) {
  const tag = `message:${id}`;
  const query = db.query(
    "SELECT target_id, member_id, channel, kind, tag, status, reason, attempts FROM notify_log WHERE tag = ?",
  );
  const rows = await until(() => {
    const rows = query.all(tag);
    return rows.length > 0 ? rows : undefined;
  }, `push receipt for ${tag}`);
  expect(rows).toEqual([
    { target_id: target, member_id: "ben", channel: "push", kind, tag, attempts: 1, ...outcome },
  ]);
}

function expectPacket(
  packet: Packet | undefined,
  relay: ReturnType<typeof listenPush>,
  vapidKey: string,
  receiver: ReturnType<typeof browserReceiver>,
  expected: { title: string; body: string; url: string; tag: string },
) {
  if (!packet) throw new Error("Loopback relay received no browser push");
  expect(packet.method).toBe("POST");
  expect(packet.url).toBe(relay.endpoint);
  expect(packet.headers.get("content-encoding")).toBe("aes128gcm");
  expect(packet.headers.get("content-type")).toBe("application/octet-stream");
  expect(packet.headers.get("ttl")).toBe("86400");
  expect(packet.headers.get("urgency")).toBe("normal");
  expectVapid(packet, relay.origin, vapidKey);
  expect(receiver.decrypt(packet.body)).toEqual(expected);
}

interface Delivery {
  target: string;
  serverOrigin: string;
  db: Database;
  author: Api;
  relay: ReturnType<typeof listenPush>;
  vapidKey: string;
  receiver: ReturnType<typeof browserReceiver>;
}

async function postDirect(author: Api, body: string) {
  const thread = await author.json<{ id: string }>("POST", `/api/orgs/${org}/dms`, {
    body: { memberId: "ben" },
  });
  const message = await author.json<{ id: string }>("POST", `/api/channels/${thread.id}/messages`, {
    body: { body },
  });
  return { message, thread };
}

async function checkDirect(delivery: Delivery) {
  const { author, db, target, relay, receiver, vapidKey, serverOrigin } = delivery;
  const { message, thread } = await postDirect(author, `Direct ping ${syntheticToken}`);
  await expectReceipt(db, message.id, target, "dm", { status: "sent", reason: null });
  expectPacket(relay.packets[0], relay, vapidKey, receiver, {
    title: "Message from Ada",
    body: "Direct ping [REDACTED:github-token]",
    url: `${serverOrigin}/#/o/${org}/chat/${thread.id}`,
    tag: `message:${message.id}`,
  });
}

async function checkGoneMention(delivery: Delivery) {
  const { author, db, target, relay, receiver, vapidKey, serverOrigin } = delivery;
  const thread = await author.json<{ id: string }>("POST", `/api/orgs/${org}/groups`, {
    body: { name: "Planning", memberIds: ["ben"] },
  });
  const message = await author.json<{ id: string; mentions: string[] }>(
    "POST",
    `/api/channels/${thread.id}/messages`,
    { body: { body: `Planning @ben ${syntheticToken}` } },
  );
  expect(message.mentions).toEqual(["ben"]);
  await expectReceipt(db, message.id, target, "mention", {
    status: "failed",
    reason: "push service answered 410",
  });
  expectPacket(relay.packets[1], relay, vapidKey, receiver, {
    title: "Ada mentioned you in Planning",
    body: "Planning @ben [REDACTED:github-token]",
    url: `${serverOrigin}/#/o/${org}/chat/${thread.id}`,
    tag: `message:${message.id}`,
  });
}

test("C2-notify-browser-push [phase:2] [slice:notify] sends authenticated redacted chat packets and retires a gone target", async () => {
  await using relay = listenPush();
  const sessions = {} as Sessions;
  const server = await boot({ seed: (db) => seedActors(db, sessions) });
  try {
    const author = api(server, sessions.ada);
    const recipient = api(server, sessions.ben);
    const receiver = browserReceiver("base64");
    expect(receiver.keys.p256dh).toEndWith("=");
    expect(receiver.keys.auth).toMatch(/^\+\/.*==$/);
    const { key: vapidKey } = await recipient.json<{ key: string }>("GET", "/api/notify/push/key");
    const { id: target } = await register(recipient, relay.endpoint, receiver.keys);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const delivery = { target, serverOrigin: server.origin, db, author, relay, vapidKey, receiver };
    expect(await recipient.json("GET", targetsPath)).toMatchObject([
      { id: target, channel: "push" },
    ]);
    await checkDirect(delivery);
    expect(await recipient.json("GET", targetsPath)).toMatchObject([
      { id: target, channel: "push" },
    ]);
    const stored = db
      .query<{ value: string }, [string]>("SELECT value FROM notify_targets WHERE id = ?")
      .get(target);
    expect(JSON.parse(stored?.value ?? "{}")).toEqual({
      endpoint: relay.endpoint,
      ...receiver.keys,
    });
    await checkGoneMention(delivery);
    expect(await recipient.json("GET", targetsPath)).toEqual([]);
    expect(relay.packets).toHaveLength(2);
  } finally {
    await server.stop();
  }
}, 60_000);

const senderEmail = "harness@example.test";
const recipientEmail = "ben@example.test";
const concurrentBody = "Email can finish before browser push returns";

interface SmtpExchange {
  buffer: string;
  body?: string[];
}

function acceptSmtp(socket: Socket<SmtpExchange>, line: string, mails: string[]) {
  const data = socket.data;
  if (data.body) {
    if (line === ".") {
      mails.push(data.body.join("\r\n"));
      delete data.body;
      socket.write("250 queued\r\n");
    } else data.body.push(line);
  } else if (line === "EHLO harness.local") {
    socket.write("250 loopback.test\r\n");
  } else if (line === `MAIL FROM:<${senderEmail}>` || line === `RCPT TO:<${recipientEmail}>`) {
    socket.write("250 accepted\r\n");
  } else if (line === "DATA") {
    data.body = [];
    socket.write("354 end with a dot\r\n");
  } else if (line === "QUIT") socket.end("221 bye\r\n");
  else socket.write("500 unknown command\r\n");
}

function listenSmtp(pushesWaiting: Promise<void>) {
  const mails: string[] = [];
  const listener = Bun.listen<SmtpExchange>({
    hostname: host,
    port: 0,
    socket: {
      open(socket) {
        socket.data = { buffer: "" };
        void pushesWaiting.then(() => socket.write("220 loopback.test ESMTP\r\n"));
      },
      data(socket, chunk) {
        const lines = (socket.data.buffer + chunk.toString()).split("\r\n");
        socket.data.buffer = lines.pop() ?? "";
        for (const line of lines) acceptSmtp(socket, line, mails);
      },
    },
  });
  return { port: listener.port, mails, [Symbol.dispose]: () => listener.stop(true) };
}

async function configureMail(smtpPort: number, author: Api, recipient: Api) {
  expect(
    await author.json("PUT", "/api/notify/email/config", {
      body: { host, security: "none", port: smtpPort, from: senderEmail },
    }),
  ).toEqual({ ok: true });
  const { id } = await recipient.json<{ id: string }>("POST", targetsPath, {
    body: { channel: "email", value: { address: recipientEmail } },
  });
  await recipient.json("PUT", `/api/notify/prefs?org=${org}`, {
    body: { channel: "email", kind: "dm", enabled: true },
  });
  return id;
}

function readReceipts(db: Database, messageId: string) {
  const query = db.query(
    "SELECT target_id, channel, status, attempts FROM notify_log WHERE tag = ? ORDER BY target_id",
  );
  return () => query.all(`message:${messageId}`);
}

test("C2-notify-browser-push [phase:2] [slice:notify] delivers email while two browser push responses are held", async () => {
  const gate = Promise.withResolvers<number>();
  const pushesWaiting = Promise.withResolvers<void>();
  await using relay = listenPush((count) => {
    if (count === 2) pushesWaiting.resolve();
    return gate.promise;
  });
  using smtp = listenSmtp(pushesWaiting.promise);
  const sessions = {} as Sessions;
  const server = await boot({ seed: (db) => seedActors(db, sessions) });
  try {
    const author = api(server, sessions.ada);
    const recipient = api(server, sessions.ben);
    const endpoints = [`${relay.origin}/push/first`, `${relay.origin}/push/second`];
    const pushIds = [];
    for (const endpoint of endpoints) {
      pushIds.push((await register(recipient, endpoint, browserReceiver().keys)).id);
    }
    const emailId = await configureMail(smtp.port, author, recipient);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const deadline = Date.now() + 8_000;
    const { message } = await postDirect(author, concurrentBody);
    const receipts = readReceipts(db, message.id);
    const delivered = await until(
      () => {
        const rows = receipts();
        return relay.packets.length === 2 && rows.length > 0 ? rows : undefined;
      },
      "email receipt while both push responses are held",
      Math.max(0, deadline - Date.now()),
    );

    expect(Date.now()).toBeLessThan(deadline);
    expect(relay.packets.map(({ url }) => url).sort()).toEqual(endpoints);
    expect(smtp.mails).toEqual([expect.stringContaining(concurrentBody)]);
    expect(delivered).toEqual([
      { target_id: emailId, channel: "email", status: "sent", attempts: 1 },
    ]);

    gate.resolve(201);
    const allReceipts = await until(() => {
      const rows = receipts();
      return rows.length === 3 ? rows : undefined;
    }, "one receipt for each registered delivery");
    expect(allReceipts).toEqual(
      expect.arrayContaining(
        pushIds.map((target_id) => ({
          target_id,
          channel: "push",
          status: "sent",
          attempts: 1,
        })),
      ),
    );
  } finally {
    pushesWaiting.resolve();
    gate.resolve(201);
    await server.stop();
  }
}, 60_000);
