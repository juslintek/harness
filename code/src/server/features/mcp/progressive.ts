import type { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import {
  type CallToolResult,
  CallToolResultSchema,
  type Tool,
} from "@modelcontextprotocol/sdk/types.js";
import { z } from "zod";
import { HARNESS_DISCOVERY_INSTRUCTIONS, HARNESS_TOOL_NAMES } from "../../../shared/harness-tools";
import { registerSkillDiscovery } from "./skill-discovery";

const TOOLS = new Set<string>(HARNESS_TOOL_NAMES);
const MAX_MATCHES = 8;
const name = z.string().min(1).max(128);

function reply(value: unknown) {
  return { content: [{ type: "text" as const, text: JSON.stringify(value) }] };
}

function error(text: string) {
  return { isError: true, content: [{ type: "text" as const, text }] };
}

function matchTools(tools: Tool[], query: string) {
  const keywords = [...new Set(query.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [])];
  return tools
    .filter((tool) => TOOLS.has(tool.name))
    .map(({ name, description = "" }) => {
      const label = name.toLowerCase();
      const summary = description.toLowerCase();
      const score = keywords.reduce(
        (total, keyword) =>
          total + (label.includes(keyword) ? 2 : Number(summary.includes(keyword))),
        0,
      );
      return { name, description, score };
    })
    .filter(({ score }) => score > 0)
    .sort((a, b) => b.score - a.score || a.name.localeCompare(b.name))
    .slice(0, MAX_MATCHES)
    .map(({ name, description }) => ({ name, description }));
}

export function buildProgressiveServer(
  client: Client,
  harnessHome: string,
  visible: ReadonlySet<string>,
): McpServer {
  const server = new McpServer(
    { name: "harness", version: "1.0.0" },
    {
      instructions: HARNESS_DISCOVERY_INSTRUCTIONS,
    },
  );

  server.registerTool(
    "search_tools",
    {
      description: "Find Harness tools by keyword. Returns names and descriptions.",
      inputSchema: { query: z.string().trim().min(1).max(256) },
    },
    async ({ query }, { signal }) => {
      const { tools } = await client.listTools(undefined, { signal });
      return reply(
        matchTools(
          tools.filter((tool) => visible.has(tool.name)),
          query,
        ),
      );
    },
  );

  server.registerTool(
    "describe_tool",
    {
      description: "Return the input schema for one Harness tool by exact name.",
      inputSchema: { name },
    },
    async ({ name }, { signal }) => {
      const { tools } = await client.listTools(undefined, { signal });
      const tool = tools.find((tool) => visible.has(name) && TOOLS.has(name) && tool.name === name);
      return tool ? reply(tool) : error(`Unknown Harness tool: ${name}`);
    },
  );

  server.registerTool(
    "call_tool",
    {
      description: "Call a Harness tool by exact name with arguments from its input schema.",
      inputSchema: { name, arguments_json: z.string() },
    },
    async ({ name, arguments_json }, { signal }) => {
      if (!TOOLS.has(name)) return error(`Unknown Harness tool: ${name}`);
      let args: unknown;
      try {
        args = JSON.parse(arguments_json);
      } catch {
        return error("arguments_json must be a JSON object");
      }
      if (args === null || typeof args !== "object" || Array.isArray(args)) {
        return error("arguments_json must be a JSON object");
      }
      return (await client.callTool(
        { name, arguments: args as Record<string, unknown> },
        CallToolResultSchema,
        { signal },
      )) as CallToolResult;
    },
  );

  registerSkillDiscovery(server, harnessHome);
  return server;
}
