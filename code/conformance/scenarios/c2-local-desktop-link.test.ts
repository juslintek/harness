import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { type Api, api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { type Booted, lazyBoot } from "../kit/server";

const title = "C2-local-desktop-link [phase:2] [slice:mcp] [focus:1]";
const statusPath = "/api/integrations/claude-desktop";
const linkPath = `${statusPath}/link`;
const root = realpathSync(mkdtempSync(join(tmpdir(), "harness-desktop-link-")));
const configPath = join(root, "Claude", "claude_desktop_config.json");
const backupPath = `${configPath}.harness-backup`;
const sha256 = (token: string) => new Bun.CryptoHasher("sha256").update(token).digest("hex");
const independent = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
let first: SeededSession;
let second: SeededSession;
let nonAdmin: SeededSession;
let stale: SeededSession;

const server = lazyBoot({
  env: { CLAUDE_DESKTOP_CONFIG: configPath },
  seed(db) {
    first = seedSession(db, { admin: true, stepUp: true });
    second = seedSession(db, { admin: true, stepUp: true });
    nonAdmin = seedSession(db, { stepUp: true });
    stale = seedSession(db, { admin: true });
    db.exec(`
      INSERT INTO orgs (id, name, slug, created_at)
      VALUES ('first-org', 'First', 'first', 1), ('second-org', 'Second', 'second', 2);
      INSERT INTO channels (id, org_id, kind, name, created_at)
      VALUES ('second-chat', 'second-org', 'org', 'Second Chat', 2);
      INSERT INTO oauth_clients (id, name, redirect_uris, created_at)
      VALUES ('native-client', 'Claude Desktop (local)', '[]', 1),
             ('old-desktop-client', 'Claude Desktop (local)', '[]', 2),
             ('independent-client', 'Claude Desktop (local)', '["https://example.test/redirect"]', 1);
    `);
    const insert = db.query(`INSERT INTO members
      (id, org_id, kind, user_id, handle, display_name, role, created_at)
      VALUES (?, ?, 'human', ?, ?, 'Owner', 'owner', 1)`);
    insert.run("first-owner", "first-org", first.userId, "first");
    insert.run("second-owner", "second-org", second.userId, "second");
    db.query(`INSERT INTO oauth_tokens
      (hash, kind, client_id, member_id, org_id, scopes, expires_at, created_at, family)
      VALUES (?, 'access', 'independent-client', 'second-owner', 'second-org', 'board chat', ?, 1, 'independent')`).run(
      sha256(independent),
      Date.now() + 3_600_000,
    );
  },
});

afterAll(async () => {
  try {
    await server.stop();
  } finally {
    rmSync(root, { force: true, recursive: true });
  }
});

const readObject = (path: string) => JSON.parse(readFileSync(path, "utf8"));

const original = {
  theme: "dark",
  mcpServers: { other: { command: "unrelated", args: ["--keep"] } },
};
const originalBytes = JSON.stringify(original);

async function assertGuards(live: Booted, owner: Api) {
  expect(await owner.json("GET", statusPath)).toEqual({
    configPath,
    installed: false,
    linked: false,
  });
  expect((await api(live).call("GET", statusPath)).status).toBe(401);
  expect((await api(live, nonAdmin).call("GET", statusPath)).status).toBe(403);
  expect((await api(live, nonAdmin).call("POST", linkPath)).status).toBe(403);
  expect(
    (await owner.call("POST", linkPath, { headers: { origin: "https://example.test" } })).status,
  ).toBe(403);
  for (const method of ["POST", "DELETE"]) {
    const response = await api(live, stale).call(method, linkPath);
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "step_up_required" });
  }
  expect((await owner.call("POST", `${linkPath}?org=second`)).status).toBe(400);
  expect(existsSync(configPath)).toBe(false);

  expect((await owner.call("POST", linkPath)).status).toBe(200);
  expect(Object.keys(readObject(configPath).mcpServers)).toEqual(["harness"]);
  if (process.env.HARNESS_TARGET === "zig") expect(statSync(configPath).mode & 0o777).toBe(0o600);
  expect(existsSync(backupPath)).toBe(false);
  expect((await owner.call("DELETE", linkPath)).status).toBe(200);
  rmSync(dirname(configPath), { recursive: true });

  mkdirSync(dirname(configPath));
  writeFileSync(configPath, "{ broken");
  expect((await owner.call("POST", linkPath)).status).toBe(409);
  expect(readFileSync(configPath, "utf8")).toBe("{ broken");
  expect(existsSync(backupPath)).toBe(false);
  expect(await owner.json("GET", statusPath)).toEqual({
    configPath,
    installed: true,
    linked: false,
  });
}

async function refuseDesktopConfig(owner: Api, message: string) {
  expect(await owner.json("GET", statusPath)).toEqual({
    configPath,
    installed: true,
    linked: false,
  });
  for (const method of ["POST", "DELETE"]) {
    const response = await owner.call(method, linkPath);
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: message });
  }
}

async function checkForeignInstall(owner: Api, secretPath: string) {
  const unrelated = JSON.stringify({
    ...original,
    mcpServers: { harness: { command: "unrelated" } },
  });
  writeFileSync(configPath, unrelated);
  await refuseDesktopConfig(
    owner,
    "the Claude Desktop harness entry belongs to a different launcher or instance",
  );
  expect(readFileSync(configPath, "utf8")).toBe(unrelated);
  expect(existsSync(backupPath)).toBe(false);
  expect(readObject(secretPath)).toEqual({});
}

async function checkOwnership(db: Database, owner: Api, secretPath: string, token: string) {
  const written = readObject(configPath);
  const own = written.mcpServers.harness as { command: string; args: string[] };
  const saved = readFileSync(configPath, "utf8");
  const backup = readFileSync(backupPath, "utf8");
  const otherHome = [...own.args];
  otherHome[otherHome.length - 3] = join(root, "foreign-home");
  const invalidPort = [...own.args];
  invalidPort[invalidPort.length - 1] = "01";
  for (const args of [otherHome, invalidPort]) {
    const foreign = JSON.stringify({
      ...written,
      mcpServers: { ...written.mcpServers, harness: { ...own, args } },
    });
    writeFileSync(configPath, foreign);
    await refuseDesktopConfig(
      owner,
      "the Claude Desktop harness entry belongs to a different launcher or instance",
    );
    expect(readFileSync(configPath, "utf8")).toBe(foreign);
  }

  rmSync(configPath);
  const target = join(root, "elsewhere.json");
  writeFileSync(target, saved);
  symlinkSync(target, configPath, "file");
  await refuseDesktopConfig(owner, "the Claude Desktop config path is a symbolic link");
  expect(lstatSync(configPath).isSymbolicLink()).toBe(true);
  expect(readFileSync(target, "utf8")).toBe(saved);
  rmSync(target);
  await refuseDesktopConfig(owner, "the Claude Desktop config path is a symbolic link");
  expect(lstatSync(configPath).isSymbolicLink()).toBe(true);
  expect(existsSync(target)).toBe(false);
  expect(readFileSync(backupPath, "utf8")).toBe(backup);
  expect(readObject(secretPath)["desktop.token"]).toBe(token);
  expect(grant(db, token)).toMatchObject({ revoked_at: null });

  rmSync(configPath);
  writeFileSync(configPath, saved, { mode: 0o640 });
}

function setStoredPort(port: string): string {
  const config = readObject(configPath);
  const args = config.mcpServers.harness.args as string[];
  args[args.length - 1] = port;
  const bytes = JSON.stringify(config);
  writeFileSync(configPath, bytes);
  return bytes;
}

async function checkFailedRelink(db: Database, next: Api, secretPath: string, token: string) {
  const staleConfig = setStoredPort("1");
  expect(await next.json("GET", statusPath)).toMatchObject({ linked: false });
  db.exec(`CREATE TRIGGER fail_desktop_grant BEFORE INSERT ON oauth_tokens
      WHEN NEW.member_id = 'second-owner'
      BEGIN SELECT RAISE(ABORT, 'fixture grant failure'); END`);
  try {
    expect((await next.call("POST", `${linkPath}?org=second`)).status).toBe(500);
    expect(readFileSync(configPath, "utf8")).toBe(staleConfig);
    expect(readObject(secretPath)).toEqual({ "fixture.keep": "preserve", "desktop.token": token });
    expect(grant(db, token)).toMatchObject({ revoked_at: null });
    expect(
      db.query("SELECT COUNT(*) AS count FROM oauth_tokens WHERE revoked_at IS NULL").get(),
    ).toEqual({ count: 2 });
  } finally {
    db.exec("DROP TRIGGER fail_desktop_grant");
  }
}

async function install(owner: Api, secretPath: string): Promise<string> {
  writeFileSync(configPath, originalBytes);
  chmodSync(configPath, 0o640);
  writeFileSync(secretPath, JSON.stringify({ "fixture.keep": "preserve" }), { mode: 0o600 });

  const linked = await owner.json("POST", linkPath);
  expect(linked).toEqual({ configPath, linked: true, orgId: "first-org" });
  const tokenA: string = readObject(secretPath)["desktop.token"];
  expect(tokenA).toMatch(/^[a-zA-Z0-9_-]{43}$/);
  expect(JSON.stringify(linked)).not.toContain(tokenA);
  expect(readFileSync(configPath, "utf8")).not.toContain(tokenA);
  expect(readFileSync(backupPath, "utf8")).toBe(originalBytes);
  expect(statSync(configPath).mode & 0o777).toBe(0o640);
  if (process.env.HARNESS_TARGET === "zig") expect(statSync(backupPath).mode & 0o777).toBe(0o600);
  expect(statSync(secretPath).mode & 0o777).toBe(0o600);
  expect(await owner.json("GET", statusPath)).toEqual({
    configPath,
    installed: true,
    linked: true,
  });
  return tokenA;
}

function grant(db: Database, token: string) {
  return db
    .query(`SELECT t.member_id, t.org_id, t.scopes, t.revoked_at, c.name, c.redirect_uris
      FROM oauth_tokens t JOIN oauth_clients c ON c.id = t.client_id WHERE t.hash = ?`)
    .get(sha256(token));
}

function seedUnpublishedDesktopGrant(db: Database): string {
  const orphan = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
  db.query(`INSERT INTO oauth_tokens
      (hash, kind, client_id, member_id, org_id, scopes, expires_at, created_at, family)
      VALUES (?, 'access', 'old-desktop-client', 'second-owner', 'second-org',
              'board chat', ?, 1, ?)`).run(
    sha256(orphan),
    Date.now() + 3_600_000,
    crypto.randomUUID(),
  );
  return orphan;
}

async function checkAliasStatus(db: Database, live: Booted, owner: Api, secretPath: string) {
  const port = String(live.port);
  setStoredPort(port);
  const ownSecret = readFileSync(secretPath, "utf8");
  const orphan = seedUnpublishedDesktopGrant(db);
  writeFileSync(
    secretPath,
    JSON.stringify({ "fixture.keep": "preserve", "desktop.token": independent }),
  );
  expect(await owner.json("GET", statusPath)).toMatchObject({ linked: false });
  expect(grant(db, independent)).toMatchObject({ revoked_at: null });
  writeFileSync(secretPath, JSON.stringify({ "fixture.keep": "preserve" }));
  expect(await owner.json("GET", statusPath)).toMatchObject({ linked: false });
  writeFileSync(secretPath, ownSecret);
  expect(await owner.json("GET", statusPath)).toMatchObject({ linked: true });
  return orphan;
}

async function checkAcl(owner: Api, secretPath: string, token: string) {
  if (process.platform !== "darwin") return;
  const snapshot = readFileSync(configPath, "utf8");
  const permissionsBefore = statSync(configPath).mode;
  const apply = Bun.spawnSync(["/bin/chmod", "+a", "everyone allow read", configPath]);
  expect(apply.exitCode).toBe(0);
  try {
    await refuseDesktopConfig(
      owner,
      "the Claude Desktop config permissions or ownership cannot be safely preserved",
    );
    expect(readFileSync(configPath, "utf8")).toBe(snapshot);
    expect(statSync(configPath).mode).toBe(permissionsBefore);
    expect(readObject(secretPath)["desktop.token"]).toBe(token);
  } finally {
    const remove = Bun.spawnSync(["/bin/chmod", "-N", configPath]);
    expect(remove.exitCode).toBe(0);
  }
}

async function relink(
  db: Database,
  next: Api,
  secretPath: string,
  tokenA: string,
): Promise<string> {
  expect(grant(db, tokenA)).toEqual({
    member_id: "first-owner",
    org_id: "first-org",
    scopes: "board chat",
    revoked_at: null,
    name: "Claude Desktop (local)",
    redirect_uris: "[]",
  });
  expect(await next.json("POST", `${linkPath}?org=second`)).toEqual({
    configPath,
    linked: true,
    orgId: "second-org",
  });
  const tokenB: string = readObject(secretPath)["desktop.token"];
  expect(tokenB).not.toBe(tokenA);
  expect(grant(db, tokenA)).toMatchObject({ revoked_at: expect.any(Number) });
  expect(grant(db, tokenB)).toMatchObject({ org_id: "second-org", revoked_at: null });
  expect(grant(db, independent)).toMatchObject({ revoked_at: null });
  expect(readFileSync(backupPath, "utf8")).toBe(originalBytes);
  return tokenB;
}

async function checkStdio(live: Booted, db: Database) {
  const mcp = new Client({ name: "desktop-link-fixture", version: "1" });
  try {
    const written = readObject(configPath);
    expect(written.theme).toBe(original.theme);
    expect(written.mcpServers.other).toEqual(original.mcpServers.other);
    const entry = written.mcpServers.harness as { command: string; args: string[] };
    expect(existsSync(entry.command)).toBe(true);
    expect(entry.args.slice(-4)).toEqual(["--home", live.home, "--port", String(live.port)]);
    await mcp.connect(new StdioClientTransport(entry));
    const { tools } = await mcp.listTools();
    expect(tools.map((tool) => tool.name).sort()).toEqual([
      "board_list",
      "chat_channels",
      "chat_post",
      "chat_read",
      "task_comment",
      "task_create",
      "task_get",
      "task_move",
    ]);
    const result = await mcp.callTool({
      name: "chat_post",
      arguments: { channel: "second-chat", body: "Desktop wire fixture" },
    });
    expect(result.isError).toBeUndefined();
    expect(
      db.query("SELECT author_id FROM messages WHERE body = 'Desktop wire fixture'").get(),
    ).toEqual({ author_id: "second-owner" });
    expect(
      db
        .query(`SELECT agent FROM events
      WHERE source = 'remote_mcp' AND gen_ai_tool_name = 'chat_post'`)
        .get(),
    ).toEqual({ agent: "second-owner" });
  } finally {
    await mcp.close();
  }
}

async function unlink(db: Database, owner: Api, secretPath: string, tokenB: string) {
  if (process.env.HARNESS_TARGET === "zig") setStoredPort("1");
  const { command, args } = readObject(configPath).mcpServers.harness as {
    command: string;
    args: string[];
  };
  expect(await owner.json("DELETE", linkPath)).toEqual({ configPath, linked: false });
  expect(grant(db, tokenB)).toMatchObject({ revoked_at: expect.any(Number) });
  expect(grant(db, independent)).toMatchObject({ revoked_at: null });
  expect(readObject(secretPath)).toEqual({ "fixture.keep": "preserve" });
  expect(readObject(configPath)).toEqual(original);
  const unlinked = Bun.spawnSync([command, ...args], { stdin: "ignore" });
  expect(unlinked.exitCode).toBe(1);
  expect(unlinked.stdout.length).toBe(0);
  expect(await owner.json("DELETE", linkPath)).toEqual({ configPath, linked: false });

  expect((await owner.call("POST", linkPath)).status).toBe(200);
  const tokenC: string = readObject(secretPath)["desktop.token"];
  writeFileSync(configPath, JSON.stringify({ mcpServers: [] }));
  expect((await owner.call("DELETE", linkPath)).status).toBe(409);
  expect(grant(db, tokenC)).toMatchObject({ revoked_at: expect.any(Number) });
  expect(readObject(secretPath)).toEqual({ "fixture.keep": "preserve" });
  expect(readObject(configPath)).toEqual({ mcpServers: [] });
}

test(`${title} links, rotates and revokes the scoped desktop grant`, async () => {
  const live = await server.get();
  const owner = api(live, first);
  const secretPath = join(live.home, "secrets.json");
  await assertGuards(live, owner);
  const native = process.env.HARNESS_TARGET === "zig";
  if (native) await checkForeignInstall(owner, secretPath);
  const tokenA = await install(owner, secretPath);

  const db = openSeedDb(join(live.home, "harness.db"));
  try {
    const next = api(live, second);
    if (native) {
      await checkOwnership(db, owner, secretPath, tokenA);
      await checkAcl(owner, secretPath, tokenA);
      await checkFailedRelink(db, next, secretPath, tokenA);
    }
    const unpublishedBeforeRelink = native ? seedUnpublishedDesktopGrant(db) : undefined;
    const tokenB = await relink(db, next, secretPath, tokenA);
    if (unpublishedBeforeRelink) {
      expect(grant(db, unpublishedBeforeRelink)).toMatchObject({ revoked_at: expect.any(Number) });
    }
    await checkStdio(live, db);
    const unpublishedBeforeUnlink = native
      ? await checkAliasStatus(db, live, owner, secretPath)
      : undefined;
    await unlink(db, owner, secretPath, tokenB);
    if (unpublishedBeforeUnlink) {
      expect(grant(db, unpublishedBeforeUnlink)).toMatchObject({ revoked_at: expect.any(Number) });
    }
  } finally {
    db.close();
  }
});
