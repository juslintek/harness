import { afterAll, expect, test } from "bun:test";
import { lazyBoot } from "../kit/server";

const token = crypto.randomUUID();
const unboundToken = crypto.randomUUID();
const limitedToken = crypto.randomUUID();
const viewerToken = crypto.randomUUID();
const lazy = lazyBoot({
  seed: (db) => {
    db.exec(`
      INSERT INTO orgs (id, slug, name, created_at)
      VALUES ('home', 'home', 'Home', 1), ('foreign', 'foreign', 'Foreign', 2);
      INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
      VALUES ('reader', 'home', 'agent', 'reader-agent', 'reader', 'Reader', 'member', 1),
             ('writer', 'foreign', 'agent', 'writer-agent', 'writer', 'Writer', 'member', 2);
      INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
      VALUES ('target', 'home', 'human', 'target-user', 'target', 'Target', 'member', 3),
             ('viewer', 'home', 'human', 'viewer-user', 'viewer', 'Viewer', 'viewer', 4);
      INSERT INTO projects (id, org_id, key, name, created_at)
      VALUES ('shared', 'foreign', 'SHARED', 'Shared', 1);
      INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
      VALUES ('shared-read', 'shared', 'home', 'read', 'writer', 1);
      INSERT INTO channels (id, org_id, kind, name, project_id, created_at)
      VALUES ('home-general', 'home', 'org', 'general', NULL, 1),
             ('foreign-general', 'foreign', 'org', 'general', NULL, 2),
             ('private', 'home', 'group', 'Private', NULL, 3),
             ('shared-chat', 'foreign', 'project', 'Shared', 'shared', 4);
      INSERT INTO messages (id, channel_id, thread_root_id, author_id, body, created_at)
      VALUES ('root', 'shared-chat', NULL, 'writer', 'First line' || char(10) || 'second', 11),
             ('reply', 'shared-chat', 'root', NULL, 'System reply', 12),
             ('secret', 'private', NULL, 'reader', 'Restricted message', 13),
             ('home-message', 'home-general', NULL, 'reader', 'Local message', 14);
    `);
    const insertToken = db.query(
      "INSERT INTO run_tokens (hash, run_id, scopes, created_at, member_id, org_id) VALUES (?, ?, ?, ?, ?, ?)",
    );
    for (const [bearer, scopes, member, org] of [
      [token, '["chat"]', "reader", "home"],
      [unboundToken, '["chat"]', null, null],
      [limitedToken, '["report"]', "reader", "home"],
      [viewerToken, '["chat"]', "viewer", "home"],
    ] as const) {
      insertToken.run(
        new Bun.CryptoHasher("sha256").update(bearer).digest("hex"),
        bearer,
        scopes,
        Date.now(),
        member,
        org,
      );
    }
  },
});
afterAll(() => lazy.stop());

async function call(name: string, args: Record<string, unknown> = {}, bearer = token) {
  const { port } = await lazy.get();
  const response = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${bearer}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name, arguments: args },
    }),
  });
  expect(response.status).toBe(200);
  return (await response.json()).result;
}

test("C2-mcp-chat: run token visibility, message shape and read state [phase:2] [slice:mcp] [focus:1]", async () => {
  const reply = (value: unknown) => ({
    content: [{ type: "text", text: JSON.stringify(value) }],
  });
  const denied = (text: string) => ({
    content: [{ type: "text", text }],
    isError: true,
  });
  const channels = (unread: number) => [
    { id: "home-general", kind: "org", name: "general", unread: 0 },
    { id: "shared-chat", kind: "project", name: "Shared", unread },
  ];
  expect(await call("chat_channels")).toEqual(reply(channels(2)));
  expect(await call("chat_read", { channel: "#GENERAL" })).toEqual(
    reply([
      {
        id: "home-message",
        author: "reader",
        body: "Local message",
        created_at: 14,
        replyCount: 0,
      },
    ]),
  );
  expect(await call("chat_read", { channel: "#sHARED", limit: 1 })).toEqual(
    reply([
      { id: "root", author: "writer", body: "First line\nsecond", created_at: 11, replyCount: 1 },
    ]),
  );
  expect(await call("chat_read", { channel: "shared-chat", thread: "root" })).toEqual(
    reply([{ id: "reply", author: null, body: "System reply", created_at: 12, replyCount: 0 }]),
  );
  const posted = await call("chat_post", { channel: "#GENERAL", body: "A new message" });
  expect(posted).toMatchObject({ content: [{ type: "text" }] });
  const postedText = (posted as { content: { text: string }[] }).content[0]?.text;
  expect(JSON.parse(postedText ?? "null")).toEqual({ id: expect.any(String) });
  expect(await call("chat_post", { channel: "#SHARED", body: "read-only" })).toEqual(
    denied("no write access"),
  );
  expect(await call("chat_channels")).toEqual(reply(channels(0)));
  for (const channel of ["private", "foreign-general"]) {
    expect(await call("chat_read", { channel })).toEqual(denied(`channel not found: ${channel}`));
  }
  expect(await call("chat_channels", {}, unboundToken)).toEqual(denied("token has no member"));
  expect(await call("chat_read", { channel: "shared-chat" }, limitedToken)).toEqual(
    denied("token lacks chat scope"),
  );
  expect(await call("chat_read", { limit: 201, thread: 1 })).toEqual(
    denied(
      "MCP error -32602: Input validation error: Invalid arguments for tool chat_read: Invalid input: expected string, received undefined at channel\nInvalid input: expected string, received number at thread\nToo big: expected number to be <=200 at limit",
    ),
  );
});

test("C2-mcp-chat: same-org direct messages [phase:2] [slice:mcp]", async () => {
  const denied = (text: string) => ({
    content: [{ type: "text", text }],
    isError: true,
  });
  expect(await call("chat_dm", { handle: "@writer", body: "foreign" })).toEqual(
    denied("no member @@writer"),
  );
  expect(await call("chat_dm", { handle: "target", body: "blocked" }, viewerToken)).toEqual(
    denied("viewers cannot send direct messages"),
  );
  const dm = await call("chat_dm", { handle: "@target", body: "Hello from MCP" });
  expect(dm).toMatchObject({ content: [{ type: "text" }] });
  const dmId = JSON.parse((dm as { content: { text: string }[] }).content[0]?.text ?? "null").id;
  const listedChannels = JSON.parse(
    ((await call("chat_channels")) as { content: { text: string }[] }).content[0]?.text ?? "null",
  ) as { id: string; kind: string; name: string }[];
  const direct = listedChannels.filter((channel) => channel.kind === "dm");
  expect(direct).toHaveLength(1);
  expect(direct[0]).toMatchObject({ id: expect.any(String), name: "reader, target" });
  expect(dmId).toEqual(expect.any(String));
  await call("chat_dm", { handle: "target", body: "Second message" });
  expect(
    JSON.parse(
      ((await call("chat_channels")) as { content: { text: string }[] }).content[0]?.text ?? "null",
    ).filter((channel: { kind: string }) => channel.kind === "dm"),
  ).toHaveLength(1);
});
