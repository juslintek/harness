import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { createECDH } from "node:crypto";
import { join } from "node:path";
import { type Api, api, headersFor } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const keyPath = "/api/notify/push/key";
const subscribePath = "/api/notify/push/subscribe";
const secondOrg = `${subscribePath}?org=second`;
const targetsPath = "/api/notify/targets";
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;

type Subscription = { endpoint: string; keys: { p256dh: string; auth: string } };

async function fixture() {
  let ada!: SeededSession;
  let bob!: SeededSession;
  let outsider!: SeededSession;
  const server = await boot({
    seed(db) {
      ada = seedSession(db);
      bob = seedSession(db);
      outsider = seedSession(db, { admin: true });
      db.exec(`
        INSERT INTO orgs (id, slug, name, created_at) VALUES
          ('a', 'first', 'First', 1), ('b', 'second', 'Second', 2), ('c', 'foreign', 'Foreign', 3);
      `);
      db.run(
        `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
         VALUES ('ada-a', 'a', 'human', ?, 'ada', 'Ada', 'member', 1),
                ('ada-b', 'b', 'human', ?, 'ada', 'Ada', 'viewer', 2),
                ('bob-b', 'b', 'human', ?, 'bob', 'Bob', 'admin', 2),
                ('bob-c', 'c', 'human', ?, 'bob', 'Bob', 'admin', 3)`,
        [ada.userId, ada.userId, bob.userId, bob.userId],
      );
    },
  });
  return {
    server,
    ada,
    mine: api(server, ada),
    other: api(server, bob),
    outsider: api(server, outsider),
  };
}

async function expectError(response: Response, status: number, error: string) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-browser-push-registration: authenticated first key reads agree [phase:2] [slice:notify] [race:first-key]", async () => {
  const { server, mine, outsider } = await fixture();
  try {
    await expectError(await api(server).call("GET", keyPath), 401, "unauthorized");
    const secrets = join(server.home, "secrets.json");
    const initial = Bun.file(secrets);
    const prior = (await initial.exists()) ? (await initial.text()).trim() : "";
    const before = JSON.parse(prior || "{}");
    expect(before["vapid.public"]).toBeUndefined();
    const [{ key }, ...overlapping] = await Promise.all([
      mine.json<{ key: string }>("GET", keyPath),
      outsider.json("GET", `${keyPath}?org=missing`, { headers: { origin: null } }),
      mine.json("GET", keyPath),
      outsider.json("GET", keyPath),
    ]);
    expect(key).toMatch(/^[A-Za-z0-9_-]{87}$/);
    const raw = Buffer.from(key, "base64url");
    expect(raw).toHaveLength(65);
    expect(raw[0]).toBe(4);
    expect(raw.toString("base64url")).toBe(key);
    const publicKey = await crypto.subtle.importKey(
      "raw",
      new Uint8Array(raw),
      { name: "ECDSA", namedCurve: "P-256" },
      false,
      ["verify"],
    );
    expect(publicKey.type).toBe("public");
    expect(overlapping).toEqual([{ key }, { key }, { key }]);
    expect(await mine.json("GET", keyPath)).toEqual({ key });
    expect((await Bun.file(secrets).json())["vapid.public"]).toBe(key);
  } finally {
    await server.stop();
  }
});

test("C2-browser-push-registration: reads a Bun-format VAPID pair [phase:2] [slice:notify]", async () => {
  const { server, mine } = await fixture();
  try {
    const curve = createECDH("prime256v1");
    const scalar = Buffer.alloc(32);
    scalar[31] = 1;
    curve.setPrivateKey(scalar);
    const key = curve.getPublicKey().toString("base64url");
    const saved = {
      "vapid.private": scalar.toString("base64url"),
      "vapid.public": key,
      unrelated: "fixture-kept",
    };
    const file = Bun.file(join(server.home, "secrets.json"));
    await Bun.write(file, JSON.stringify(saved));
    expect(await mine.json("GET", keyPath)).toEqual({ key });
    expect(await file.json()).toEqual(saved);
  } finally {
    await server.stop();
  }
});

async function expectInvalidSubscriptions(mine: Api, { endpoint, keys }: Subscription) {
  for (const body of [
    null,
    { endpoint },
    { endpoint, keys: { p256dh: keys.p256dh, auth: 0 } },
    { endpoint: `${endpoint}${"a".repeat(2048)}`, keys },
    { endpoint, keys: { ...keys, p256dh: "a".repeat(201) } },
    { endpoint, keys: { ...keys, auth: "a".repeat(101) } },
  ]) {
    await expectError(await mine.call("POST", secondOrg, { body }), 400, "invalid body");
  }
  for (const body of [
    { endpoint: "not a URL", keys },
    { endpoint: endpoint.replace("http:", "https:"), keys },
    { endpoint: endpoint.replace("http://", "http://user:pass@"), keys },
    { endpoint, keys: { ...keys, p256dh: "AA" } },
    { endpoint, keys: { ...keys, p256dh: Buffer.alloc(65, 3).toString("base64url") } },
    { endpoint, keys: { ...keys, auth: "AA" } },
    { endpoint, keys: { ...keys, auth: `${"A".repeat(21)}\u013dA` } },
  ]) {
    await expectError(await mine.call("POST", secondOrg, { body }), 400, "invalid subscription");
  }
}

async function expectDeniedSubscriptions(
  { server, ada, mine, outsider }: Awaited<ReturnType<typeof fixture>>,
  body: Subscription,
) {
  await expectError(await api(server).call("POST", secondOrg, { body }), 401, "unauthorized");
  for (const origin of ["https://invalid.example", null]) {
    await expectError(
      await mine.call("POST", secondOrg, { body, headers: { origin } }),
      403,
      "forbidden origin",
    );
  }
  await expectError(await outsider.call("POST", subscribePath, { body }), 404, "not_found");
  for (const org of ["foreign", "missing"]) {
    await expectError(
      await mine.call("POST", `${subscribePath}?org=${org}`, { body: null }),
      404,
      "not_found",
    );
  }
  const malformed = await fetch(`${server.base}${secondOrg}`, {
    method: "POST",
    headers: headersFor(server, ada, { "content-type": "application/json" }),
    body: "{",
  });
  await expectError(malformed, 400, "invalid body");
  await expectInvalidSubscriptions(mine, body);
}

test("C2-browser-push-registration: scopes idempotent subscriptions and makes no deliveries [phase:2] [slice:notify]", async () => {
  const context = await fixture();
  const { server, mine, other } = context;
  let outbound = 0;
  const receiver = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch() {
      outbound++;
      return new Response(null, { status: 204 });
    },
  });
  try {
    const host = `127.0.0.1:${receiver.port}`;
    const endpoint = ` http://${host}/push/target%2Fname?token=fixture%2Btoken `;
    const curve = createECDH("prime256v1");
    const keys = {
      p256dh: curve.generateKeys().toString("base64url"),
      auth: Buffer.alloc(16, 0x7f).toString("base64url"),
    };
    const body = { endpoint, keys };
    await expectDeniedSubscriptions(context, body);
    expect(await mine.json("GET", `${targetsPath}?org=second`)).toEqual([]);

    const first = await mine.call("POST", secondOrg, { body: { ...body, memberId: "bob-b" } });
    expect(first.status).toBe(201);
    const row = (await first.json()) as { id: string };
    expect(row).toEqual({ id: expect.stringMatching(uuid) });
    const retry = await mine.call("POST", secondOrg, { body });
    expect(retry.status).toBe(201);
    expect(await retry.json()).toEqual(row);

    expect(await mine.json("GET", targetsPath)).toEqual([]);
    expect(await other.json("GET", `${targetsPath}?org=second`)).toEqual([]);
    expect(await mine.json("GET", `${targetsPath}?org=second`)).toEqual([
      { id: row.id, channel: "push", label: host },
    ]);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expect(db.query("SELECT id, member_id, channel, value FROM notify_targets").all()).toEqual([
      {
        id: row.id,
        member_id: "ada-b",
        channel: "push",
        value: JSON.stringify({ endpoint, ...keys }),
      },
    ]);
  } finally {
    try {
      await server.stop();
    } finally {
      await receiver.stop(true);
    }
  }
  expect(outbound).toBe(0);
});
