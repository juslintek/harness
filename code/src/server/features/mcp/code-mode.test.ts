import { afterEach, beforeEach, expect, test } from "bun:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { createTask, listTasks } from "../board/api";
import { addAgentMember, createOrg, createProject } from "../orgs/api";
import { mcpHandler, mintRunToken } from "./api";
import { trackingPort } from "./test-kit";

let server: ReturnType<typeof Bun.serve>;
let db: ReturnType<typeof openDb>;
let memberToken: string;
let projectId: string;

beforeEach(() => {
  db = openDb(":memory:");
  migrate(db, migrations);
  const org = createOrg(db, {
    name: "Acme",
    slug: "acme",
    ownerUserId: "u1",
    ownerName: "Owner",
    ownerHandle: "owner",
  });
  const dev = addAgentMember(db, org.id, {
    agentId: "fake",
    handle: "dev",
    displayName: "Dev",
    specialties: [],
  });
  const proj = createProject(db, { orgId: org.id, key: "app", name: "App" });
  projectId = proj.id;
  memberToken = mintRunToken(db, "run-cm", ["report", "guard_hook", "board", "chat", "memory"], {
    memberId: dev.id,
    orgId: org.id,
  });
  server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: (req) =>
      mcpHandler(
        db,
        { onReport: () => {}, harnessHome: "/tmp", tracking: trackingPort, mode: "code_mode" },
        server.port as number,
      )(req),
  });
});

afterEach(() => server.stop(true));

async function clientFor(token: string): Promise<Client> {
  const client = new Client({ name: "test", version: "0" });
  await client.connect(
    new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${server.port}/`), {
      requestInit: { headers: { authorization: `Bearer ${token}` } },
    }),
  );
  return client;
}

test("code_mode exposes only harness_exec under 2500 bytes and executes list/schema/call/batch", async () => {
  const client = await clientFor(memberToken);
  const listed = await client.listTools();
  expect(listed.tools.map((t) => t.name)).toEqual(["harness_exec"]);
  expect(JSON.stringify(listed).length).toBeLessThan(2500);

  const listOut = await client.callTool({ name: "harness_exec", arguments: { action: "list" } });
  const listText = (listOut.content as { text: string }[])[0]?.text ?? "";
  expect(listText).toContain("board_list:");
  expect(listText).not.toContain("hire_request:");

  const schemaOut = await client.callTool({
    name: "harness_exec",
    arguments: { action: "schema", tool: "board_list" },
  });
  const schemaText = (schemaOut.content as { text: string }[])[0]?.text ?? "";
  expect(JSON.parse(schemaText)).toMatchObject({ name: "board_list" });

  const unauthSchema = await client.callTool({
    name: "harness_exec",
    arguments: { action: "schema", tool: "hire_request" },
  });
  expect(unauthSchema.isError).toBe(true);

  const unauthCall = await client.callTool({
    name: "harness_exec",
    arguments: { action: "call", tool: "hire_list", argsJson: "{}" },
  });
  expect(unauthCall.isError).toBe(true);
  expect((unauthCall.content as { text: string }[])[0]?.text).toBe("token lacks hiring scope");

  const task = createTask(db, { projectId, title: "Target", createdBy: "u1" });
  const batchOut = await client.callTool({
    name: "harness_exec",
    arguments: {
      action: "batch",
      callsJson: JSON.stringify([
        { tool: "board_list", as: "b" },
        { tool: "task_comment", args: { task: "$b.tasks.0.number", body: "done via batch" } },
      ]),
    },
  });
  expect(batchOut.isError).not.toBe(true);
  const updated = listTasks(db, projectId).find((t) => t.id === task.id);
  expect(updated?.status).toBe("backlog");
  await client.close();
});
