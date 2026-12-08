import { afterEach, beforeEach, expect, test } from "bun:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { mcpHandler, mintRunToken, revokeRunTokens } from "./api";
import { trackingPort } from "./test-kit";

let server: ReturnType<typeof Bun.serve>;
let token: string;
let db: ReturnType<typeof openDb>;
const reports: [string, string][] = [];

// Some hosts block or reset traffic to a fresh loopback port for a while (the 403 "Sandbox policy
// blocks local/private network addresses" and ECONNRESET failures). Failed connections use a new port.
async function listen(database: ReturnType<typeof openDb>): Promise<ReturnType<typeof Bun.serve>> {
  const ready = crypto.randomUUID();
  const readyPath = `/__test_ready/${ready}`;
  for (let attempt = 0; attempt < 20; attempt++) {
    // Bound to this test's own db and server: a request still in flight from the previous test must
    // not see the next test's port (it answered 403 for the wrong Host) or token store.
    const own: ReturnType<typeof Bun.serve> = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch: (req) => {
        if (new URL(req.url).pathname === readyPath) return new Response(ready);
        return mcpHandler(
          database,
          { onReport: (r, t) => reports.push([r, t]), harnessHome: "/h", tracking: trackingPort },
          own.port as number,
        )(req);
      },
    });
    let response: Response;
    try {
      response = await fetch(`http://127.0.0.1:${own.port}${readyPath}`, {
        keepalive: false,
      });
    } catch {
      await own.stop(true);
      continue;
    }
    if (response.status === 200 && (await response.text()) === ready) return own;
    await own.stop(true);
    throw new Error("loopback readiness response did not match this MCP fixture");
  }
  throw new Error("no loopback port became reachable");
}

beforeEach(async () => {
  db = openDb(":memory:");
  migrate(db, migrations);
  token = mintRunToken(db, "run-7", ["report"]);
  reports.length = 0;
  server = await listen(db);
});
afterEach(() => {
  server.stop(true);
});

async function connect(headers: Record<string, string>): Promise<Client> {
  const client = new Client({ name: "test", version: "0" });
  await client.connect(
    new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${server.port}/`), {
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
