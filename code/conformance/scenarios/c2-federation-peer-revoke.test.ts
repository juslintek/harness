import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { api } from "../kit/client";
import { seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/federation/peers";
const target = `${path}/%70eer-a`;

function seed(db: Database) {
  db.run(`
    INSERT INTO peers (id, name, url, public_key, paired_at, last_seen_at) VALUES
      ('peer-a', 'Peer A', 'https://a.example.test', 'YQ==', 12, 21),
      ('peer-b', 'Peer B', 'https://b.example.test', 'Yg==', 13, NULL)
  `);
  return {
    admin: seedSession(db, { admin: true, stepUp: true }),
    adminWithoutStepUp: seedSession(db, { admin: true }),
    member: seedSession(db, { stepUp: true }),
  };
}

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

test("C2-federation-peer-revoke [phase:2] [slice:federation] revokes only the requested active peer after admin step-up", async () => {
  let sessions!: ReturnType<typeof seed>;
  const server = await boot({
    seed: (db) => {
      sessions = seed(db);
    },
  });
  try {
    const admin = api(server, sessions.admin);
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const peers = db.query<{ revoked_at: number | null }, []>("SELECT * FROM peers ORDER BY id");
    const before = peers.all();
    await expectError(await api(server).call("DELETE", target), 401, "unauthorized");
    await expectError(await api(server, sessions.member).call("DELETE", target), 403, "forbidden");
    await expectError(
      await api(server, sessions.adminWithoutStepUp).call("DELETE", target),
      403,
      "step_up_required",
    );
    await expectError(
      await admin.call("DELETE", target, { headers: { origin: "https://wrong.example.test" } }),
      403,
      "forbidden origin",
    );
    await expectError(await admin.call("DELETE", `${path}/missing`), 404, "not_found");
    const alias = await admin.call("DELETE", `${target}/`);
    expect(alias.status).toBe(404);
    expect(await alias.text()).toBe("404 Not Found");
    expect(peers.all()).toEqual(before);

    const started = Date.now();
    expect(await admin.json("DELETE", target)).toEqual({ ok: true });
    const observed = peers.all();
    const revokedAt = observed[0]?.revoked_at ?? 0;
    expect(revokedAt).toBeGreaterThanOrEqual(started);
    expect(revokedAt).toBeLessThanOrEqual(Date.now());
    expect(observed).toEqual([{ ...before[0], revoked_at: revokedAt }, ...before.slice(1)]);

    await expectError(await admin.call("DELETE", target), 404, "not_found");
    expect(peers.all()).toEqual(observed);
  } finally {
    await server.stop();
  }
});
