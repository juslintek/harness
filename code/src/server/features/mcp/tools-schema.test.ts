import { afterEach, beforeEach, expect, test } from "bun:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { addAgentMember, createOrg, createPosition } from "../orgs/api";
import { mcpHandler, mintRunToken } from "./api";
import { trackingPort } from "./test-kit";

let server: ReturnType<typeof Bun.serve>;
let db: ReturnType<typeof openDb>;
let managerToken: string;
let candidateToken: string;

function seedTokens(database: ReturnType<typeof openDb>): { manager: string; candidate: string } {
  const org = createOrg(database, {
    name: "Org",
    slug: "org",
    ownerUserId: "u1",
    ownerName: "Owner",
    ownerHandle: "owner",
  });
  const lead = addAgentMember(database, org.id, {
    agentId: "fake",
    handle: "lead",
    displayName: "Lead",
    specialties: [],
  });
  const dev = addAgentMember(database, org.id, {
    agentId: "fake",
    handle: "dev",
    displayName: "Dev",
    specialties: [],
  });
  const leadPos = createPosition(database, {
    orgId: org.id,
    title: "Lead",
    memberId: lead.id,
    isManager: true,
  });
  createPosition(database, {
    orgId: org.id,
    title: "Dev",
    memberId: dev.id,
    reportsTo: leadPos.id,
  });
  return {
    manager: mintRunToken(
      database,
      "run-1",
      [
        "report",
        "guard_hook",
        "board",
        "chat",
        "approvals_decide",
        "hiring",
        "profile",
        "policy",
        "memory",
      ],
      { memberId: lead.id, orgId: org.id },
    ),
    candidate: mintRunToken(database, "run-cand", ["interview"], {
      candidateId: "cand-1",
      orgId: org.id,
    }),
  };
}

beforeEach(() => {
  db = openDb(":memory:");
  migrate(db, migrations);
  const seeded = seedTokens(db);
  managerToken = seeded.manager;
  candidateToken = seeded.candidate;
  server = Bun.serve({
    port: 0,
    fetch: (req) =>
      mcpHandler(
        db,
        { onReport: () => {}, harnessHome: "/h", tracking: trackingPort },
        server.port as number,
      )(req),
  });
});
afterEach(() => server.stop(true));

// Codex drops a whole tool when any of its schema nodes has one of these shapes.
function keyword(k: string, v: unknown): string | null {
  if (k === "items" && Array.isArray(v)) return "items is an array";
  if (k === "type" && typeof v !== "string") return "type is not a string";
  if (k === "additionalItems" || k === "prefixItems") return `${k} is present`;
  return null;
}

function bad(node: unknown, path: string): string[] {
  if (Array.isArray(node)) return node.flatMap((n, i) => bad(n, `${path}[${i}]`));
  if (node === null || typeof node !== "object") return [];
  return Object.entries(node).flatMap(([k, v]) => {
    // keys of a "properties" map are field names (a field may be called "type"), not keywords
    if (k === "properties" && v !== null && typeof v === "object")
      return Object.entries(v).flatMap(([name, sub]) => bad(sub, `${path}.${k}.${name}`));
    const problem = keyword(k, v);
    return [...(problem === null ? [] : [`${path}.${k}: ${problem}`]), ...bad(v, `${path}.${k}`)];
  });
}

test("every tool input schema is parseable by codex", async () => {
  const listWith = async (tok: string) => {
    const client = new Client({ name: "test", version: "0" });
    await client.connect(
      new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${server.port}/`), {
        requestInit: { headers: { authorization: `Bearer ${tok}` } },
      }),
    );
    const { tools } = await client.listTools();
    await client.close();
    return tools;
  };
  const mgrTools = await listWith(managerToken);
  const candTools = await listWith(candidateToken);
  expect(mgrTools.length).toBeGreaterThan(25);
  expect(candTools.map((t) => t.name).sort()).toEqual([
    "interview_answer",
    "profile_card_submit",
    "whoami",
  ]);
  const problems = [...mgrTools, ...candTools].flatMap((t) => bad(t.inputSchema, t.name));
  expect(problems).toEqual([]);

  const cmServer: ReturnType<typeof Bun.serve> = Bun.serve({
    port: 0,
    fetch: (req) =>
      mcpHandler(
        db,
        { onReport: () => {}, harnessHome: "/h", tracking: trackingPort, mode: "code_mode" },
        cmServer.port as number,
      )(req),
  });
  try {
    const cmClient = new Client({ name: "cm", version: "0" });
    await cmClient.connect(
      new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${cmServer.port}/`), {
        requestInit: { headers: { authorization: `Bearer ${managerToken}` } },
      }),
    );
    const cmList = await cmClient.listTools();
    await cmClient.close();
    expect(cmList.tools.map((t) => t.name)).toEqual(["harness_exec"]);
    expect(cmList.tools.flatMap((t) => bad(t.inputSchema, t.name))).toEqual([]);
  } finally {
    cmServer.stop(true);
  }
});
