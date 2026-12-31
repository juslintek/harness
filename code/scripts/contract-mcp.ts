import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { populateTools } from "../src/server/features/mcp/server";
import { registerApprovalTools } from "../src/server/features/mcp/tools-approvals";
import { registerBoardTools } from "../src/server/features/mcp/tools-board";
import { registerChatTools } from "../src/server/features/mcp/tools-chat";
import { registerHiringTools } from "../src/server/features/mcp/tools-hiring";
import type { ToolEnv } from "../src/server/features/mcp/tools-kit";
import { registerLessonTools } from "../src/server/features/mcp/tools-lessons";
import { registerManagerTools } from "../src/server/features/mcp/tools-manager";
import { registerMemoryTools } from "../src/server/features/mcp/tools-memory";
import { registerPoliciesTools } from "../src/server/features/mcp/tools-policies";
import { registerProfilesTools } from "../src/server/features/mcp/tools-profiles";
import { registerTrackingTools } from "../src/server/features/mcp/tools-tracking";
import { bootApi } from "../src/server/test-support/api-kit";
import { byText, pretty } from "./contract-lib";

const TOOL_REGISTRARS = [
  registerApprovalTools,
  registerBoardTools,
  registerChatTools,
  registerHiringTools,
  registerLessonTools,
  registerManagerTools,
  registerMemoryTools,
  registerPoliciesTools,
  registerProfilesTools,
  registerTrackingTools,
];

// Each tool checks its scope first thing, so calling the callback with a scope-less identity
// makes it name the scope it needs, without any tool input.
async function toolScopes(): Promise<Map<string, string>> {
  const scopes = new Map<string, string>();
  const env = {
    db: bootApi().db,
    harnessHome: "/unused",
    tracking: {},
    identity: { runId: "r", scopes: [], memberId: "m", orgId: "o", candidateId: null },
  } as unknown as ToolEnv;
  for (const register of TOOL_REGISTRARS) {
    const server = {
      registerTool: (name: string, _config: unknown, run: (args: object) => Promise<unknown>) => {
        const pending = run({}).then((result) => {
          const text = (result as { content: { text: string }[] }).content[0]?.text ?? "";
          const scope = /^token lacks (\w+) scope$/.exec(text)?.[1];
          if (!scope) throw new Error(`tool ${name} did not report a scope: ${text}`);
          scopes.set(name, scope);
        });
        pendings.push(pending);
      },
    };
    const pendings: Promise<void>[] = [];
    register(server as never, env);
    await Promise.all(pendings);
  }
  return scopes;
}

async function listTools() {
  const server = new McpServer({ name: "harness", version: "1.0.0" });
  populateTools(
    server,
    bootApi().db,
    { runId: "dump-run", scopes: [], memberId: null, orgId: null, candidateId: null },
    { onReport: () => {}, harnessHome: "/unused", tracking: {} as never },
    new Set(),
  );
  const client = new Client({ name: "contract", version: "1" });
  const [reader, writer] = InMemoryTransport.createLinkedPair();
  try {
    await server.connect(writer);
    await client.connect(reader);
    return await client.listTools();
  } finally {
    await client.close();
    await server.close();
  }
}

export async function mcpTools(): Promise<string> {
  const [{ tools }, scopes] = await Promise.all([listTools(), toolScopes()]);
  const inline: Record<string, string | null> = { whoami: null, report: "report" };
  return pretty(
    tools
      .map((tool) => {
        const scope = tool.name in inline ? inline[tool.name] : scopes.get(tool.name);
        if (scope === undefined) throw new Error(`no scope known for MCP tool ${tool.name}`);
        return { ...tool, scope };
      })
      .sort((a, b) => byText(a.name, b.name)),
  );
}
