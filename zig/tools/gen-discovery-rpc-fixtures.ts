import { Client } from "../../code/node_modules/@modelcontextprotocol/sdk/dist/esm/client/index.js";
import { InMemoryTransport } from "../../code/node_modules/@modelcontextprotocol/sdk/dist/esm/inMemory.js";
import { buildProgressiveServer } from "../../code/src/server/features/mcp/progressive";

const catalog = (await Bun.file("contract/mcp-tools.json").json()) as Record<string, unknown>[];
let delegated: { name: string; arguments: Record<string, unknown> } | undefined;
const inner = {
  listTools: async () => ({
    tools: catalog.map(({ name, description, inputSchema, execution }) => ({
      name,
      description,
      inputSchema,
      execution,
    })),
  }),
  callTool: async (request: { name: string; arguments: Record<string, unknown> }) => {
    delegated = request;
    return { content: [{ type: "text", text: "delegated" }] };
  },
} as unknown as Client;
const server = buildProgressiveServer(
  inner,
  "/unused-harness-discovery-fixture",
  new Set(catalog.map(({ name }) => String(name))),
);
const client = new Client({ name: "discovery-fixture", version: "1" });
const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
const cases: { name: string; arguments?: Record<string, unknown> }[] = [];

function numericBits(value: unknown, path: string[] = []): { path: string[]; bits: string }[] {
  if (typeof value === "number") {
    const bytes = Buffer.alloc(8);
    bytes.writeDoubleBE(value);
    return [{ path, bits: bytes.toString("hex") }];
  }
  if (value !== null && typeof value === "object") {
    return Object.entries(value).flatMap(([key, child]) => numericBits(child, [...path, key]));
  }
  return [];
}

for (const name of ["search_tools", "describe_tool", "call_tool"]) {
  cases.push({ name });
  cases.push({ name, arguments: {} });
}
for (const query of [
  null,
  1,
  [],
  {},
  "",
  " \u00a0\u3000\uFEFF ",
  " task ",
  "+++",
  "😀".repeat(256),
  "😀".repeat(257),
  "a".repeat(257),
]) {
  cases.push({ name: "search_tools", arguments: { query, ignored: true } });
}
for (const name of [
  null,
  1,
  "",
  "report",
  "Report",
  "external_tool",
  "a".repeat(128),
  "a".repeat(129),
  "😀".repeat(128),
  "😀".repeat(129),
]) {
  cases.push({ name: "describe_tool", arguments: { name } });
}
for (const arguments_json of [
  null,
  1,
  "{",
  "[]",
  "null",
  "1",
  '"text"',
  '{"text":"ok"}',
  '{"text":"first","text":"last"}',
  '{"nested":{"list":[1,true,null]},"unicode":"𐐀"}',
  '{"value":9007199254740993}',
  '{"value":-9007199254740993}',
  '{"value":9223372036854775807}',
  '{"value":-9223372036854775809}',
  '{"value":1.25e3}',
  '{"value":1e9999}',
  '{"value":-1e9999}',
  '{"value":-0,"nested":[-0,1e-9999,5e-324]}',
]) {
  cases.push({ name: "call_tool", arguments: { name: "report", arguments_json } });
}
for (const name of [null, 1, "", "Report", "external_tool", "a".repeat(129)]) {
  cases.push({ name: "call_tool", arguments: { name, arguments_json: "{}" } });
}
cases.push({ name: "call_tool", arguments: { name: 7, arguments_json: false } });
try {
  await server.connect(serverTransport);
  await client.connect(clientTransport);
  await Bun.write(
    "zig/src/mcp/discovery_catalog.json",
    `${JSON.stringify({ instructions: client.getInstructions(), tools: (await client.listTools()).tools }, null, 2)}\n`,
  );
  const fixtures = [];
  for (const request of cases) {
    delegated = undefined;
    const reply = await client.callTool(request);
    fixtures.push({
      request,
      reply,
      delegated,
      delegated_json: delegated && JSON.stringify(delegated.arguments),
      delegated_numbers: delegated && numericBits(delegated.arguments),
    });
  }
  await Bun.write(
    "zig/src/mcp/discovery_rpc_fixtures.json",
    `${JSON.stringify(fixtures, null, 2)}\n`,
  );
  console.log(JSON.stringify({ bun: Bun.version, fixtures: fixtures.length }));
} finally {
  await client.close();
  await server.close();
}
