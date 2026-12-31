import { afterEach, beforeEach, expect, test } from "bun:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { HARNESS_TOOL_NAMES } from "../../../shared/harness-tools";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { mintRunToken, revokeRunTokens } from "./api";
import { listen, tokenFor, world } from "./test-kit";

let server: ReturnType<typeof Bun.serve>;
let token: string;
let db: ReturnType<typeof openDb>;
const reports: [string, string][] = [];

beforeEach(async () => {
  db = openDb(":memory:");
  migrate(db, migrations);
  token = mintRunToken(db, "run-7", ["report"]);
  reports.length = 0;
  server = await listen(db, "/h", (runId, text) => reports.push([runId, text]));
});
afterEach(() => {
  server.stop(true);
});

async function connect(headers: Record<string, string>, path = "/mcp"): Promise<Client> {
  const client = new Client({ name: "test", version: "0" });
  await client.connect(
    new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${server.port}${path}`), {
      requestInit: { headers },
    }),
  );
  return client;
}

test("no token gives 401", async () => {
  const res = await fetch(`http://127.0.0.1:${server.port}/`, { method: "POST" });
  expect(res.status).toBe(401);
  const wrong = await fetch(`http://127.0.0.1:${server.port}/`, {
    method: "POST",
    headers: { authorization: "Bearer nope" },
  });
  expect(wrong.status).toBe(401);
});

test("bad Host gives 403", async () => {
  const res = await fetch(`http://127.0.0.1:${server.port}/`, {
    method: "POST",
    headers: { host: "evil.example:80", authorization: `Bearer ${token}` },
  });
  expect(res.status).toBe(403);
});

test("binds the advertised IPv4 port exclusively", () => {
  if (server.port === undefined) throw new Error("MCP fixture has no TCP port");
  let error: unknown;
  let competing: ReturnType<typeof Bun.serve> | undefined;
  try {
    competing = Bun.serve({
      hostname: "127.0.0.1",
      port: server.port,
      fetch: () => new Response(),
    });
  } catch (caught) {
    error = caught;
  }
  competing?.stop(true);
  expect((error as NodeJS.ErrnoException | undefined)?.code).toBe("EADDRINUSE");
});

test("whoami returns runId", async () => {
  const client = await connect({ authorization: `Bearer ${token}` });
  const result = await client.callTool({ name: "whoami", arguments: {} });
  const content = result.content as { type: string; text: string }[];
  expect(JSON.parse(content[0]?.text ?? "")).toEqual({ runId: "run-7", scopes: ["report"] });
  await client.close();
});

test("report calls onReport and rejects oversize text", async () => {
  const client = await connect({ authorization: `Bearer ${token}` });
  await client.callTool({ name: "report", arguments: { text: "halfway" } });
  expect(reports).toEqual([["run-7", "halfway"]]);
  const big = await client.callTool({ name: "report", arguments: { text: "x".repeat(4001) } });
  expect(big.isError).toBe(true);
  expect(reports).toHaveLength(1);
  await client.close();
});

test("token without report scope cannot report", async () => {
  const client = await connect({
    authorization: `Bearer ${mintRunToken(db, "run-8", ["guard_hook"])}`,
  });
  const result = await client.callTool({ name: "report", arguments: { text: "hi" } });
  expect(result.isError).toBe(true);
  expect(reports).toHaveLength(0);
  await client.close();
});

test("revoked token gets 401 over http", async () => {
  revokeRunTokens(db, "run-7");
  const res = await fetch(`http://127.0.0.1:${server.port}/`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}` },
  });
  expect(res.status).toBe(401);
});

test("GET and DELETE get 405", async () => {
  for (const method of ["GET", "DELETE"]) {
    const res = await fetch(`http://127.0.0.1:${server.port}/`, {
      method,
      headers: { authorization: `Bearer ${token}` },
    });
    expect(res.status).toBe(405);
  }
});

const PROGRESSIVE_PATH = "/mcp?discovery=progressive";
const firstText = (reply: Awaited<ReturnType<Client["callTool"]>>) =>
  (reply.content as { text: string }[])[0]?.text ?? "";

test("progressive discovery keeps only search metadata at startup and describes one selected tool", async () => {
  const orgs = world(db);
  const member = orgs.agent(orgs.a.id, "search-agent");
  const headers = { authorization: `Bearer ${tokenFor(db, member.id, orgs.a.id)}` };
  const unauthenticated = await fetch(`http://127.0.0.1:${server.port}${PROGRESSIVE_PATH}`, {
    method: "POST",
  });
  expect(unauthenticated.status).toBe(401);

  const legacy = await connect(headers);
  const discovery = await connect(headers, PROGRESSIVE_PATH);

  try {
    const names = (await legacy.listTools()).tools.map(({ name }) => name);
    expect(names).toContain("task_get");
    expect(
      names.every((name) =>
        HARNESS_TOOL_NAMES.includes(name as (typeof HARNESS_TOOL_NAMES)[number]),
      ),
    ).toBe(true);
    expect((await discovery.listTools()).tools.map(({ name }) => name).sort()).toEqual([
      "call_tool",
      "describe_tool",
      "read_skill",
      "search_skills",
      "search_tools",
    ]);
    expect(discovery.getInstructions()).toContain("search_tools");

    const listed = await discovery.callTool({ name: "search_tools", arguments: { query: "task" } });
    const matches = JSON.parse(firstText(listed)) as { name: string; description: string }[];
    expect(matches).toHaveLength(8);
    expect(matches.map(({ name }) => name)).toContain("task_get");
    for (const match of matches) expect(Object.keys(match).sort()).toEqual(["description", "name"]);

    const described = await discovery.callTool({
      name: "describe_tool",
      arguments: { name: "report" },
    });
    expect(JSON.parse(firstText(described))).toEqual(
      (await legacy.listTools()).tools.find(({ name }) => name === "report"),
    );

    expect(
      (
        await discovery.callTool({
          name: "describe_tool",
          arguments: { name: "Report" },
        })
      ).isError,
    ).toBe(true);
  } finally {
    await Promise.all([legacy.close(), discovery.close()]);
  }
});

test("progressive calls keep the selected tool's validation and scope", async () => {
  const discovery = await connect({ authorization: `Bearer ${token}` }, PROGRESSIVE_PATH);
  const restrictedToken = mintRunToken(db, "run-8", ["guard_hook"]);
  const restricted = await connect(
    { authorization: `Bearer ${restrictedToken}` },
    PROGRESSIVE_PATH,
  );
  try {
    const report = (client: Client, args: string) =>
      client.callTool({
        name: "call_tool",
        arguments: { name: "report", arguments_json: args },
      });
    expect(firstText(await report(discovery, '{"text":"through discovery"}'))).toBe("ok");
    expect(reports).toEqual([["run-7", "through discovery"]]);
    expect(
      JSON.parse(
        firstText(
          await restricted.callTool({ name: "search_tools", arguments: { query: "report" } }),
        ),
      ),
    ).toEqual([]);
    expect(
      (await restricted.callTool({ name: "describe_tool", arguments: { name: "report" } })).isError,
    ).toBe(true);
    const denied = await report(restricted, '{"text":"out of scope"}');
    expect(denied.isError).toBe(true);
    expect(firstText(denied)).toBe("token lacks report scope");
    const invalid = await report(discovery, '{"text":42}');
    expect(invalid.isError).toBe(true);
    expect(firstText(invalid)).toContain("Input validation error");
    expect((await report(discovery, "[]")).isError).toBe(true);

    const unknown = await discovery.callTool({
      name: "call_tool",
      arguments: { name: "Report", arguments_json: "{}" },
    });
    expect(unknown.isError).toBe(true);
    expect(firstText(unknown)).toBe("Unknown Harness tool: Report");
    const external = await discovery.callTool({
      name: "call_tool",
      arguments: { name: "mcp.other.report", arguments_json: "{}" },
    });
    expect(external.isError).toBe(true);
    expect(firstText(external)).toBe("Unknown Harness tool: mcp.other.report");
    expect(reports).toEqual([["run-7", "through discovery"]]);
  } finally {
    await Promise.all([discovery.close(), restricted.close()]);
  }
});

test("progressive calls keep the run's org when looking up a task by ID", async () => {
  const orgs = world(db);
  const connectMember = (orgId: string, handle: string) => {
    const member = orgs.agent(orgId, handle);
    const token = tokenFor(db, member.id, orgId, ["board"]);
    return connect({ authorization: `Bearer ${token}` }, PROGRESSIVE_PATH);
  };
  const owner = await connectMember(orgs.a.id, "owner-agent");
  const outsider = await connectMember(orgs.b.id, "outsider-agent");
  const run = (client: Client, name: string, args: Record<string, unknown>) =>
    client.callTool({
      name: "call_tool",
      arguments: { name, arguments_json: JSON.stringify(args) },
    });

  try {
    const created = await run(owner, "task_create", { project: "web", title: "owner task" });
    const { id } = JSON.parse(firstText(created)) as { id: string };
    expect(JSON.parse(firstText(await run(owner, "task_get", { task: id })))).toMatchObject({
      id,
      title: "owner task",
    });
    const denied = await run(outsider, "task_get", { task: id });
    expect(denied.isError).toBe(true);
    expect(firstText(denied)).toBe(`task not found: ${id}`);
  } finally {
    await Promise.all([owner.close(), outsider.close()]);
  }
});

test("tools/list only exposes tools allowed by the token scope", async () => {
  const client = await connect({ authorization: `Bearer ${token}` });
  const { tools } = await client.listTools();
  expect(tools.map((t) => t.name).sort()).toEqual(["report", "whoami"]);
  await client.close();

  const memClient = await connect({
    authorization: `Bearer ${mintRunToken(db, "run-9", ["report", "memory"])}`,
  });
  const memTools = await memClient.listTools();
  expect(memTools.tools.map((t) => t.name).sort()).toEqual(["report", "whoami"]);
  await memClient.close();
});

test("batched tools/list keeps token visibility and the ping reply", async () => {
  const response = await fetch(`http://127.0.0.1:${server.port}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      accept: "application/json, text/event-stream",
      "content-type": "application/json",
    },
    body: JSON.stringify([
      { jsonrpc: "2.0", id: 1, method: "ping" },
      { jsonrpc: "2.0", id: 2, method: "tools/list" },
    ]),
  });
  const replies = (await response.json()) as {
    id: number;
    result: { tools?: { name: string }[] };
  }[];
  expect(replies.find((reply) => reply.id === 1)?.result).toEqual({});
  const listed = replies.find((reply) => reply.id === 2)?.result.tools;
  expect(listed?.map((tool) => tool.name).sort()).toEqual(["report", "whoami"]);
});
