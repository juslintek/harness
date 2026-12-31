import { afterAll, expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Notification, Target } from "../../../../shared/notify";
import { migrate, openDb } from "../../../db/db";
import { migrations } from "../../../db/migrations";
import { withActor } from "../../../test-support/app-kit";
import { seedMember } from "../../../test-support/bridge-kit";
import { newReceiver } from "../../../test-support/push-stub";
import { startStub, stopStubs } from "../../../test-support/stub-server";
import { createSession } from "../../auth/api";
import { buildAdapters } from "../adapters";
import { safeEndpoint } from "../endpoint/api";
import { createOutbox } from "../outbox";
import { notifyRoutes } from "../routes";
import { insertTarget, targetsOf } from "../targets-repo";
import { pushNotifier } from "./adapter";
import { deepLinkFor } from "./mobile-push";

afterAll(stopStubs);

function setup() {
  const db = openDb(":memory:");
  migrate(db, migrations);
  const home = mkdtempSync(join(tmpdir(), "mobilepush-"));
  const ada = seedMember(db, "ada");
  const { id } = createSession(db, ada.userId, "passkey", null);
  const app = withActor(notifyRoutes(db, home), { id, userId: ada.userId, instanceAdmin: false });
  return { db, home, ada, app, sessionId: id };
}

const postMobile = (app: ReturnType<typeof setup>["app"], body: unknown) =>
  Promise.resolve(
    app.request("/push/mobile", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    }),
  );

const registration = {
  relayUrl: "http://127.0.0.1:9/relay",
  platform: "ios",
  appId: "dev.harness.mobile",
  pushToken: "device-push-token-12345",
  relaySecret: "synthetic-hmac-key-12345",
};

test("POST /push/mobile rejects SSRF endpoints", async () => {
  const { app } = setup();
  for (const relayUrl of ["http://169.254.169.254/push", "https://10.0.0.1/push"]) {
    expect((await postMobile(app, { ...registration, relayUrl })).status).toBe(400);
  }
});

test("POST /push/mobile registers target and deduplicates by token", async () => {
  const { app, db, ada, sessionId } = setup();
  const legacy = insertTarget(db, ada.memberId, "push", {
    kind: "mobile_relay",
    pushToken: registration.pushToken,
  });
  const first = await postMobile(app, registration);
  expect(first.status).toBe(201);
  const { id } = (await first.json()) as { id: string };
  expect(id).toBe(legacy);
  expect(targetsOf(db, ada.memberId, "push")[0]?.value.sessionId).toBe(sessionId);

  const second = await postMobile(app, registration);
  expect(second.status).toBe(201);
  expect((await second.json()) as { id: string }).toEqual({ id });
});

test("push targets list both Mobile Push and Web Push with clean labels", async () => {
  const { app, db, ada, home } = setup();
  const reg = await postMobile(app, registration);
  const { id } = (await reg.json()) as { id: string };

  const rx = newReceiver();
  await app.request("/push/subscribe", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      endpoint: "http://127.0.0.1:9/web-push",
      keys: { p256dh: rx.p256dh, auth: rx.auth },
    }),
  });

  const listRes = await app.request("/targets");
  const targets = (await listRes.json()) as Array<{ id: string; channel: string; label: string }>;
  expect(targets).toHaveLength(2);
  expect(targets.find((t) => t.id === id)).toEqual({
    id,
    channel: "push",
    label: "ios:dev.harness.mobile",
  });
  expect(targets.find((t) => t.id !== id)).toMatchObject({ channel: "push", label: "127.0.0.1:9" });

  const delRes = await app.request(`/targets/${id}`, { method: "DELETE" });
  expect(delRes.status).toBe(200);
  const secrets = JSON.parse(readFileSync(join(home, "secrets.json"), "utf8")) as Record<
    string,
    string
  >;
  expect(secrets[`push.${id}`]).toBeUndefined();
  expect(targetsOf(db, ada.memberId, "push")).toHaveLength(1);
});

async function setupDelivery(secretKey: string) {
  let capturedBody = "";
  let capturedHeaders: Headers | undefined;
  const relayStub = await startStub(async (req) => {
    capturedHeaders = req.headers;
    capturedBody = await req.text();
    return new Response(JSON.stringify({ ok: true }), { status: 200 });
  });

  const { db, home, ada, sessionId } = setup();
  const target: Target = {
    id: "mob-target-1",
    channel: "push",
    memberId: ada.memberId,
    value: {
      kind: "mobile_relay",
      relayUrl: relayStub.url,
      platform: "ios",
      appId: "dev.harness.mobile",
      pushToken: "apns-token-abc",
      secretName: "push.mob-target-1",
      sessionId,
    },
  };
  insertTarget(db, target.memberId, "push", target.value, target.id);
  await Bun.write(join(home, "secrets.json"), JSON.stringify({ "push.mob-target-1": secretKey }));
  return {
    db,
    home,
    sessionId,
    notifier: buildAdapters({ db, home }).push,
    target,
    getCaptured: () => ({ body: capturedBody, headers: capturedHeaders }),
  };
}

test("mobile push delivery sends privacy-preserving signed envelope without body leak", async () => {
  const secretKey = "relay-secret-for-signing-123456";
  const { notifier, target, getCaptured } = await setupDelivery(secretKey);

  const note = {
    ...mention,
    kind: "approval_requested",
    title: "Sensitive Action Title",
    body: "Confidential credentials or terminal commands",
    path: "/#/approvals/appr-42",
    tag: "approval:appr-42",
  } as const;

  const result = await notifier.deliver(target, note, "https://harness.test");
  expect(result).toEqual({ ok: true });

  const { body, headers } = getCaptured();
  const expectedSig = `sha256=${createHmac("sha256", secretKey).update(body).digest("hex")}`;
  expect(headers?.get("x-harness-push-signature")).toBe(expectedSig);

  const envelope = JSON.parse(body) as Record<string, unknown>;
  expect(envelope).toMatchObject({
    version: 1,
    platform: "ios",
    appId: "dev.harness.mobile",
    pushToken: "apns-token-abc",
    kind: "approval_requested",
    urgency: "time-sensitive",
    tag: "approval:appr-42",
    deepLink: "harness://approvals/appr-42",
    instanceOrigin: "https://harness.test",
  });
  expect(typeof envelope.ts).toBe("number");
  expect(body).not.toContain("Sensitive Action Title");
  expect(body).not.toContain("Confidential credentials");
});

const mention: Notification = {
  kind: "mention",
  orgId: "org-1",
  title: "t",
  body: "b",
  path: "/#/o/acme/chat/gen",
  tag: "mention:1",
};

test.each(["missing", "unreadable"])(
  "mobile push fails closed with a %s signing alias",
  async (failure) => {
    const { home, notifier, target, getCaptured } = await setupDelivery("synthetic-key");
    await Bun.write(join(home, "secrets.json"), failure === "missing" ? "{}" : "{");
    expect(await notifier.deliver(target, mention, "https://harness.test")).toMatchObject({
      ok: false,
      reason: "push relay signing key unavailable",
    });
    expect(getCaptured().headers).toBeUndefined();
  },
);

test.each([
  ["revoked", "UPDATE sessions SET revoked_at = 1 WHERE id = $session"],
  ["expired", "UPDATE sessions SET expires_at = 1 WHERE id = $session"],
  ["device removed", "DELETE FROM mobile_devices WHERE session_id = $session"],
  ["member reassigned", "UPDATE members SET user_id = 'other' WHERE id = $member"],
  [
    "target replaced",
    "UPDATE notify_targets SET value = json_set(value, '$.appId', 'changed') WHERE id = $target",
  ],
  [
    "unbound",
    "UPDATE notify_targets SET value = json_remove(value, '$.sessionId') WHERE id = $target",
  ],
])("mobile push fails closed after endpoint resolution if %s", async (change, sql) => {
  const { db, home, target, sessionId, getCaptured } = await setupDelivery("synthetic-key");
  if (change === "device removed") {
    db.run("UPDATE sessions SET method = 'mobile' WHERE id = ?", [sessionId]);
    db.run(
      "INSERT INTO mobile_devices VALUES ('device', 'u-ada', ?, 'Test', 'ios', 'fixture', 0, 0)",
      [sessionId],
    );
  }
  const notifier = pushNotifier({ db, home }, async (url) => {
    const endpoint = await safeEndpoint(url);
    db.query(sql).run({ $session: sessionId, $member: target.memberId, $target: target.id });
    return endpoint;
  });
  const queued = change === "unbound" ? { ...target, value: { ...target.value } } : target;
  if (change === "unbound") delete queued.value.sessionId;
  expect(await notifier.deliver(queued, mention, "https://harness.test")).toEqual({
    ok: false,
    retry: false,
    reason: "target unavailable",
  });
  expect(getCaptured().headers).toBeUndefined();
});

test.each([false, true])(
  "mobile push 410 prunes only the sent target (replaced: %s)",
  async (replaced) => {
    const { db, home, ada, app } = setup();
    const replacementSecret = "synthetic-rotated-signing-key";
    const relayStub = await startStub(async () => {
      if (replaced) {
        expect((await postMobile(app, { ...body, relaySecret: replacementSecret })).status).toBe(
          201,
        );
      }
      return new Response("unregistered", { status: 410 });
    });

    const body = {
      relayUrl: relayStub.url,
      platform: "android",
      appId: "dev.harness.mobile",
      pushToken: "synthetic-gone-token",
      relaySecret: "synthetic-original-signing-key",
    };
    expect((await postMobile(app, body)).status).toBe(201);
    const [target] = targetsOf(db, ada.memberId, "push");
    if (!target) throw new Error("mobile target missing");

    const outbox = createOutbox({
      db,
      home,
      adapters: buildAdapters({ db, home }),
      origin: "https://harness.test",
      now: Date.now,
      backoffMs: [1000],
    });

    outbox.send(target, mention);
    await outbox.idle();
    const [current] = targetsOf(db, ada.memberId, "push");
    const secrets = JSON.parse(readFileSync(join(home, "secrets.json"), "utf8")) as Record<
      string,
      string
    >;
    expect(current?.id).toBe(replaced ? target.id : undefined);
    expect(Object.values(secrets)).toEqual(replaced ? [replacementSecret] : []);
  },
);

test("deepLinkFor maps known notification paths and falls back to harness://open", () => {
  expect(deepLinkFor({ ...mention, path: "/#/approvals/appr-123" })).toBe(
    "harness://approvals/appr-123",
  );
  expect(deepLinkFor(mention)).toBe("harness://chat/acme/gen");
  expect(deepLinkFor({ ...mention, path: "/#/runs/run-99" })).toBe("harness://runs/run-99");
  expect(deepLinkFor({ ...mention, path: "/#/settings/team" })).toBe(
    "harness://open?path=%2F%23%2Fsettings%2Fteam",
  );
});
