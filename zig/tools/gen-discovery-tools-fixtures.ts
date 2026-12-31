import { HARNESS_TOOL_NAMES } from "../../code/src/shared/harness-tools";

const reference = await Bun.file("code/src/server/features/mcp/progressive.ts").text();
const start = reference.indexOf("function matchTools(");
const end = reference.indexOf("\nexport function buildProgressiveServer", start);
if (start < 0 || end < 0) throw new Error("progressive matcher reference changed");
const source = new Bun.Transpiler({ loader: "ts" }).transformSync(reference.slice(start, end));
const match = new Function("TOOLS", "MAX_MATCHES", `${source}; return matchTools;`)(
  new Set(HARNESS_TOOL_NAMES),
  8,
) as (
  tools: { name: string; description: string }[],
  query: string,
) => { name: string; description: string }[];
const catalog = (await Bun.file("contract/mcp-tools.json").json()) as {
  name: string;
  description: string;
}[];
const queries = new Set([
  "",
  "+++",
  "BOARD board !! board",
  "chat DM",
  "approve decide",
  "İ AΣ\u0301A 𐐀",
  "memory ١ policy",
  "private\uE000scope",
]);
for (const tool of catalog) {
  queries.add(tool.name);
  for (const word of tool.description.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []) {
    queries.add(word);
  }
}
const fixtures = [...queries].map((query) => ({
  query,
  names: match(catalog, query).map((tool) => tool.name),
}));
await Bun.write(
  "zig/src/mcp/discovery_tools_fixtures.json",
  `${JSON.stringify(fixtures, null, 2)}\n`,
);
console.log(JSON.stringify({ bun: Bun.version, fixtures: fixtures.length }));
