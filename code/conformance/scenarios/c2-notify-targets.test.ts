import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const path = "/api/notify/targets";
const second = `${path}?org=second`;
const legacyWebhook = "fixture-legacy-webhook";
const mobileTarget = "fixture-mobile-target";
const mobileAlias = "push.01234567-89ab-cdef-0123-456789abcdef";
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;

async function fixture() {
  let ada!: SeededSession;
  let bob!: SeededSession;
  const server = await boot({
    seed(db) {
      ada = seedSession(db);
      bob = seedSession(db);
      db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('b', 'second', 'Second', 2), ('a', 'first', 'First', 2), ('c', 'foreign', 'Foreign', 1);
      `);
      db.run(
        `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
         VALUES ('ada-a', 'a', 'human', ?, 'ada', 'Ada', 'member', 2),
                ('ada-b', 'b', 'human', ?, 'ada', 'Ada', 'viewer', 2),
                ('bob-b', 'b', 'human', ?, 'bob', 'Bob', 'admin', 2),
                ('bob-c', 'c', 'human', ?, 'bob', 'Bob', 'admin', 1)`,
        [ada.userId, ada.userId, bob.userId, bob.userId],
      );
      db.query("INSERT INTO notify_targets VALUES (?, 'ada-a', 'push', ?, 1)").run(
        mobileTarget,
        JSON.stringify({
          kind: "mobile_relay",
          relayUrl: "https://8.8.8.8/unused",
          platform: "ios",
          appId: "dev.fixture",
          pushToken: "fixture-push-token",
          secretName: mobileAlias,
        }),
      );
      db.query("INSERT INTO notify_targets VALUES (?, 'ada-a', 'webhook', ?, 2)").run(
        legacyWebhook,
        JSON.stringify({ url: "https://8.8.8.8/unused" }),
      );
    },
  });
  return { server, mine: api(server, ada), other: api(server, bob) };
}

async function expectError(response: Response, status: number, error: string) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

async function expectStandardRefusals(server: Booted, mine: Api, email: unknown) {
  await expectError(await api(server).call("POST", path, { body: email }), 401, "unauthorized");
  await expectError(
    await mine.call("POST", second, {
      body: email,
      headers: { origin: "https://invalid.example" },
    }),
    403,
    "forbidden origin",
  );
  await expectError(
    await mine.call("POST", `${path}?org=foreign`, { body: null }),
    404,
    "not_found",
  );

  for (const body of [
    null,
    { channel: "fax", value: {} },
    { channel: "slack", value: { userId: "\u00a0\ufeff" } },
    { channel: "push", value: { endpoint: "https://push.example.test", auth: "missing-key" } },
    { channel: "email", value: { address: "a@example.test", ignored: 1 } },
    { channel: "telegram", value: { chatId: "🧪".repeat(2001) } },
    { channel: "email", value: { address: ["a@example.test"] } },
  ]) {
    await expectError(await mine.call("POST", second, { body }), 400, "invalid body");
  }
}

const targets = [
  {
    channel: "email",
    value: { address: "\ufeffa@example.test\u00a0" },
    label: "a@example.test",
  },
  { channel: "slack", value: { userId: " U1000 " }, label: "U1000" },
  { channel: "telegram", value: { chatId: "🧪".repeat(2000) }, label: "🧪".repeat(2000) },
  {
    channel: "push",
    value: {
      p256dh: "fixture-key",
      auth: "fixture-auth",
      endpoint: " https://PUSH.example.test:8443/path?fixture=private ",
    },
    label: "push.example.test:8443",
  },
];

test("C2-notify-targets: caller scope and sanitized channel registrations [phase:2] [slice:notify]", async () => {
  const { server, mine, other } = await fixture();
  try {
    const email = { channel: "email", value: { address: " a@example.test " } };
    await expectStandardRefusals(server, mine, email);

    const expected = [];
    for (const { channel, value, label } of targets) {
      const first = await mine.call("POST", second, {
        body: { channel, value: { ...value, secretName: "ignored" }, memberId: "bob-b" },
      });
      expect(first.status).toBe(201);
      const row = (await first.json()) as { id: string };
      expect(row).toEqual({ id: expect.stringMatching(uuid) });
      const again = await mine.call("POST", second, { body: { channel, value } });
      expect(again.status).toBe(201);
      expect(await again.json()).toEqual(row);
      expected.push({ id: row.id, channel, label });
    }
    const first = await mine.json<{ id: string }>("POST", path, { body: email });
    expect(await mine.json("POST", `${path}?org=`, { body: email })).toEqual(first);
    expect(await mine.json("GET", `${path}?org=`)).toEqual(await mine.json("GET", path));
    expect(await other.json("GET", second)).toEqual([]);
    expect(await mine.json("GET", second)).toEqual(expected);

    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expect(
      db
        .query("SELECT value FROM notify_targets WHERE member_id = 'ada-b' AND channel = 'push'")
        .get(),
    ).toEqual({
      value:
        '{"endpoint":"https://PUSH.example.test:8443/path?fixture=private","p256dh":"fixture-key","auth":"fixture-auth"}',
    });

    const [emailTarget] = expected;
    if (!emailTarget) throw new Error("email target missing");
    const { id } = emailTarget;
    const target = `${path}/${id}?org=second`;
    await expectError(await api(server).call("DELETE", target), 401, "unauthorized");
    await expectError(
      await mine.call("DELETE", target, { headers: { origin: "https://invalid.example" } }),
      403,
      "forbidden origin",
    );
    await expectError(await other.call("DELETE", target), 404, "not_found");
    await expectError(await mine.call("DELETE", `${path}/${id}`), 404, "not_found");
    const encodedId = `%${id.charCodeAt(0).toString(16)}${id.slice(1)}`;
    expect(await mine.json("DELETE", `${path}/${encodedId}?org=second`)).toEqual({ ok: true });
    await expectError(await mine.call("DELETE", target), 404, "not_found");
    expect(await mine.json("GET", second)).toEqual(expected.slice(1));
  } finally {
    await server.stop();
  }
});

async function expectWebhookRefusals(mine: Api, webhook: { channel: string; url: string }) {
  await expectError(
    await mine.call("POST", second, { body: { ...webhook, url: "https://127.0.0.1/unused" } }),
    400,
    "endpoint is not a public HTTPS address",
  );
  await expectError(
    await mine.call("POST", second, {
      body: { ...webhook, url: `https://8.8.8.8/${"🧪".repeat(1200)}` },
    }),
    400,
    "endpoint is not a public HTTPS address",
  );
  for (const body of [
    { channel: "webhook", value: { url: webhook.url, secretName: "openai" } },
    { ...webhook, secret: null },
    { ...webhook, secret: "🧪".repeat(15) },
    { ...webhook, secret: "🧪".repeat(201) },
    { ...webhook, url: `https://8.8.8.8/${"🧪".repeat(2000)}` },
  ]) {
    await expectError(await mine.call("POST", second, { body }), 400, "invalid body");
  }
}

async function addWebhooks(mine: Api, webhook: { channel: string; url: string }) {
  const secret = "🧪".repeat(16);
  const supplied = await mine.call("POST", second, {
    body: { ...webhook, secret, secretName: "openai" },
  });
  expect(supplied.status).toBe(201);
  const first = (await supplied.json()) as { id: string; secret: string; note: string };
  expect(first).toEqual({
    id: expect.stringMatching(uuid),
    secret,
    note: "Verify X-Harness-Signature over the X-Harness-Timestamp value, a dot, then the raw request body, and reject timestamps older than 5 minutes. The secret is shown only once.",
  });
  const generated = await mine.call("POST", second, { body: webhook });
  expect(generated.status).toBe(201);
  const next = (await generated.json()) as typeof first;
  expect(next).toEqual({
    id: expect.stringMatching(uuid),
    secret: expect.stringMatching(/^[0-9a-f]{64}$/),
    note: first.note,
  });
  expect(next.id).not.toBe(first.id);
  return { first, next, secret };
}

test("C2-notify-targets: webhook secret storage and target cleanup [phase:2] [slice:notify]", async () => {
  const { server, mine, other } = await fixture();
  let outbound = 0;
  const endpoint = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch() {
      outbound++;
      return new Response(null, { status: 204 });
    },
  });
  const secretsFile = Bun.file(join(server.home, "secrets.json"));
  const baseline = {
    openai: "fixture-unrelated",
    [mobileAlias]: "fixture-mobile-secret",
    [`webhook.${legacyWebhook}`]: "fixture-legacy-secret",
  };
  try {
    await Bun.write(secretsFile, JSON.stringify(baseline));
    const url = `http://127.0.0.1:${endpoint.port}/unused`;
    const webhook = { channel: "webhook", url };
    await expectWebhookRefusals(mine, webhook);
    expect(await secretsFile.json()).toEqual(baseline);
    expect(await mine.json("GET", second)).toEqual([]);

    const { first, next, secret } = await addWebhooks(mine, webhook);

    expect(await mine.json("GET", second)).toEqual(
      [first.id, next.id].map((id) => ({ id, channel: "webhook", label: url })),
    );
    expect(await secretsFile.json()).toEqual({
      ...baseline,
      [`webhook.${first.id}`]: secret,
      [`webhook.${next.id}`]: next.secret,
    });
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expect(db.query("SELECT value FROM notify_targets WHERE id = ?").get(first.id)).toEqual({
      value: JSON.stringify({ url, secretName: `webhook.${first.id}` }),
    });

    const firstTarget = `${path}/${first.id}?org=second`;
    await expectError(await other.call("DELETE", firstTarget), 404, "not_found");
    expect((await secretsFile.json())[`webhook.${first.id}`]).toBe(secret);
    expect(await mine.json("DELETE", firstTarget)).toEqual({ ok: true });
    expect(await mine.json("DELETE", `${path}/${next.id}?org=second`)).toEqual({ ok: true });
    expect(await mine.json("DELETE", `${path}/${mobileTarget}?org=`)).toEqual({ ok: true });
    expect(await mine.json("DELETE", `${path}/${legacyWebhook}`)).toEqual({ ok: true });
    expect(await mine.json("GET", second)).toEqual([]);
    expect(await mine.json("GET", path)).toEqual([]);
    expect(await secretsFile.json()).toEqual({ openai: baseline.openai });
    expect(outbound).toBe(0);
  } finally {
    await endpoint.stop(true);
    await server.stop();
  }
}, 20_000);
