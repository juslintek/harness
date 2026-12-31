import { afterAll, expect, test } from "bun:test";
import { join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

const title = "C2-mcp-local [phase:2] [slice:mcp] [focus:1]";
const sha = (token: string) => new Bun.CryptoHasher("sha256").update(token).digest("hex");
const tokens = {
  active: crypto.randomUUID(),
  board: crypto.randomUUID(),
  empty: crypto.randomUUID(),
  wrongClient: crypto.randomUUID(),
  expired: crypto.randomUUID(),
  refresh: crypto.randomUUID(),
  run: crypto.randomUUID(),
};
let session: SeededSession;
const server = lazyBoot({
  seed(db) {
    session = seedSession(db, { admin: true });
    db.exec(`
      INSERT INTO orgs (id, name, slug, created_at)
      VALUES ('local-org', 'Local', 'local', 1), ('foreign-org', 'Foreign', 'foreign', 2);
      INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('writer', 'foreign-org', 'agent', 'writer-agent', 'writer', 'Writer', 'member', 1);
      INSERT INTO projects (id, org_id, key, name, created_at)
      VALUES ('local-project', 'local-org', 'LOC', 'Local Project', 1),
             ('shared-project', 'foreign-org', 'SHR', 'Granted Project', 2),
             ('private-project', 'foreign-org', 'PRI', 'Private Project', 3);
      INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('shared-grant', 'shared-project', 'local-org', 'read', 'writer', 1);
      INSERT INTO tasks
        (id, org_id, project_id, number, title, status, rank, created_by, created_at, updated_at)
      VALUES ('shared-task', 'foreign-org', 'shared-project', 1, 'Visible', 'todo', 1, 'writer', 1, 1),
             ('private-task', 'foreign-org', 'private-project', 2, 'Private', 'todo', 2, 'writer', 1, 1);
      INSERT INTO channels (id, org_id, kind, name, project_id, created_at)
      VALUES ('local-chat', 'local-org', 'org', 'Local Channel', NULL, 1),
             ('shared-chat', 'foreign-org', 'project', 'Shared Channel', 'shared-project', 2),
             ('private-chat', 'foreign-org', 'project', 'Private Channel', 'private-project', 3);
      INSERT INTO oauth_clients (id, name, redirect_uris, created_at)
      VALUES ('local-client', 'Claude Desktop (local)', '[]', 1),
             ('other-client', 'Claude Desktop (local)', '["https://example.test/callback"]', 1);
    `);
    db.run(
      `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
       VALUES ('human', 'local-org', 'human', ?, 'human', 'Human', 'owner', 1)`,
      [session.userId],
    );
    const add = db.query(`INSERT INTO oauth_tokens
      (hash, kind, client_id, member_id, org_id, scopes, expires_at, created_at, family)
      VALUES (?, ?, ?, 'human', 'local-org', ?, ?, 1, ?)`);
    for (const [kind, client, scopes] of [
      ["active", "local-client", "board chat report approvals_decide"],
      ["board", "local-client", "board report"],
      ["empty", "local-client", "report"],
      ["wrongClient", "other-client", "board chat"],
      ["expired", "local-client", "board chat"],
      ["refresh", "local-client", "board chat"],
    ] as const) {
      add.run(
        sha(tokens[kind]),
        kind === "refresh" ? "refresh" : "access",
        client,
        scopes,
        kind === "expired" ? 1 : Date.now() + 3_600_000,
        kind,
      );
    }
    db.run("INSERT INTO run_tokens (hash, run_id, scopes, created_at) VALUES (?, 'run', '[]', 1)", [
      sha(tokens.run),
    ]);
  },
});
afterAll(() => server.stop());

const initialize = (protocolVersion = "2025-03-26") => ({
  jsonrpc: "2.0",
  id: 1,
  method: "initialize",
  params: { protocolVersion, capabilities: {}, clientInfo: { name: "test", version: "1" } },
});

async function request(
  token?: string,
  opts: {
    path?: string;
    method?: string;
    headers?: Record<string, string>;
    body?: unknown;
  } = {},
): Promise<Response> {
  const { port } = await server.get();
  const method = opts.method ?? "POST";
  return fetch(`http://127.0.0.1:${port}${opts.path ?? "/mcp/local"}`, {
    method,
    headers: {
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...opts.headers,
    },
    ...(method === "POST" ? { body: JSON.stringify(opts.body ?? initialize()) } : {}),
  });
}

async function connect(token: string, remote = false): Promise<Client> {
  const { port, origin } = await server.get();
  const client = new Client({ name: "local-conformance", version: "1" });
  await client.connect(
    new StreamableHTTPClientTransport(
      new URL(`http://127.0.0.1:${port}/mcp/${remote ? "remote" : "local"}`),
      {
        requestInit: {
          headers: {
            authorization: `Bearer ${token}`,
            ...(remote ? { host: new URL(origin).host } : {}),
          },
        },
      },
    ),
  );
  return client;
}

async function remoteRequest(token?: string, method = "POST"): Promise<Response> {
  const { origin } = await server.get();
  return request(token, { path: "/mcp/remote", method, headers: { host: new URL(origin).host } });
}

test(`${title} negotiates stateless MCP and separates OAuth credentials and proxy origins`, async () => {
  const { port } = await server.get();
  const response = await request(tokens.active, { body: initialize("1999-01-01") });
  expect(response.status).toBe(200);
  expect(response.headers.get("mcp-session-id")).toBeNull();
  expect((await response.json()).result.protocolVersion).toBe("2025-11-25");
  const empty = await request(tokens.empty);
  expect((await empty.json()).result.capabilities).toEqual({});

  for (const token of [
    undefined,
    tokens.wrongClient,
    tokens.expired,
    tokens.refresh,
    tokens.run,
    session.token,
  ]) {
    const rejected = await request(token, { headers: { cookie: session.cookie } });
    expect(rejected.status).toBe(401);
    expect(rejected.headers.get("www-authenticate")).toBe("Bearer");
  }
  expect((await request(tokens.active, { path: "/mcp" })).status).toBe(401);
  const get = await request(tokens.active, { method: "GET" });
  expect(get.status).toBe(405);
  expect(get.headers.get("allow")).toBe("POST");
  const proxyHeaders: Record<string, string>[] = [
    { host: `localhost:${port}` },
    { forwarded: "host=127.0.0.1" },
    { via: "1.1 local-proxy" },
    { "x-real-ip": "127.0.0.1" },
    { "x-host": "localhost" },
    { "x-forwarded-for": "127.0.0.1" },
    { "x-original-host": "localhost" },
    { "x-proxy-marker": "present" },
    { "proxy-marker": "present" },
  ];
  for (const headers of proxyHeaders) {
    expect((await request(tokens.active, { headers })).status).toBe(403);
  }
  const browser = await request(tokens.active, { headers: { origin: "https://example.test" } });
  expect(browser.headers.get("access-control-allow-origin")).toBeNull();
});

const denied = (text: string): CallToolResult => ({
  content: [{ type: "text", text }],
  isError: true,
});

test(`${title} exposes only scoped tools and enforces project access`, async () => {
  const client = await connect(tokens.active);
  const board = await connect(tokens.board);
  const call = (name: string, args: Record<string, unknown> = {}) =>
    client.callTool({ name, arguments: args });
  try {
    expect((await client.listTools()).tools.map((tool) => tool.name)).toEqual([
      "board_list",
      "task_get",
      "task_create",
      "task_move",
      "task_comment",
      "chat_channels",
      "chat_read",
      "chat_post",
    ]);
    expect((await board.listTools()).tools.map((tool) => tool.name)).toEqual([
      "board_list",
      "task_get",
      "task_create",
      "task_move",
      "task_comment",
    ]);
    expect(await call("report")).toEqual(denied("MCP error -32602: Tool report not found"));
    expect(await call("approvals_decide")).toEqual(
      denied("MCP error -32602: Tool approvals_decide not found"),
    );
    expect(await call("task_get", { task: "private-task" })).toEqual(
      denied("task not found: private-task"),
    );
    expect((await call("task_get", { task: "shared-task" })).isError).toBeUndefined();
    expect(await call("chat_read", { channel: "private-chat" })).toEqual(
      denied("channel not found: private-chat"),
    );
    expect((await call("chat_read", { channel: "shared-chat" })).isError).toBeUndefined();
    expect((await call("board_list", { project: "LOC" })).isError).toBeUndefined();
    expect((await call("chat_channels")).isError).toBeUndefined();
  } finally {
    await Promise.all([client.close(), board.close()]);
  }
});

test(`${title} attributes human writes and honors revocation`, async () => {
  const client = await connect(tokens.active);
  const live = await server.get();
  const db = openSeedDb(join(live.home, "harness.db"));
  const call = (name: string, args: Record<string, unknown>) =>
    client.callTool({ name, arguments: args });
  try {
    expect(
      (await call("task_create", { project: "LOC", title: "Synthetic", estimateMinutes: 45 }))
        .isError,
    ).toBeUndefined();
    const task = db
      .query<{ id: string }, []>("SELECT id FROM tasks WHERE title = 'Synthetic'")
      .get();
    if (!task) throw new Error("Missing synthetic task");
    expect(
      (await call("task_comment", { task: task.id, body: "Synthetic comment" })).isError,
    ).toBeUndefined();
    expect((await call("task_move", { task: task.id, to: "todo" })).isError).toBeUndefined();
    expect(
      (await call("chat_post", { channel: "local-chat", body: "Synthetic message" })).isError,
    ).toBeUndefined();
    expect(
      db.query("SELECT source, by_member FROM task_estimates WHERE kind = 'planner'").all(),
    ).toEqual([{ source: "human", by_member: "human" }]);
    expect(
      db.query("SELECT author_id FROM messages WHERE body = 'Synthetic message'").get(),
    ).toEqual({
      author_id: "human",
    });
    expect(
      db
        .query(
          "SELECT agent, gen_ai_tool_name AS tool_name FROM events WHERE source = 'remote_mcp' AND gen_ai_tool_name IN ('task_create', 'task_move', 'task_comment', 'chat_post') ORDER BY rowid",
        )
        .all(),
    ).toEqual(
      ["task_create", "task_comment", "task_move", "chat_post"].map((tool_name) => ({
        agent: "human",
        tool_name,
      })),
    );

    const revoked = await api(live, session).call("DELETE", "/api/oauth/grants/active");
    expect(revoked.status).toBe(200);
    expect((await request(tokens.active)).status).toBe(401);
    expect((await request(tokens.board)).status).toBe(200);
  } finally {
    db.close();
    await client.close();
  }
});

const remoteTitle = "C2-mcp-remote [phase:2] [slice:mcp]";

test(`${remoteTitle} separates browser sessions, run tokens and Desktop credentials`, async () => {
  const live = await server.get();
  const accepted = await remoteRequest(tokens.wrongClient);
  expect(accepted.status).toBe(200);
  expect(accepted.headers.get("access-control-allow-origin")).toBe("*");
  expect(accepted.headers.get("access-control-expose-headers")).toBe(
    "www-authenticate,mcp-protocol-version,mcp-session-id",
  );
  for (const token of [undefined, session.token, tokens.board, tokens.run]) {
    const refused = await remoteRequest(token);
    expect(refused.status).toBe(401);
    expect(refused.headers.get("www-authenticate")).toBe(
      `Bearer resource_metadata="${live.origin}/.well-known/oauth-protected-resource/mcp/remote"`,
    );
  }
  const get = await remoteRequest(tokens.wrongClient, "GET");
  expect(get.status).toBe(405);
  expect(get.headers.get("allow")).toBe("POST");
  const preflight = await remoteRequest(undefined, "OPTIONS");
  expect(preflight.status).toBe(204);
  expect(preflight.headers.get("access-control-allow-methods")).toBe("POST,OPTIONS");
  expect(preflight.headers.get("access-control-allow-headers")).toBe(
    "content-type,authorization,mcp-protocol-version,mcp-session-id,last-event-id",
  );
  const cookie = await request(undefined, {
    path: "/mcp/remote",
    headers: { host: new URL(live.origin).host, cookie: session.cookie },
  });
  expect(cookie.status).toBe(401);
  using db = openSeedDb(join(live.home, "harness.db"));
  for (const modification of ["kind = 'refresh'", "expires_at = 1", "client_id = 'local-client'"]) {
    try {
      db.run(`UPDATE oauth_tokens SET ${modification} WHERE hash = ?`, [sha(tokens.wrongClient)]);
      expect((await remoteRequest(tokens.wrongClient)).status).toBe(401);
    } finally {
      db.run(
        "UPDATE oauth_tokens SET kind = 'access', expires_at = ?, client_id = 'other-client' WHERE hash = ?",
        [Date.now() + 3_600_000, sha(tokens.wrongClient)],
      );
    }
  }
  expect((await remoteRequest(tokens.wrongClient)).status).toBe(200);
});

test(`${remoteTitle} checks organization access and attributes human writes`, async () => {
  const live = await server.get();
  const client = await connect(tokens.wrongClient, true);
  const db = openSeedDb(join(live.home, "harness.db"));
  const call = (name: string, args: Record<string, unknown> = {}) =>
    client.callTool({ name, arguments: args });
  try {
    expect((await client.listTools()).tools.map((tool) => tool.name)).toEqual([
      "board_list",
      "task_get",
      "task_create",
      "task_move",
      "task_comment",
      "chat_channels",
      "chat_read",
      "chat_post",
    ]);
    expect(await call("report")).toEqual(denied("MCP error -32602: Tool report not found"));
    expect(await call("task_get", { task: "private-task" })).toEqual(
      denied("task not found: private-task"),
    );
    expect((await call("task_get", { task: "shared-task" })).isError).toBeUndefined();
    expect(await call("chat_read", { channel: "private-chat" })).toEqual(
      denied("channel not found: private-chat"),
    );
    expect(
      (await call("chat_post", { channel: "local-chat", body: "Remote OAuth message" })).isError,
    ).toBeUndefined();
    expect(
      db.query("SELECT author_id FROM messages WHERE body = 'Remote OAuth message'").get(),
    ).toEqual({ author_id: "human" });
    expect(
      db
        .query(
          "SELECT agent, source FROM events WHERE gen_ai_tool_name = 'chat_post' ORDER BY rowid DESC LIMIT 1",
        )
        .get(),
    ).toEqual({ agent: "human", source: "remote_mcp" });
  } finally {
    db.close();
    await client.close();
  }
});

test(`${remoteTitle} rereads narrowed scopes and revoked grants`, async () => {
  const live = await server.get();
  const client = await connect(tokens.wrongClient, true);
  const db = openSeedDb(join(live.home, "harness.db"));
  try {
    db.run("UPDATE oauth_tokens SET scopes = 'board' WHERE hash = ?", [sha(tokens.wrongClient)]);
    expect(
      (
        await client.callTool({
          name: "chat_post",
          arguments: { channel: "local-chat", body: "Scope removed" },
        })
      ).isError,
    ).toBe(true);
    expect(
      db.query("SELECT COUNT(*) AS count FROM messages WHERE body = 'Scope removed'").get(),
    ).toEqual({ count: 0 });
    expect((await client.listTools()).tools.map((tool) => tool.name)).toEqual([
      "board_list",
      "task_get",
      "task_create",
      "task_move",
      "task_comment",
    ]);
    const revoked = await api(live, session).call("DELETE", "/api/oauth/grants/wrongClient");
    expect(revoked.status).toBe(200);
    expect((await remoteRequest(tokens.wrongClient)).status).toBe(401);
    expect((await request(tokens.board)).status).toBe(200);
  } finally {
    db.close();
    await client.close();
  }
});
