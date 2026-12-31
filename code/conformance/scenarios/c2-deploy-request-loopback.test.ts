import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const requests = "/api/deploy/requests";
const peers = "/api/federation/peers";

const transport = String.raw`
import { Database } from "bun:sqlite";
import { appendFileSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const [kind, ...args] = process.argv.slice(2);
const requireFixture = (value) => { if (!value) process.exit(98); };
requireFixture(args.includes("StrictHostKeyChecking=yes") && args.includes("HostName=127.0.0.1"));
requireFixture(args.includes("ProxyJump=none") && args.includes("ProxyCommand=none"));
const work = process.env.HOME;
const invite = join(work, "mock-invite");
if (kind === "scp") {
  const [local, target] = args.slice(-2);
  requireFixture(target.startsWith("fixture:/home/fixture/"));
  if (target.startsWith("fixture:/home/fixture/.harness/home/")) {
    requireFixture((statSync(local).mode & 0o777) === 0o600);
    const token = readFileSync(local, "utf8");
    requireFixture(/^[A-Za-z0-9_-]+$/.test(token));
    writeFileSync(invite, token, { mode: 0o600, flag: "wx" });
  }
  process.exit(0);
}
requireFixture(kind === "ssh" && args.at(-2) === "fixture");
const words = [...args.at(-1).matchAll(/'([^']*)'/g)].map((match) => match[1]);
const command = words[0];
if (command === "uname") {
  requireFixture(words[1] === "-s");
  console.log("Linux");
} else if (command === "printenv") {
  requireFixture(words[1] === "HOME");
  console.log("/home/fixture");
} else if (command === "systemctl") {
  requireFixture(words[1] === "--user");
  if (words[2] === "enable") {
    requireFixture(words[3] === "--now" && words[4] === "harness.service");
    const hash = new Bun.CryptoHasher("sha256").update(readFileSync(invite)).digest("hex");
    using db = new Database(readFileSync(join(work, "mock-target-db"), "utf8"));
    db.run("PRAGMA busy_timeout=1000");
    db.run("INSERT INTO fed_invites (hash, created_by, expires_at) VALUES (?, 'deploy', ?)", [hash, Date.now() + 60_000]);
    rmSync(invite);
    appendFileSync(join(work, "mock-startup"), "imported one invite\n");
  } else {
    requireFixture(words[2] === "daemon-reload");
  }
} else {
  requireFixture(["mkdir", "chmod", "rmdir", "sh"].includes(command));
}
`;

function shellWord(value: string): string {
  return `'${value.replaceAll("'", "'\\''")}'`;
}

function configure(root: string, target: Booted): string {
  const bin = join(root, "bin");
  mkdirSync(bin);
  mkdirSync(join(root, ".ssh"));
  writeFileSync(join(root, ".ssh", "config"), "Host fixture\n  HostName 127.0.0.1\n");
  writeFileSync(join(root, "mock-target-db"), join(target.home, "harness.db"));
  const script = join(root, "mock-transport.js");
  writeFileSync(script, transport);
  for (const kind of ["ssh", "scp"]) {
    writeFileSync(
      join(bin, kind),
      `#!/bin/sh\nexec ${shellWord(process.execPath)} ${shellWord(script)} ${kind} "$@"\n`,
      { mode: 0o700 },
    );
  }
  return bin;
}

test("C2-deploy loopback [phase:2] [slice:deploy] pairs two disposable peers after the mock service start", async () => {
  const root = mkdtempSync(join(tmpdir(), "harness-deploy-pair-"));
  let source: Booted | undefined;
  let target: Booted | undefined;
  let sourceAdmin!: SeededSession;
  let targetAdmin!: SeededSession;
  try {
    target = await boot({
      seed(db) {
        targetAdmin = seedSession(db, { admin: true });
      },
    });
    source = await boot({
      env: { HOME: root, PATH: configure(root, target) },
      seed(db) {
        sourceAdmin = seedSession(db, { admin: true, stepUp: true });
      },
    });
    mkdirSync(join(source.home, "dist"));
    writeFileSync(join(source.home, "dist", "inert"), "not an executable\n");
    const local = api(source, sourceAdmin);
    const remote = api(target, targetAdmin);
    const sourceIdentity = await local.json<{ instanceId: string }>(
      "GET",
      "/api/federation/identity",
    );
    const targetIdentity = await remote.json<{ instanceId: string }>(
      "GET",
      "/api/federation/identity",
    );
    const request = await local.json<{ id: string }>("POST", requests, {
      body: { targetId: "ssh:fixture", binary: "inert", port: target.port },
    });
    const path = `${requests}/${request.id}`;
    await local.json("POST", `${path}/decide`, { body: { decision: "approve" } });
    expect((await local.call("POST", `${path}/run`, { body: {} })).status).toBe(202);
    const terminal = await until(async () => {
      const current = await local.json<{ status: string; result: unknown }>("GET", path);
      return current.status === "done" || current.status === "failed" ? current : undefined;
    }, "loopback deploy completion");
    expect(terminal).toMatchObject({
      status: "done",
      result: { instanceId: targetIdentity.instanceId, paired: true, url: target.origin },
    });
    expect(await local.json("GET", peers)).toContainEqual(
      expect.objectContaining({ id: targetIdentity.instanceId }),
    );
    expect(await remote.json("GET", peers)).toContainEqual(
      expect.objectContaining({ id: sourceIdentity.instanceId }),
    );
    expect(existsSync(join(root, "mock-startup"))).toBe(true);
    expect(existsSync(join(root, "mock-invite"))).toBe(false);
  } finally {
    try {
      await Promise.all([source?.stop(), target?.stop()]);
    } finally {
      rmSync(root, { force: true, recursive: true });
    }
  }
});
