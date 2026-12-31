import type { Database } from "bun:sqlite";
import { afterAll, expect, test } from "bun:test";
import { mkdir, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { lazyBoot } from "../kit/server";

const tokens = {} as Record<"report" | "restricted", string>;

function seedToken(db: Database, run: string, scopes: string[]): string {
  const token = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
  db.query("INSERT INTO run_tokens (hash, run_id, scopes, created_at) VALUES (?, ?, ?, ?)").run(
    new Bun.CryptoHasher("sha256").update(token).digest("hex"),
    run,
    JSON.stringify(scopes),
    Date.now(),
  );
  return token;
}

const lazy = lazyBoot({
  seed: (db) => {
    tokens.report = seedToken(db, "discovery-report", ["report"]);
    tokens.restricted = seedToken(db, "discovery-restricted", ["guard_hook"]);
  },
});
afterAll(() => lazy.stop());

async function connect(token: string, query = ""): Promise<Client> {
  const server = await lazy.get();
  const client = new Client({ name: "discovery-conformance", version: "1" });
  await client.connect(
    new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${server.port}/mcp${query}`), {
      requestInit: { headers: { authorization: `Bearer ${token}` } },
    }),
  );
  return client;
}

function firstText(reply: Awaited<ReturnType<Client["callTool"]>>): string {
  return (reply.content as { type: string; text: string }[])[0]?.text ?? "";
}

test("C2-mcp-discovery: exact selection, startup metadata and schema projection [phase:2] [slice:mcp]", async () => {
  const server = await lazy.get();
  const unauthorized = await fetch(`${server.base}/mcp?discovery=progressive`, { method: "POST" });
  expect(unauthorized.status).toBe(401);
  const legacy = await connect(tokens.report);
  const wrongMode = await connect(tokens.report, "?discovery=Progressive");
  const discovery = await connect(tokens.report, "?discovery=progressive");
  try {
    const full = await legacy.listTools();
    expect(full.tools.map(({ name }) => name).sort()).toEqual(["report", "whoami"]);
    expect((await wrongMode.listTools()).tools).toEqual(full.tools);
    expect((await discovery.listTools()).tools.map(({ name }) => name).sort()).toEqual([
      "call_tool",
      "describe_tool",
      "read_skill",
      "search_skills",
      "search_tools",
    ]);
    expect(discovery.getInstructions()).toContain("search_tools");
    const matches = JSON.parse(
      firstText(await discovery.callTool({ name: "search_tools", arguments: { query: "task" } })),
    ) as { name: string; description: string }[];
    expect(matches).toEqual([]);
    expect(
      (await discovery.callTool({ name: "describe_tool", arguments: { name: "task_get" } }))
        .isError,
    ).toBe(true);
    expect(
      JSON.parse(
        firstText(
          await discovery.callTool({ name: "describe_tool", arguments: { name: "report" } }),
        ),
      ),
    ).toEqual(full.tools.find(({ name }) => name === "report"));
  } finally {
    await Promise.all([legacy.close(), wrongMode.close(), discovery.close()]);
  }
});

test("C2-mcp-discovery: delegation retains validation, scopes and exact names [phase:2] [slice:mcp]", async () => {
  const discovery = await connect(tokens.report, "?discovery=progressive");
  const restricted = await connect(tokens.restricted, "?discovery=progressive");
  try {
    const report = await discovery.callTool({
      name: "call_tool",
      arguments: { name: "report", arguments_json: '{"text":"discovery report"}' },
    });
    expect(firstText(report)).toBe("ok");
    const denied = await restricted.callTool({
      name: "call_tool",
      arguments: { name: "report", arguments_json: '{"text":"denied"}' },
    });
    expect(denied.isError).toBe(true);
    expect(firstText(denied)).toBe("token lacks report scope");
    for (const arguments_json of ["{", "[]", "null", "1", '"text"']) {
      const invalid = await discovery.callTool({
        name: "call_tool",
        arguments: { name: "report", arguments_json },
      });
      expect(invalid.isError).toBe(true);
      expect(firstText(invalid)).toBe("arguments_json must be a JSON object");
    }
    for (const name of ["Report", "external_tool"]) {
      const unknown = await discovery.callTool({ name: "describe_tool", arguments: { name } });
      expect(unknown.isError).toBe(true);
      expect(firstText(unknown)).toBe(`Unknown Harness tool: ${name}`);
    }
  } finally {
    await Promise.all([discovery.close(), restricted.close()]);
  }
});

test("C2-mcp-discovery: installed YAML metadata search, body isolation and symlink refusal [phase:2] [slice:mcp]", async () => {
  const server = await lazy.get();
  const directory = join(server.home, "skills", "release-guide");
  await mkdir(directory, { recursive: true });
  const body = "\uFEFF# Release guide\nPrivate-body-token.\n";
  await writeFile(
    join(directory, "SKILL.md"),
    `---\nname: release-guide\ndescription: >\n  Release checklist\nkeywords: [deploy]\n---\n${body}`,
  );
  await mkdir(join(server.home, "outside"));
  await writeFile(
    join(server.home, "outside", "SKILL.md"),
    "---\nname: outside\ndescription: deploy\n---\nOutside body",
  );
  await symlink(join(server.home, "outside"), join(server.home, "skills", "outside"));
  const discovery = await connect(tokens.report, "?discovery=progressive");
  try {
    const search = (query: string) =>
      discovery.callTool({ name: "search_skills", arguments: { query } });
    expect(JSON.parse(firstText(await search("deploy")))).toEqual([
      { name: "release-guide", description: "Release checklist" },
    ]);
    expect(JSON.parse(firstText(await search("Private-body-token")))).toEqual([]);
    expect(
      firstText(
        await discovery.callTool({ name: "read_skill", arguments: { name: "release-guide" } }),
      ),
    ).toBe(body);
    const outside = await discovery.callTool({
      name: "read_skill",
      arguments: { name: "outside" },
    });
    expect(outside.isError).toBe(true);
    expect(firstText(outside)).toBe("Skill not found");
  } finally {
    await discovery.close();
  }
});
