import "../../test-support/no-git-env";
import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { startMemory } from "../memory/api";
import { call, type Db, listen, tokenFor, type World, world } from "./test-kit";

let db: Db;
let home: string;
let stop: (() => Promise<void>) | undefined;
let server: ReturnType<typeof Bun.serve> | undefined;
let w: World;

beforeEach(async () => {
  db = openDb(":memory:");
  migrate(db, migrations);
  home = mkdtempSync(join(tmpdir(), "harness-memtool-"));
  w = world(db);
});
afterEach(async () => {
  server?.stop(true);
  await stop?.();
  rmSync(home, { recursive: true, force: true });
  server = undefined;
  stop = undefined;
});

async function startServer(): Promise<ReturnType<typeof Bun.serve>> {
  stop = startMemory(db, { home });
  server = await listen(db, home);
  return server;
}

const tokenOf = (memberId: string, orgId: string): string =>
  tokenFor(db, memberId, orgId, ["report", "guard_hook", "memory"]);

test("a viewer-role agent reads memory but every write is forbidden", async () => {
  const server = await startServer();
  const dev = w.agent(w.a.id, "dev");
  const mem = (args: Record<string, unknown>) =>
    call(server, tokenOf(dev.id, w.a.id), "memory", args);
  await mem({ action: "create", path: "/memories/org/a.md", file_text: "# A\nx" });
  db.run("UPDATE members SET role = 'viewer' WHERE id = ?", [dev.id]);
  const denied = await mem({ action: "create", path: "/memories/agent/b.md", file_text: "# B" });
  expect(denied).toEqual({ isError: true, text: "you are not allowed to do that here" });
  expect((await mem({ action: "delete", path: "/memories/org/a.md" })).isError).toBe(true);
  expect((await mem({ action: "view", path: "/memories/org/a.md" })).text).toContain("# A");
});

test("view lists an old nested folder under newer notes, and matches the folder name literally", async () => {
  const dev = w.agent(w.a.id, "dev");
  let server: ReturnType<typeof Bun.serve>;
  const mem = (args: Record<string, unknown>) =>
    call(server, tokenOf(dev.id, w.a.id), "memory", args);
  const orgDir = join(home, "memory", "orgs", w.a.id, "org");
  mkdirSync(orgDir, { recursive: true, mode: 0o700 });
  mkdirSync(join(orgDir, "old_dir"), { recursive: true, mode: 0o700 });
  mkdirSync(join(orgDir, "oldxdir"), { recursive: true, mode: 0o700 });
  const oldTime = Date.now() - 200_000;
  const writeNote = (file: string, title: string, updated: number): void => {
    const time = JSON.stringify(new Date(updated).toISOString());
    writeFileSync(file, `---\nupdated: ${time}\n---\n\n# ${title}\nx\n`, { mode: 0o600 });
  };
  writeNote(join(orgDir, "old_dir/n.md"), "Old", oldTime);
  writeNote(join(orgDir, "oldxdir/m.md"), "Other", oldTime);
  for (let i = 0; i < 101; i++) {
    writeNote(join(orgDir, `new${i}.md`), `New ${i}`, oldTime + (i + 1) * 1_000);
  }
  server = await startServer();
  const listed = await mem({ action: "view", path: "/memories/org/old_dir" });
  expect(listed.isError).toBe(false);
  expect(listed.text).toContain("/memories/org/old_dir/n.md");
  expect(listed.text).not.toContain("oldxdir");
});

test("progressive calls preserve long markdown accepted by the memory tool", async () => {
  const server = await startServer();
  const token = tokenOf(w.agent(w.a.id, "dev").id, w.a.id);
  const client = new Client({ name: "test", version: "0" });
  await client.connect(
    new StreamableHTTPClientTransport(
      new URL(`http://127.0.0.1:${server.port}/mcp?discovery=progressive`),
      { requestInit: { headers: { authorization: `Bearer ${token}` } } },
    ),
  );

  const path = "/memories/org/deploy.md";
  const line = "Check that the deployment reports success. ".repeat(1_600);
  try {
    const reply = await client.callTool({
      name: "call_tool",
      arguments: {
        name: "memory",
        arguments_json: JSON.stringify({
          action: "create",
          path,
          file_text: `# Deploy\n${line}\nEnd.\n`,
        }),
      },
    });
    expect(reply.isError).not.toBe(true);
    expect(await call(server, token, "memory", { action: "view", path })).toEqual({
      isError: false,
      text: `     1\t# Deploy\n     2\t${line}\n     3\tEnd.\n     4\t`,
    });
  } finally {
    await client.close();
  }
});
