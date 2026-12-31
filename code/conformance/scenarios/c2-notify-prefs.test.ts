import { expect, test } from "bun:test";
import { CHANNELS, NOTIFY_KINDS, type PrefView } from "../../src/shared/notify";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/notify/prefs";
const defaults: PrefView[] = CHANNELS.flatMap((channel) =>
  NOTIFY_KINDS.map((kind) => ({
    channel,
    kind,
    enabled:
      (channel === "push" &&
        (kind === "approval_requested" || kind === "mention" || kind === "dm")) ||
      (channel === "email" && kind === "approval_requested"),
  })),
);

test("C2-notify-prefs: settings follow the caller's selected org [phase:2] [slice:notify]", async () => {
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
    },
  });
  try {
    const mine = api(server, ada);
    const second = `${path}?org=second`;
    const foreign = `${path}?org=foreign`;
    const body = { channel: "push", kind: "dm", enabled: false } as const;
    const changed = defaults.map((pref) =>
      pref.channel === body.channel && pref.kind === body.kind ? body : pref,
    );

    expect(await mine.json("GET", path)).toEqual(defaults);
    expect(await mine.json("PUT", second, { body: { ...body, memberId: "bob-b" } })).toEqual(
      changed,
    );
    expect(await mine.json("GET", second)).toEqual(changed);
    expect(await mine.json("GET", path)).toEqual(defaults);
    expect(await mine.json("GET", `${path}?org=`)).toEqual(defaults);
    expect(await api(server, bob).json("GET", second)).toEqual(defaults);
    expect(await mine.json("PUT", path, { body })).toEqual(changed);
    expect(await mine.json("GET", `${path}?org=first`)).toEqual(changed);

    const badBody = await mine.call("PUT", second, { body: { ...body, enabled: "true" } });
    expect(badBody.status).toBe(400);
    expect(await badBody.json()).toEqual({ error: "invalid body" });
    expect((await mine.call("GET", foreign)).status).toBe(404);
    expect((await mine.call("PUT", foreign, { body: null })).status).toBe(404);
    expect((await api(server).call("GET", path)).status).toBe(401);
    const badOrigin = await mine.call("PUT", second, {
      body: { ...body, enabled: true },
      headers: { origin: "https://invalid.example" },
    });
    expect(badOrigin.status).toBe(403);
    expect(await badOrigin.json()).toEqual({ error: "forbidden origin" });
    expect(await mine.json("GET", second)).toEqual(changed);
  } finally {
    await server.stop();
  }
});
