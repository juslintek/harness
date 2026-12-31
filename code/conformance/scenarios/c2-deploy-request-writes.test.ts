import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const path = "/api/deploy/requests";
const target = { id: "ssh:fixture", kind: "ssh", name: "fixture", address: "fixture.invalid" };
const binary = "harness-deploy-conformance";
const bytes = "Inert conformance fixture bytes\n";
const request = { targetId: target.id, binary };

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

const approval = { body: { decision: "approve" } };
const denial = { body: { decision: "deny" } };

function configureDiscovery(root: string): void {
  mkdirSync(join(root, ".ssh"));
  writeFileSync(join(root, ".ssh", "config"), "Host fixture\n  HostName fixture.invalid\n");
  mkdirSync(join(root, "bin"));
  writeFileSync(
    join(root, "bin", "docker"),
    `#!/bin/sh
[ "$#" -eq 4 ] && [ "$1 $2 $3 $4" = 'context ls --format json' ] || exit 98
printf '%s\n' '{"Name":"fixture","DockerEndpoint":"ssh://fixture.invalid"}'
`,
    { mode: 0o700 },
  );
}

function writeFixture(server: Booted): { binaryPath: string; outside: string } {
  const binaryPath = join(server.home, "dist", binary);
  const outside = join(server.home, "outside-dist");
  mkdirSync(join(server.home, "dist"), { recursive: true });
  writeFileSync(binaryPath, bytes);
  writeFileSync(outside, bytes);
  symlinkSync(outside, join(server.home, "dist", "escape"));

  return { binaryPath, outside };
}

async function assertCreateGuards(
  server: Booted,
  member: SeededSession,
  admin: Api,
  outside: string,
) {
  const anonymous = api(server);
  const nonAdmin = api(server, member);
  await expectError(await anonymous.call("POST", path, { body: request }), 401, "unauthorized");
  await expectError(await nonAdmin.call("POST", path, { body: request }), 403, "forbidden");
  for (const origin of [null, "https://foreign.test"]) {
    await expectError(
      await admin.call("POST", path, { body: request, headers: { origin } }),
      403,
      "forbidden origin",
    );
  }
  for (const body of [
    { ...request, port: null },
    { ...request, port: 4100.5 },
    { ...request, binary: "\0" },
  ]) {
    expect((await admin.call("POST", path, { body })).status).toBe(400);
  }
  for (const name of ["../outside-dist", outside, "escape", "missing", "."]) {
    await expectError(
      await admin.call("POST", path, { body: { ...request, binary: name } }),
      400,
      "binary_not_allowed",
    );
  }
  await expectError(
    await admin.call("POST", path, { body: { ...request, targetId: "ssh:missing" } }),
    404,
    "unknown_target",
  );
  await expectError(
    await admin.call("POST", path, { body: { ...request, targetId: "docker:fixture" } }),
    400,
    "docker_not_supported",
  );
  expect(await admin.json("GET", path)).toEqual([]);
}

async function createPending(
  admin: Api,
  binaryPath: string,
  userId: string,
): Promise<{ id: string }> {
  const response = await admin.call("POST", path, { body: request });
  expect(response.status).toBe(201);
  const pending = (await response.json()) as { id: string };
  expect(structuredClone(pending)).toMatchObject({
    id: expect.any(String),
    target,
    binaryPath,
    binarySha256: new Bun.CryptoHasher("sha256").update(bytes).digest("hex"),
    port: 4100,
    status: "pending",
    requestedBy: userId,
    decidedBy: null,
    createdAt: expect.any(Number),
    decidedAt: null,
    result: null,
    steps: {
      copy: { from: binaryPath, to: "/home/USER/.harness/bin/harness", mode: "0755" },
      unit: { linux: { text: expect.stringContaining("Environment=HARNESS_PORT=4100\n") } },
      pairing: expect.stringContaining("not done for a remote target"),
      health: "curl http://localhost:4100/api/health, run on the target over the same connection",
    },
  });
  return pending;
}

async function assertDecideGuards(
  server: Booted,
  sessions: {
    creator: SeededSession;
    decider: SeededSession;
    stale: SeededSession;
    member: SeededSession;
  },
  pending: { id: string },
): Promise<void> {
  const anonymous = api(server);
  const nonAdmin = api(server, sessions.member);
  const admin = api(server, sessions.creator);
  const fresh = api(server, sessions.decider);
  const detail = `${path}/${pending.id}`;
  const decide = `${detail}/decide`;
  await expectError(await anonymous.call("POST", decide, approval), 401, "unauthorized");
  await expectError(await nonAdmin.call("POST", decide, approval), 403, "forbidden");
  for (const origin of [null, "https://foreign.test"]) {
    await expectError(
      await fresh.call("POST", decide, { ...approval, headers: { origin } }),
      403,
      "forbidden origin",
    );
  }
  for (const client of [admin, api(server, sessions.stale)]) {
    await expectError(await client.call("POST", decide, approval), 403, "step_up_required");
  }
  await expectError(await fresh.call("POST", `${path}/missing/decide`, approval), 404, "not_found");
  expect(await admin.json("GET", detail)).toEqual(pending);
}

async function assertSingleDecision(
  admin: Api,
  fresh: Api,
  pending: { id: string },
  userId: string,
) {
  const detail = `${path}/${pending.id}`;
  const decide = `${detail}/decide`;
  const decisions = await Promise.all([
    fresh.call("POST", decide, approval),
    fresh.call("POST", decide, approval),
  ]);
  const [accepted, rejected] = decisions.sort((left, right) => left.status - right.status);
  expect(accepted.status).toBe(200);
  const approved = await accepted.json();
  expect(structuredClone(approved)).toEqual({
    ...pending,
    status: "approved",
    decidedBy: userId,
    decidedAt: expect.any(Number),
  });
  await expectError(rejected, 409, "already_decided");
  await expectError(await fresh.call("POST", decide, denial), 409, "already_decided");
  expect(await admin.json("GET", detail)).toEqual(approved);
  expect(await admin.json("GET", path)).toEqual([approved]);
}

async function assertDenied(admin: Api, fresh: Api, userId: string): Promise<void> {
  const response = await admin.call("POST", path, { body: { ...request, port: 4999 } });
  expect(response.status).toBe(201);
  const pending = (await response.json()) as { id: string };
  expect(structuredClone(pending)).toMatchObject({
    status: "pending",
    port: 4999,
    steps: {
      unit: { linux: { text: expect.stringContaining("Environment=HARNESS_PORT=4999\n") } },
    },
  });
  const detail = `${path}/${pending.id}`;
  const denied = await fresh.call("POST", `${detail}/decide`, denial);
  expect(denied.status).toBe(200);
  const result = await denied.json();
  expect(structuredClone(result)).toEqual({
    ...pending,
    status: "denied",
    decidedBy: userId,
    decidedAt: expect.any(Number),
  });
  expect(await admin.json("GET", detail)).toEqual(result);
}

test("C2-deploy-requests creates and decides persisted plans [phase:2] [slice:deploy]", async () => {
  const root = mkdtempSync(join(tmpdir(), "harness-deploy-writes-"));
  let server: Booted | undefined;
  let creator!: SeededSession;
  let decider!: SeededSession;
  let stale!: SeededSession;
  let member!: SeededSession;
  try {
    configureDiscovery(root);
    server = await boot({
      env: { HOME: root, PATH: join(root, "bin") },
      seed(db) {
        creator = seedSession(db, { admin: true });
        decider = seedSession(db, { admin: true, stepUp: true });
        stale = seedSession(db, { admin: true, stepUp: true });
        member = seedSession(db, { stepUp: true });
        db.run("UPDATE sessions SET step_up_at = ? WHERE id = ?", [
          Date.now() - 10 * 60 * 1000,
          stale.sessionId,
        ]);
      },
    });
    const { binaryPath, outside } = writeFixture(server);
    const admin = api(server, creator);
    const fresh = api(server, decider);
    await assertCreateGuards(server, member, admin, outside);
    const pending = await createPending(admin, binaryPath, creator.userId);
    expect(await admin.json("GET", `${path}/${pending.id}`)).toEqual(pending);
    await assertDecideGuards(server, { creator, decider, stale, member }, pending);
    await assertSingleDecision(admin, fresh, pending, decider.userId);
    await assertDenied(admin, fresh, decider.userId);
  } finally {
    try {
      await server?.stop();
    } finally {
      rmSync(root, { force: true, recursive: true });
    }
  }
});

const tailscaleTarget = {
  id: "tailscale:fixture.tail.invalid",
  kind: "tailscale",
  name: "Fixture peer",
  address: "fixture.tail.invalid",
  note: "linux, online",
};

function configureSlowTailscale(root: string): void {
  mkdirSync(join(root, "bin"));
  writeFileSync(
    join(root, "bin", "tailscale"),
    `#!/bin/sh
[ "$#" -eq 2 ] && [ "$1 $2" = 'status --json' ] || exit 98
: > "$HOME/probe-started"
attempt=0
while [ ! -f "$HOME/probe-released" ]; do
  [ "$attempt" -lt 60 ] || exit 99
  /bin/sleep 0.05
  attempt=$((attempt + 1))
done
printf '%s\n' '{"Peer":{"fixture":{"HostName":"Fixture peer","DNSName":"fixture.tail.invalid.","OS":"linux","Online":true}}}'
`,
    { mode: 0o700 },
  );
}

test("C2-deploy-requests finds a Tailscale target during discovery [phase:2] [slice:deploy]", async () => {
  const root = mkdtempSync(join(tmpdir(), "harness-deploy-overlap-"));
  const release = () => writeFileSync(join(root, "probe-released"), "");
  let server: Booted | undefined;
  let admin!: SeededSession;
  let listing: Promise<Response> | undefined;
  let creation: Promise<Response> | undefined;
  try {
    configureSlowTailscale(root);
    server = await boot({
      env: { HOME: root, PATH: join(root, "bin") },
      seed(db) {
        admin = seedSession(db, { admin: true });
      },
    });
    writeFixture(server);
    const client = api(server, admin);
    listing = client.call("GET", "/api/deploy/targets");
    void listing.catch(() => {});
    await until(() => existsSync(join(root, "probe-started")), "target-list probe to start", 2000);

    creation = client.call("POST", path, { body: { targetId: tailscaleTarget.id, binary } });
    void creation.catch(() => {});
    await Bun.sleep(200);
    release();

    const [listed, created] = await Promise.all([listing, creation]);
    expect(listed.status).toBe(200);
    expect(await listed.json()).toEqual([tailscaleTarget]);
    expect(created.status).toBe(201);
    const pending = (await created.json()) as { id: string; target: unknown };
    expect(pending.target).toEqual(tailscaleTarget);
    expect(await client.json("GET", `${path}/${pending.id}`)).toEqual(pending);
    if (process.env.HARNESS_TARGET === "zig") {
      writeFileSync(
        join(root, "bin", "tailscale"),
        "#!/bin/sh\nexec /usr/bin/head -c 1048577 /dev/zero\n",
      );
      await expectError(
        await client.call("POST", path, { body: { targetId: tailscaleTarget.id, binary } }),
        503,
        "temporarily_unavailable",
      );
      expect(await client.json("GET", path)).toEqual([pending]);
    }
  } finally {
    try {
      release();
      await Promise.allSettled([listing, creation]);
    } finally {
      try {
        await server?.stop();
      } finally {
        rmSync(root, { force: true, recursive: true });
      }
    }
  }
});
