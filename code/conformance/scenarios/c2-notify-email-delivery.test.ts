import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { networkInterfaces } from "node:os";
import { join } from "node:path";
import type { Socket } from "bun";
import { api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const testPath = "/api/notify/email/test";
const configPath = "/api/notify/email/config";
const requestPath = "/api/auth/email/request";
const verifyPath = "/api/auth/email/verify";
const host = "127.0.0.1";
const from = "harness@example.test";
const username = "fixture-mailer";
const password = "synthetic-delivery-password";
const config = { host, security: "none", from, user: username, password };
const auth = Buffer.from(`\0${username}\0${password}`).toString("base64");

interface Exchange {
  buffer: string;
  commands: string[];
  data: string[];
  receivingData: boolean;
  closed: boolean;
}

function acceptLine(socket: Socket<Exchange>, line: string, rejectMail: boolean) {
  const exchange = socket.data;
  if (exchange.receivingData) {
    if (line === ".") {
      exchange.receivingData = false;
      socket.write(rejectMail ? `550 rejected ${password} ${auth}\r\n` : "250 queued\r\n");
    } else {
      exchange.data.push(line);
    }
    return;
  }

  exchange.commands.push(line);
  if (line.startsWith("EHLO ")) socket.write("250-fixture.test\r\n250 AUTH PLAIN\r\n");
  else if (line === `AUTH PLAIN ${auth}`) socket.write("235 authenticated\r\n");
  else if (/^(MAIL FROM|RCPT TO):</.test(line)) socket.write("250 accepted\r\n");
  else if (line === "DATA") {
    exchange.receivingData = true;
    socket.write("354 end with a dot\r\n");
  } else if (line === "QUIT") socket.end("221 bye\r\n");
  else socket.write("500 unexpected command\r\n");
}

function listenSmtp(silent = false, hostname = host) {
  const exchanges: Exchange[] = [];
  let rejectMail = false;
  const listener = Bun.listen<Exchange>({
    hostname,
    port: 0,
    socket: {
      open(socket) {
        socket.data = { buffer: "", commands: [], data: [], receivingData: false, closed: false };
        exchanges.push(socket.data);
        if (!silent) socket.write("220 fixture.test ESMTP\r\n");
      },
      close(socket) {
        socket.data.closed = true;
      },
      data(socket, chunk) {
        const exchange = socket.data;
        exchange.buffer += chunk.toString();
        let end = exchange.buffer.indexOf("\r\n");
        while (end !== -1) {
          const line = exchange.buffer.slice(0, end);
          exchange.buffer = exchange.buffer.slice(end + 2);
          end = exchange.buffer.indexOf("\r\n");

          acceptLine(socket, line, rejectMail);
        }
      },
    },
  });
  const stop = () => listener.stop(true);
  return {
    port: listener.port,
    exchanges,
    rejectMail: () => {
      rejectMail = true;
    },
    stop,
    [Symbol.dispose]: stop,
  };
}

async function expectResponse(response: Response, status: number, body: unknown) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual(body);
}

async function expectSafeFailure(response: Response) {
  expect(response.status).toBe(502);
  const text = await response.text();
  expect(text).not.toContain(password);
  expect(text).not.toContain(auth);
  expect(JSON.parse(text)).toEqual({ error: expect.any(String) });
}

async function rejectUnauthorizedDelivery(
  server: Booted,
  admin: SeededSession,
  member: SeededSession,
  expired: SeededSession,
) {
  const client = api(server, admin);
  for (const session of [undefined, expired]) {
    await expectResponse(await api(server, session).call("POST", testPath), 401, {
      error: "unauthorized",
    });
  }
  await expectResponse(await api(server, member).call("POST", testPath), 403, {
    error: "forbidden",
  });
  for (const origin of [null, "https://outside.test"]) {
    await expectResponse(await client.call("POST", testPath, { headers: { origin } }), 403, {
      error: "forbidden origin",
    });
  }
}

function messageBody(exchange: Exchange | undefined, to: string, subject: string) {
  if (!exchange) throw new Error("SMTP peer received no connection");
  expect(exchange.commands.filter((line) => line !== "QUIT")).toEqual([
    "EHLO harness.local",
    `AUTH PLAIN ${auth}`,
    `MAIL FROM:<${from}>`,
    `RCPT TO:<${to}>`,
    "DATA",
  ]);
  const bodyStart = exchange.data.indexOf("");
  expect(bodyStart).toBeGreaterThan(0);
  expect(exchange.data.slice(0, bodyStart)).toEqual(
    expect.arrayContaining([`From: ${from}`, `To: ${to}`, `Subject: [harness] ${subject}`]),
  );
  return exchange.data.slice(bodyStart + 1);
}

function expectDelivery(exchange: Exchange | undefined, admin: SeededSession) {
  expect(messageBody(exchange, `${admin.userId}@example.test`, "test email")).toEqual([
    "SMTP is set up. This message was sent from the harness settings.",
  ]);
}

test("C2-notify-email-delivery [phase:2] [slice:notify] sends a test email only to the requesting admin", async () => {
  using smtp = listenSmtp();
  let configuredBy!: SeededSession;
  let admin!: SeededSession;
  let member!: SeededSession;
  let expired!: SeededSession;
  const server = await boot({
    seed(db) {
      configuredBy = seedSession(db, { admin: true, stepUp: true });
      admin = seedSession(db, { admin: true });
      member = seedSession(db, { stepUp: true });
      expired = seedSession(db, { admin: true, expired: true });
    },
  });
  try {
    const client = api(server, admin);
    const send = () => client.call("POST", testPath);
    await expectResponse(await send(), 400, { error: "not configured" });

    await expectResponse(
      await api(server, configuredBy).call("PUT", configPath, {
        body: { ...config, port: smtp.port },
      }),
      200,
      { ok: true },
    );
    await rejectUnauthorizedDelivery(server, admin, member, expired);

    using db = new Database(join(server.home, "harness.db"));
    const security = db.query("UPDATE notify_settings SET value = ? WHERE key = 'email.security'");
    security.run("password_pending");
    await expectResponse(await send(), 400, { error: "not configured" });
    expect(smtp.exchanges).toHaveLength(0);
    security.run(config.security);

    await expectResponse(
      await client.call("POST", testPath, { body: { to: `${member.userId}@example.test` } }),
      200,
      { ok: true },
    );
    expect(smtp.exchanges).toHaveLength(1);
    expectDelivery(smtp.exchanges[0], admin);

    smtp.rejectMail();
    await expectSafeFailure(await send());
    expect(smtp.exchanges).toHaveLength(2);
    expectDelivery(smtp.exchanges[1], admin);

    smtp.stop();
    await expectSafeFailure(await send());
  } finally {
    await server.stop();
  }
});

test("C2-notify-email-delivery [phase:2] [slice:notify] refuses unsafe cleartext auth and closes a silent peer", async () => {
  using smtp = listenSmtp(true);
  let admin!: SeededSession;
  const server = await boot({
    seed(db) {
      admin = seedSession(db, { admin: true, stepUp: true });
    },
  });
  try {
    const client = api(server, admin);
    const configure = (host: string) =>
      client.call("PUT", configPath, {
        body: { ...config, host, port: smtp.port },
      });

    await expectResponse(await configure("127.0.0.2"), 200, { ok: true });
    await expectResponse(await client.call("POST", testPath), 502, {
      error: "refusing to send the password in clear text; use tls or starttls",
    });
    expect(smtp.exchanges).toHaveLength(0);

    await expectResponse(await configure(host), 200, { ok: true });
    await expectResponse(await client.call("POST", testPath), 502, {
      error: "timed out waiting for server",
    });
    expect(smtp.exchanges).toHaveLength(1);
    const exchange = smtp.exchanges[0];
    await until(() => exchange?.closed, "silent SMTP peer disconnect");
    expect(exchange?.commands).toEqual([]);
  } finally {
    await server.stop();
  }
}, 60_000);

async function deliveredCode(exchanges: Exchange[], index: number, email: string) {
  const exchange = await until(() => {
    const candidate = exchanges[index];
    return candidate?.closed ? candidate : undefined;
  }, "sign-in SMTP exchange to close");
  const body = messageBody(exchange, email, "your sign-in code");
  expect(body).toHaveLength(1);
  const code = /^Your harness sign-in code is (\d{6})\.$/.exec(body.join("\n"))?.[1];
  if (!code) throw new Error("SMTP message did not contain a six-digit sign-in code");
  return code;
}

function expectPrivateLogs(server: Booted, secrets: string[]) {
  for (const log of [server.stdout(), server.stderr()]) {
    expect(log).not.toContain(password);
    expect(log).not.toContain(auth);
    for (const secret of secrets) expect(log).not.toContain(secret);
  }
}

test("C2-notify-email-delivery [phase:2] [slice:notify] delivers a one-time production sign-in code over SMTP", async () => {
  using smtp = listenSmtp();
  let admin!: SeededSession;
  let user!: SeededSession;
  const server = await boot({
    env: { NODE_ENV: "production" },
    seed(db) {
      admin = seedSession(db, { admin: true, stepUp: true });
      user = seedSession(db);
    },
  });
  const email = `${user.userId}@example.test`;
  let delivered: string;
  let rejected: string;
  try {
    await expectResponse(
      await api(server, admin).call("PUT", configPath, {
        body: { ...config, host: "localhost", port: smtp.port },
      }),
      200,
      { ok: true },
    );
    const client = api(server);
    const request = (email: string) => client.call("POST", requestPath, { body: { email } });
    const unknown = await request("unknown@example.test");
    const known = await request(` ${email.toUpperCase()} `);
    for (const response of [unknown, known]) {
      await expectResponse(response, 200, { ok: true });
      expect(response.headers.has("set-cookie")).toBe(false);
    }
    expect(known.headers.get("content-type")).toBe(unknown.headers.get("content-type"));

    delivered = await deliveredCode(smtp.exchanges, 0, email);
    expect(smtp.exchanges).toHaveLength(1);
    const verify = () => client.call("POST", verifyPath, { body: { email, code: delivered } });
    const verified = await verify();
    expect(verified.status).toBe(200);
    const cookie = verified.headers.get("set-cookie")?.split(";")[0];
    expect(cookie).toMatch(/^harness_session=[\w-]+$/);
    const me = await client.json("GET", "/api/auth/me", { headers: { cookie: cookie ?? null } });
    expect(me).toMatchObject({
      user: { id: user.userId, email },
      session: { method: "email", stepUpFresh: false },
    });
    await expectResponse(await verify(), 401, { error: "unauthorized" });

    smtp.rejectMail();
    await expectResponse(await request(email), 200, { ok: true });
    rejected = await deliveredCode(smtp.exchanges, 1, email);
    await until(
      () => server.stderr().includes("email code delivery failed"),
      "SMTP failure logged",
    );
  } finally {
    await server.stop();
  }
  expect(smtp.exchanges).toHaveLength(2);
  expectPrivateLogs(server, [email, delivered, rejected]);
});

test("C2-notify-email-delivery [phase:2] [slice:notify] refuses off-loopback plaintext sign-in codes even without SMTP AUTH", async () => {
  const address = Object.values(networkInterfaces())
    .flat()
    .find((ip) => ip?.family === "IPv4" && !ip.internal)?.address;
  if (!address) throw new Error("this regression needs a nonloopback IPv4 interface");
  using smtp = listenSmtp(false, address);
  let admin!: SeededSession;
  let user!: SeededSession;
  const server = await boot({
    env: { NODE_ENV: "production" },
    seed(db) {
      admin = seedSession(db, { admin: true, stepUp: true });
      user = seedSession(db);
    },
  });
  const email = `${user.userId}@example.test`;
  try {
    const client = api(server, admin);
    await expectResponse(
      await client.call("PUT", configPath, {
        body: { host: address, port: smtp.port, security: "none", from },
      }),
      200,
      { ok: true },
    );
    await expectResponse(await client.call("POST", testPath), 200, { ok: true });
    expect(smtp.exchanges).toHaveLength(1);
    expect(smtp.exchanges[0]?.commands).toContain("DATA");

    await expectResponse(await api(server).call("POST", requestPath, { body: { email } }), 200, {
      ok: true,
    });
    await until(
      () => server.stderr().includes("email code delivery failed"),
      "unsafe SMTP configuration refused",
    );
  } finally {
    await server.stop();
  }
  expect(smtp.exchanges).toHaveLength(1);
  expectPrivateLogs(server, [email, "email code for"]);
});

test("C2-notify-email-delivery [phase:2] [slice:notify] keeps unconfigured production sign-in codes out of process logs", async () => {
  let user!: SeededSession;
  const server = await boot({
    env: { NODE_ENV: "production" },
    seed(db) {
      user = seedSession(db);
    },
  });
  const email = `${user.userId}@example.test`;
  const stdoutStart = server.stdout().length;
  const stderrStart = server.stderr().length;
  try {
    await expectResponse(await api(server).call("POST", requestPath, { body: { email } }), 200, {
      ok: true,
    });
    await until(
      () => server.stderr().includes("email code delivery failed"),
      "unconfigured SMTP failure logged",
    );
  } finally {
    await server.stop();
  }
  expectPrivateLogs(server, [email, "email code for"]);
  const requestLogs = `${server.stdout().slice(stdoutStart)}\n${server.stderr().slice(stderrStart)}`;
  expect(requestLogs).not.toMatch(/\b\d{6}\b/);
});
