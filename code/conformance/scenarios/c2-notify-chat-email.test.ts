import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import type { Socket } from "bun";
import type { ChannelView, MessageView } from "../../src/shared/chat";
import type { PrefView } from "../../src/shared/notify";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const org = "dispatch";
const from = "harness@example.test";
const host = "127.0.0.1";
const user = "fixture-chat-mailer";
const password = "synthetic-chat-smtp-password";
const auth = Buffer.from(`\0${user}\0${password}`).toString("base64");
const chatSecret = "ghp_abcdefghijklmnopqrstuvwxyz0123456789";
const relaySecret = "synthetic-relay-bearer";
const localToken = crypto.randomUUID();
const actors = ["ada", "dm", "mentioned", "muted", "outside"] as const;
type Actor = (typeof actors)[number];

const address = (actor: Actor) => `${actor}@example.test`;

type DataReply = string | ((socket: Socket<Exchange>) => void);

interface Exchange {
  buffer: string;
  commands: string[];
  data: string[];
  receivingData: boolean;
  reply: DataReply;
}

function acceptLine(socket: Socket<Exchange>, line: string) {
  const exchange = socket.data;
  if (exchange.receivingData) {
    if (line === ".") {
      exchange.receivingData = false;
      if (typeof exchange.reply === "string") socket.write(`${exchange.reply}\r\n`);
      else exchange.reply(socket);
    } else {
      exchange.data.push(line);
    }
    return;
  }
  exchange.commands.push(line);
  if (line === "EHLO harness.local") socket.write("250-fixture.test\r\n250 AUTH PLAIN\r\n");
  else if (line === `AUTH PLAIN ${auth}`) socket.write("235 authenticated\r\n");
  else if (/^(MAIL FROM|RCPT TO):</.test(line)) socket.write("250 accepted\r\n");
  else if (line === "DATA") {
    exchange.receivingData = true;
    socket.write("354 end with a dot\r\n");
  } else if (line === "QUIT") socket.end("221 bye\r\n");
  else socket.write("500 unexpected command\r\n");
}

const rejected = `rejected ${password} ${auth} Bearer ${relaySecret}`;
const deliveryReplies = [
  `451 ${rejected}`,
  "250 queued",
  "250 queued",
  `550 ${rejected}`,
  "250 queued",
];

function listenSmtp(replies: DataReply[] = deliveryReplies) {
  const exchanges: Exchange[] = [];
  const listener = Bun.listen<Exchange>({
    hostname: host,
    port: 0,
    socket: {
      open(socket) {
        socket.data = {
          buffer: "",
          commands: [],
          data: [],
          receivingData: false,
          reply: replies[exchanges.length] ?? "550 unexpected delivery",
        };
        exchanges.push(socket.data);
        socket.write("220 fixture.test ESMTP\r\n");
      },
      data(socket, chunk) {
        const exchange = socket.data;
        const lines = (exchange.buffer + chunk.toString()).split("\r\n");
        exchange.buffer = lines.pop() ?? "";
        for (const line of lines) acceptLine(socket, line);
      },
    },
  });
  return { port: listener.port, exchanges, [Symbol.dispose]: () => listener.stop(true) };
}

async function configureSmtp(author: Api, port: number) {
  const config = await author.call("PUT", "/api/notify/email/config", {
    body: { host, security: "none", port, from, user, password },
  });
  expect(config.status).toBe(200);
  expect(await config.json()).toEqual({ ok: true });
}

function setEmailPref(client: Api, kind: "dm" | "mention", enabled: boolean) {
  return client.json<PrefView[]>("PUT", `/api/notify/prefs?org=${org}`, {
    body: { channel: "email", kind, enabled },
  });
}

async function registerEmail(server: Booted, session: SeededSession, actor: Actor) {
  const client = api(server, session);
  const target = await client.json<{ id: string }>("POST", `/api/notify/targets?org=${org}`, {
    body: { channel: "email", value: { address: address(actor) } },
  });
  if (actor !== "muted") {
    for (const kind of ["dm", "mention"] as const) {
      await setEmailPref(client, kind, true);
    }
  }
  return target.id;
}

async function postMessage(author: Api, channelId: string, body: string) {
  const response = await author.call("POST", `/api/channels/${channelId}/messages`, {
    body: { body },
  });
  expect(response.status).toBe(201);
  return (await response.json()) as MessageView;
}

interface Receipt {
  target_id: string;
  member_id: string;
  channel: string;
  kind: string;
  tag: string;
  status: string;
  reason: string | null;
  attempts: number;
}

async function expectReceipt(
  db: Database,
  messageId: string,
  expected: Omit<Receipt, "channel" | "tag">,
) {
  const tag = `message:${messageId}`;
  const load = () =>
    db
      .query<Receipt, [string]>(
        "SELECT target_id, member_id, channel, kind, tag, status, reason, attempts FROM notify_log WHERE tag = ?",
      )
      .all(tag);
  const rows = await until(() => {
    const rows = load();
    return rows.length > 0 ? rows : undefined;
  }, `email outcome for ${tag}`);
  expect(rows).toEqual([{ ...expected, channel: "email", tag }]);
}

function expectMail(
  exchange: Exchange | undefined,
  actor: Actor,
  subject: string,
  body: string,
  link: string,
) {
  if (!exchange) throw new Error("SMTP peer received no connection");
  expect(exchange.commands.filter((line) => line !== "QUIT")).toEqual([
    "EHLO harness.local",
    `AUTH PLAIN ${auth}`,
    `MAIL FROM:<${from}>`,
    `RCPT TO:<${address(actor)}>`,
    "DATA",
  ]);
  const bodyStart = exchange.data.indexOf("");
  expect(bodyStart).toBeGreaterThan(0);
  expect(exchange.data.slice(0, bodyStart)).toEqual(
    expect.arrayContaining([
      `From: ${from}`,
      `To: ${address(actor)}`,
      `Subject: [harness] ${subject}`,
    ]),
  );
  expect(exchange.data.slice(bodyStart + 1)).toEqual([body, "", link]);
}

function chatLink(server: Booted, channel: ChannelView) {
  return `${server.origin}/#/o/${org}/chat/${channel.id}`;
}

async function checkDirect(
  server: Booted,
  author: Api,
  exchanges: Exchange[],
  db: Database,
  target: string,
) {
  const dm = await author.json<ChannelView>("POST", `/api/orgs/${org}/dms`, {
    body: { memberId: "dm" },
  });
  const direct = await postMessage(author, dm.id, `Ping @dm @ada ${chatSecret}`);
  expect(direct.mentions.sort()).toEqual(["ada", "dm"]);
  await expectReceipt(db, direct.id, {
    target_id: target,
    member_id: "dm",
    kind: "dm",
    status: "sent",
    reason: null,
    attempts: 2,
  });
  expect(exchanges).toHaveLength(2);
  for (const exchange of exchanges) {
    expectMail(
      exchange,
      "dm",
      "Message from Ada",
      "Ping @dm @ada [REDACTED:github-token]",
      chatLink(server, dm),
    );
  }
}

async function checkMentions(
  server: Booted,
  author: Api,
  exchanges: Exchange[],
  db: Database,
  target: string,
) {
  const group = await author.json<ChannelView>("POST", `/api/orgs/${org}/groups`, {
    body: { name: "Planning", memberIds: ["mentioned", "muted"] },
  });
  const link = chatLink(server, group);
  const body = "Ping @mentioned @muted @outside @ada";
  const mention = await postMessage(author, group.id, body);
  expect(mention.mentions.sort()).toEqual(["ada", "mentioned", "muted"]);
  const expectedMention = {
    target_id: target,
    member_id: "mentioned",
    kind: "mention",
    attempts: 1,
  };
  const subject = "Ada mentioned you in Planning";
  await expectReceipt(db, mention.id, { ...expectedMention, status: "sent", reason: null });
  expectMail(exchanges[2], "mentioned", subject, body, link);

  const permanent = await postMessage(author, group.id, "Rejected @mentioned");
  await expectReceipt(db, permanent.id, {
    ...expectedMention,
    status: "failed",
    reason:
      process.env.HARNESS_TARGET === "zig"
        ? "server said 550"
        : "server said 550 rejected *** *** [REDACTED:bearer]",
  });
  expectMail(exchanges[3], "mentioned", subject, "Rejected @mentioned", link);
  await checkLocalMcp(server, author, group, db, expectedMention);
  expectMail(exchanges[4], "mentioned", subject, "MCP ping @mentioned @muted @outside @ada", link);
}

async function checkLocalMcp(
  server: Booted,
  author: Api,
  group: ChannelView,
  db: Database,
  receipt: Pick<Receipt, "target_id" | "member_id" | "kind" | "attempts">,
) {
  const quiet = await postMessage(author, group.id, "No mention yet");
  const edited = await author.json<MessageView>(
    "PATCH",
    `/api/channels/${group.id}/messages/${quiet.id}`,
    { body: { body: "Edit adds @mentioned" } },
  );
  expect(edited.mentions).toEqual(["mentioned"]);

  const response = await fetch(`${server.base}/mcp/local`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${localToken}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: {
        name: "chat_post",
        arguments: { channel: group.id, body: "MCP ping @mentioned @muted @outside @ada" },
      },
    }),
  });
  const result = await response.json();
  expect(response.status).toBe(200);
  expect(result.result).toEqual({ content: [{ type: "text", text: expect.any(String) }] });
  const { id } = JSON.parse(result.result.content[0].text) as { id: string };
  await expectReceipt(db, id, { ...receipt, status: "sent", reason: null });
  expect(db.query("SELECT tag FROM notify_log WHERE tag = ?").all(`message:${quiet.id}`)).toEqual(
    [],
  );
}

function seedActors(db: Database, sessions: Record<Actor, SeededSession>) {
  db.run(
    "INSERT INTO orgs (id, slug, name, created_at) VALUES ('dispatch-org', ?, 'Dispatch', 1)",
    [org],
  );
  for (const actor of actors) {
    const session = seedSession(db, { admin: actor === "ada", stepUp: actor === "ada" });
    sessions[actor] = session;
    db.run(
      "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES (?, 'dispatch-org', 'human', ?, ?, ?, 'member', 1)",
      [actor, session.userId, actor, actor === "ada" ? "Ada" : actor],
    );
  }
  db.run(
    "INSERT INTO oauth_clients (id, name, redirect_uris, created_at) VALUES ('notify-local', 'Claude Desktop (local)', '[]', 1)",
  );
  db.run(
    `INSERT INTO oauth_tokens (hash, kind, client_id, member_id, org_id, scopes, expires_at, created_at, family)
     VALUES (?, 'access', 'notify-local', 'ada', 'dispatch-org', 'chat', ?, 1, 'notify-local')`,
    [new Bun.CryptoHasher("sha256").update(localToken).digest("hex"), Date.now() + 3_600_000],
  );
}

test("C2-notify-chat-email [phase:2] [slice:notify] sends scoped chat email and records delivery outcomes", async () => {
  using smtp = listenSmtp();
  const sessions = {} as Record<Actor, SeededSession>;
  const server = await boot({ seed: (db) => seedActors(db, sessions) });
  try {
    const author = api(server, sessions.ada);
    await configureSmtp(author, smtp.port);

    for (const actor of ["ada", "muted", "outside"] as const) {
      await registerEmail(server, sessions[actor], actor);
    }
    const dmTarget = await registerEmail(server, sessions.dm, "dm");
    const mentionTarget = await registerEmail(server, sessions.mentioned, "mentioned");

    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    await checkDirect(server, author, smtp.exchanges, db, dmTarget);
    await checkMentions(server, author, smtp.exchanges, db, mentionTarget);
    expect(db.query("SELECT COUNT(*) AS count FROM notify_log").get()).toEqual({ count: 4 });
  } finally {
    await server.stop();
  }
  expect(smtp.exchanges).toHaveLength(5);
  for (const secret of [chatSecret, relaySecret, password, auth, localToken]) {
    expect(server.stdout()).not.toContain(secret);
    expect(server.stderr()).not.toContain(secret);
  }
}, 60_000);

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-notify-chat-email [phase:2] [slice:notify] rechecks email preferences before retrying",
  async () => {
    let firstAttempt: Socket<Exchange> | undefined;
    using smtp = listenSmtp([
      (socket) => {
        firstAttempt = socket;
      },
    ]);
    const sessions = {} as Record<Actor, SeededSession>;
    const server = await boot({ seed: (db) => seedActors(db, sessions) });
    try {
      const author = api(server, sessions.ada);
      await configureSmtp(author, smtp.port);
      const target = await registerEmail(server, sessions.dm, "dm");
      const dm = await author.json<ChannelView>("POST", `/api/orgs/${org}/dms`, {
        body: { memberId: "dm" },
      });

      const body = "Email preference changes during first delivery";
      const message = await postMessage(author, dm.id, body);
      const pending = await until(() => firstAttempt, "SMTP to receive the first complete DATA");
      expectMail(pending.data, "dm", "Message from Ada", body, chatLink(server, dm));
      expect(await setEmailPref(api(server, sessions.dm), "dm", false)).toContainEqual({
        channel: "email",
        kind: "dm",
        enabled: false,
      });
      pending.write("451 temporary failure\r\n");

      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      await expectReceipt(db, message.id, {
        target_id: target,
        member_id: "dm",
        kind: "dm",
        status: "failed",
        reason: "target unavailable",
        attempts: 2,
      });
    } finally {
      await server.stop();
    }
    expect(smtp.exchanges).toHaveLength(1);
  },
  60_000,
);
