import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative } from "node:path";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot, commandFor } from "../kit/server";
import { helperPath } from "./c2-deploy-request-run.helper";

const path = "/api/deploy/requests";
const seedId = "0190abc8-0000-7000-8000-000000000001";
const interruptedStage = `.deploy-stage-${seedId}`;
const unownedStage = ".deploy-stage-unowned";
const target = { id: "ssh:fixture", kind: "ssh", name: "fixture", address: "fixture.invalid" };
const binary = "harness-fixture";
const binaryPath = "/home/fixture/.harness/bin/harness";
const unitPath = "/home/fixture/.config/systemd/user/harness.service";
const content = Buffer.from([0x00, 0x7f, 0xff, 0x0a]);

interface DeployView {
  id: string;
  status: string;
  result: unknown;
}
type Call = { type: "ssh"; words: string[] } | { type: "scp"; remote: string; content: string };

function connectFixture(root: string): void {
  mkdirSync(join(root, "bin"));
  mkdirSync(join(root, ".ssh"));
  writeFileSync(join(root, ".ssh", "config"), "Host fixture\n  HostName fixture.invalid\n");
  writeFileSync(join(root, "calls.jsonl"), "");
  const quote = (arg: string) => `'${arg.replaceAll("'", "'\\''")}'`;
  const helper = quote(helperPath);
  const bun = quote(process.execPath);
  for (const command of ["ssh", "scp"]) {
    writeFileSync(
      join(root, "bin", command),
      `#!/bin/sh\nexec ${bun} ${helper} ${command} "$@"\n`,
      { mode: 0o700 },
    );
  }
}

function calls(root: string): Call[] {
  const text = readFileSync(join(root, "calls.jsonl"), "utf8").trim();
  return text === "" ? [] : text.split("\n").map((line) => JSON.parse(line) as Call);
}

async function prepare(client: Api): Promise<string> {
  const created = await client.call("POST", path, {
    body: { targetId: target.id, binary, port: 4911 },
  });
  expect(created.status).toBe(201);
  const pending = (await created.json()) as DeployView;
  expect(pending.status).toBe("pending");
  const route = `${path}/${pending.id}`;
  expect((await client.call("POST", `${route}/run`)).status).toBe(409);
  expect(
    await client.json("POST", `${route}/decide`, { body: { decision: "approve" } }),
  ).toMatchObject({
    status: "approved",
  });
  return route;
}

function terminal(client: Api, route: string): Promise<DeployView> {
  return until(
    async () => {
      const current = await client.json<DeployView>("GET", route);
      return current.status === "done" || current.status === "failed" ? current : null;
    },
    "terminal deploy request",
    10_000,
  );
}

function expectUploads(history: Call[]): void {
  const copies = history.filter((entry) => entry.type === "scp");
  expect(copies).toHaveLength(2);
  expect(copies[0]?.content).toBe(content.toString("base64"));
  const unit = Buffer.from(copies[1]?.content ?? "", "base64").toString("utf8");
  expect(unit).toContain(`ExecStart=${binaryPath}\n`);
  expect(unit).toContain("Environment=HARNESS_PORT=4911\nEnvironment=HARNESS_HOST=127.0.0.1\n");

  const commands = history.filter((entry) => entry.type === "ssh").map(({ words }) => words);
  const modes = commands.flatMap((words) => {
    if (words[0] === "chmod") return [[words[1], words[2]]];
    if (words[0] === "sh" && words[3] === "harness-publish") return [[words[4], words[6]]];
    return [];
  });
  expect(modes).toEqual([
    ["755", binaryPath],
    ["644", unitPath],
  ]);
  expect(commands.filter((words) => words[0] === "systemctl")).toEqual([
    ["systemctl", "--user", "daemon-reload"],
    ["systemctl", "--user", "enable", "--now", "harness.service"],
  ]);
  expect(commands.at(-1)).toEqual([
    "curl",
    "-fsS",
    "--max-time",
    "2",
    "http://localhost:4911/api/health",
  ]);
  expect(JSON.stringify(history)).not.toContain("pair-invite");
}

async function expectSuccessfulRun(
  server: Booted,
  client: Api,
  route: string,
  root: string,
): Promise<void> {
  expect((await api(server).call("POST", `${route}/run`)).status).toBe(401);
  expect((await client.call("POST", `${route}/run`, { headers: { origin: null } })).status).toBe(
    403,
  );
  const claims = await Promise.all([
    client.call("POST", `${route}/run`),
    client.call("POST", `${route}/run`),
  ]);
  const [accepted, conflict] = claims.sort((left, right) => left.status - right.status);
  expect(accepted?.status).toBe(202);
  expect(await accepted?.json()).toMatchObject({ status: "running" });
  expect(conflict?.status).toBe(409);
  expect(await conflict?.json()).toEqual({ error: "not_approved_or_already_started" });

  expect(await terminal(client, route)).toMatchObject({
    status: "done",
    result: {
      instanceId: "deployed-fixture",
      paired: false,
      next: expect.stringContaining("pair it from Federation"),
    },
  });
  expectUploads(calls(root));
}

async function expectSerializedInstalls(client: Api, root: string): Promise<void> {
  writeFileSync(join(root, "calls.jsonl"), "");
  const first = await prepare(client);
  const second = await prepare(client);
  const claims = await Promise.all([
    client.call("POST", `${first}/run`),
    client.call("POST", `${second}/run`),
  ]);
  expect(claims.map(({ status }) => status)).toEqual([202, 202]);
  const rows = await Promise.all([terminal(client, first), terminal(client, second)]);
  expect(rows.map(({ status }) => status)).toEqual(["done", "done"]);
  const edges = calls(root).flatMap((entry) =>
    entry.type === "ssh" && ["uname", "curl"].includes(entry.words[0] ?? "")
      ? [entry.words[0]]
      : [],
  );
  expect(edges).toEqual(["uname", "curl", "uname", "curl"]);
}

function seedInterrupted(db: Database): SeededSession {
  const home = dirname(db.filename);
  for (const stage of [interruptedStage, unownedStage]) {
    mkdirSync(join(home, stage), { mode: 0o700 });
    writeFileSync(join(home, stage, "harness"), content, { mode: 0o700 });
  }
  const admin = seedSession(db, { admin: true, stepUp: true });
  db.run(
    "INSERT INTO deploy_requests (id, target, binary_path, binary_sha256, port, status, requested_by, created_at) VALUES (?, ?, ?, ?, ?, 'running', ?, ?)",
    [
      seedId,
      JSON.stringify(target),
      "/unused/fixture",
      "0".repeat(64),
      4911,
      admin.userId,
      Date.now(),
    ],
  );
  return admin;
}

test("C2-deploy-requests claims, installs approved bytes, and recovers interrupted work [phase:2] [slice:deploy]", async () => {
  const root = mkdtempSync(join(tmpdir(), "harness-deploy-run-"));
  let server: Booted | undefined;
  let admin!: SeededSession;
  const zig = process.env.HARNESS_TARGET === "zig";
  try {
    connectFixture(root);
    const cwd = commandFor(zig ? "zig" : "ts").cwd;
    const env = { HOME: root, PATH: join(root, "bin"), TMPDIR: root, HARNESS_HOME: "" };
    server = await boot({
      env,
      seed(db) {
        env.HARNESS_HOME = relative(cwd, dirname(db.filename));
        admin = seedInterrupted(db);
      },
    });
    const client = api(server, admin);
    expect(await client.json("GET", `${path}/${seedId}`)).toMatchObject({
      status: "failed",
      result: { error: "server stopped during the deploy" },
    });
    expect(calls(root)).toEqual([]);
    if (zig) expect(existsSync(join(server.home, interruptedStage))).toBe(false);
    expect(existsSync(join(server.home, unownedStage, "harness"))).toBe(true);

    const dist = join(server.home, "dist");
    const artifact = join(dist, binary);
    mkdirSync(dist, { recursive: true });
    writeFileSync(artifact, content);

    const route = await prepare(client);
    await expectSuccessfulRun(server, client, route, root);
    if (zig) await expectSerializedInstalls(client, root);

    writeFileSync(join(root, "calls.jsonl"), "");
    const changed = await prepare(client);
    writeFileSync(artifact, "changed after approval");
    expect((await client.call("POST", `${changed}/run`)).status).toBe(202);
    expect(await terminal(client, changed)).toMatchObject({
      status: "failed",
      result: { error: "the binary changed after it was approved" },
    });
    expect(
      calls(root).every(
        (entry) => entry.type === "ssh" && ["uname", "printenv"].includes(entry.words[0] ?? ""),
      ),
    ).toBe(true);
    if (zig) expect(calls(root)).toEqual([]);
  } finally {
    try {
      await server?.stop();
    } finally {
      rmSync(root, { force: true, recursive: true });
    }
  }
});
