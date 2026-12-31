import { expect, test } from "bun:test";
import { join } from "node:path";
import { api, headersFor } from "../kit/client";
import { openSeedDb, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

type Registered = {
  client_id: string;
  client_name: string;
  redirect_uris: string[];
  client_id_issued_at: number;
  token_endpoint_auth_method: string;
  grant_types: string[];
  response_types: string[];
};
async function expectError(response: Response, status: number, message: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error: message });
}
async function register(
  server: Booted,
  redirect = "https://client.example/callback",
): Promise<Registered> {
  const response = await api(server).call("POST", "/oauth/register", {
    body: { redirect_uris: [redirect] },
    headers: { origin: "https://client.example" },
  });
  expect(response.status).toBe(201);
  return response.json() as Promise<Registered>;
}

async function checkRegistrationSchema(server: Booted): Promise<void> {
  const client = api(server);
  const valid = { redirect_uris: ["https://client.example/cb"] };
  const invalid = [
    null,
    [],
    {},
    { ...valid, redirect_uris: [] },
    { ...valid, redirect_uris: Array(6).fill(valid.redirect_uris[0]) },
    { ...valid, redirect_uris: [null] },
    { ...valid, redirect_uris: ["x".repeat(2001)] },
    { ...valid, token_endpoint_auth_method: "client_secret_basic" },
    { ...valid, grant_types: ["password"] },
    { ...valid, response_types: ["token"] },
    { ...valid, client_name: null },
    { ...valid, client_name: "   " },
    { ...valid, client_name: "😀".repeat(101) },
  ];
  for (const body of invalid)
    await expectError(
      await client.call("POST", "/oauth/register", { body }),
      400,
      "invalid_client_metadata",
    );
  for (const cp of [
    0, 0x7f, 0xad, 0x600, 0x61c, 0x200d, 0x2028, 0x2029, 0x2066, 0x110bd, 0xe0001,
  ]) {
    await expectError(
      await client.call("POST", "/oauth/register", {
        body: { ...valid, client_name: `a${String.fromCodePoint(cp)}b` },
      }),
      400,
      "invalid_client_metadata",
    );
  }
  expect(
    (
      await client.call("POST", "/oauth/register", {
        body: { ...valid, client_name: "😀".repeat(100) },
      })
    ).status,
  ).toBe(201);
  expect((await register(server)).client_name).toBe("Unnamed client");
}

function validRedirect(redirect: string): boolean {
  try {
    const parsed = new URL(redirect);
    if (parsed.hash || parsed.username || parsed.password) return false;
    if (parsed.protocol === "https:") return parsed.hostname !== "";
    return parsed.protocol === "http:" && ["127.0.0.1", "[::1]"].includes(parsed.hostname);
  } catch {
    return false;
  }
}

test("C2-oauth-public: discovery metadata and public CORS [phase:2] [slice:oauth]", async () => {
  const server = await boot();
  const client = api(server);
  try {
    const metadata = await client.call("GET", "/.well-known/oauth-authorization-server", {
      headers: { origin: "https://client.example" },
    });
    expect(metadata.status).toBe(200);
    expect(metadata.headers.get("access-control-allow-origin")).toBe("*");
    expect(await metadata.json()).toEqual({
      issuer: server.origin,
      authorization_endpoint: `${server.origin}/oauth/authorize`,
      token_endpoint: `${server.origin}/oauth/token`,
      registration_endpoint: `${server.origin}/oauth/register`,
      scopes_supported: ["board", "chat"],
      response_types_supported: ["code"],
      grant_types_supported: ["authorization_code", "refresh_token"],
      token_endpoint_auth_methods_supported: ["none"],
      code_challenge_methods_supported: ["S256"],
      authorization_response_iss_parameter_supported: true,
    });
    expect(await client.json("GET", "/.well-known/oauth-protected-resource/mcp/remote")).toEqual({
      resource: `${server.origin}/mcp/remote`,
      authorization_servers: [server.origin],
      scopes_supported: ["board", "chat"],
      bearer_methods_supported: ["header"],
    });
    for (const path of ["/.well-known/oauth-authorization-server", "/oauth/register"]) {
      const preflight = await client.call("OPTIONS", path, {
        headers: {
          origin: "https://client.example",
          "access-control-request-method": "POST",
          "access-control-request-headers": "content-type,authorization,mcp-protocol-version",
        },
      });
      expect(preflight.status).toBe(204);
      expect(preflight.headers.get("access-control-allow-origin")).toBe("*");
      expect(preflight.headers.get("access-control-allow-methods")).toBe("GET,POST,OPTIONS");
    }
  } finally {
    await server.stop();
  }
});

test("C2-oauth-public: registration schema, Unicode and exact redirect storage [phase:2] [slice:oauth]", async () => {
  const server = await boot();
  const client = api(server);
  try {
    const redirects = [
      "https://EXAMPLE.com:443/cb",
      "https://example.com/cb",
      "https://EXAMPLE.com:443/cb",
    ];
    const before = Date.now();
    const response = await client.call("POST", "/oauth/register", {
      body: {
        client_name: " \u00a0Desktop 😀\u3000",
        redirect_uris: redirects,
        grant_types: [],
        response_types: [],
        ignored: true,
      },
    });
    expect(response.status).toBe(201);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(response.headers.get("access-control-allow-origin")).toBe("*");
    const registered = (await response.json()) as Registered;
    expect(registered).toEqual({
      client_id: expect.stringMatching(
        /^[\da-f]{8}-[\da-f]{4}-7[\da-f]{3}-[89ab][\da-f]{3}-[\da-f]{12}$/,
      ),
      client_name: "Desktop 😀",
      redirect_uris: redirects.slice(0, 2),
      token_endpoint_auth_method: "none",
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      client_id_issued_at: expect.any(Number),
    });
    expect(registered.client_id_issued_at).toBeGreaterThanOrEqual(Math.floor(before / 1000));
    expect(registered.client_id_issued_at).toBeLessThanOrEqual(Math.floor(Date.now() / 1000));
    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      expect(
        db
          .query("SELECT name, redirect_uris FROM oauth_clients WHERE id = ?")
          .get(registered.client_id),
      ).toEqual({ name: "Desktop 😀", redirect_uris: JSON.stringify(redirects.slice(0, 2)) });
    } finally {
      db.close();
    }
    await checkRegistrationSchema(server);
  } finally {
    await server.stop();
  }
});

const redirects = [
  "https://example.com/cb",
  "https:example.com/cb",
  "https:\\example.com\\cb",
  "HTTPS://EXAMPLE.COM:443/cb",
  "https://@example.com/#",
  "https://:@example.com/cb",
  "https://%65xample.com/cb",
  "https://bücher.example/cb",
  "https://😀.example/cb",
  "https://a_b.example/cb",
  "https://.example/cb",
  "https://example..com/cb",
  "https://example.com:000443/cb",
  " \nhttps://example.com\t/cb\r ",
  "https://[::ffff:127.0.0.1]/cb",
  "http://127.0.0.1/cb",
  "http://127.1/cb",
  "http://2130706433/cb",
  "http://0x7f000001/cb",
  "http://0177.0.0.1/cb",
  "http://%31%32%37.0.0.1/cb",
  "http://127.0.0.1./cb",
  "http://[0:0:0:0:0:0:0:1]/cb",
  "http://127.0.0.1:/cb",
  "http://localhost/cb",
  "http://127.0.0.2/cb",
  "http://127.0.0.1.evil/cb",
  "http://[::ffff:127.0.0.1]/cb",
  "https://example.com/#fragment",
  "https://user@example.com",
  "https://:password@example.com",
  "https://@@example.com",
  "https://",
  "https://example.com:65536",
  "https://example.com:+1",
  "https://example.com:1x",
  "https://exa mple.com",
  "https://%zz.com",
  "https://256.1.1.1",
  "https://example.123",
  "https://[::1%25lo0]",
  "javascript:alert(1)",
  "https://+1/cb",
  "http://+2130706433/cb",
  "https://xn--/cb",
  "https://\u200d.example/cb",
  "https://\u0080.example/cb",
  "https://\u00ad.example/cb",
  "https://。/cb",
  "https://ＸＮ--/cb",
  "http://１２７.０.０.１/cb",
];
for (let offset = 0; offset < redirects.length; offset += 25) {
  const corpus = redirects.slice(offset, offset + 25);
  test(`C2-oauth-public: WHATWG redirect corpus ${offset} [phase:2] [slice:oauth]`, async () => {
    const server = await boot();
    const mismatches: { redirect: string; expected: number; actual: number }[] = [];
    try {
      for (const redirect of corpus) {
        const allowed = validRedirect(redirect);
        const response = await api(server).call("POST", "/oauth/register", {
          body: { redirect_uris: [redirect] },
        });
        if (response.status !== (allowed ? 201 : 400)) {
          mismatches.push({ redirect, expected: allowed ? 201 : 400, actual: response.status });
          continue;
        }
        if (allowed)
          expect(((await response.json()) as Registered).redirect_uris).toEqual([redirect]);
        else expect(await response.json()).toEqual({ error: "invalid_redirect_uri" });
      }
      expect(mismatches).toEqual([]);
    } finally {
      await server.stop();
    }
  });
}

test("C2-oauth-public: shared budget counts malformed bodies [phase:2] [slice:oauth]", async () => {
  const server = await boot();
  try {
    for (let attempt = 0; attempt < 30; attempt++) {
      const response = await fetch(`${server.base}/oauth/register`, {
        method: "POST",
        headers: headersFor(server, undefined, {
          "content-type": "application/json",
          origin: attempt % 2 ? "https://one.example" : "https://two.example",
        }),
        body: "{",
      });
      await expectError(response, 400, "invalid_client_metadata");
    }
    const throttled = await api(server).call("POST", "/oauth/register", {
      body: { redirect_uris: ["https://client.example"] },
    });
    await expectError(throttled, 429, "temporarily_unavailable");
    expect(throttled.headers.get("cache-control")).toBe("no-store");
  } finally {
    await server.stop();
  }
});

test("C2-oauth-public: cap prunes only unused clients older than 24 hours [phase:2] [slice:oauth]", async () => {
  const server = await boot({
    seed(db) {
      const insert = db.query(
        "INSERT INTO oauth_clients (id, name, redirect_uris, created_at) VALUES (?, 'Seeded', '[]', ?)",
      );
      for (let index = 0; index < 1000; index++) insert.run(`fresh-${index}`, Date.now());
      insert.run("old-unused", 1);
      insert.run("old-code", 1);
      insert.run("old-token", 1);
      const session = seedSession(db);
      db.exec(
        "INSERT INTO orgs (id, slug, name, created_at) VALUES ('oauth-org', 'oauth-org', 'OAuth', 1)",
      );
      db.run(
        "INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('oauth-member', 'oauth-org', 'human', ?, 'oauth-user', 'OAuth User', 'member', 1)",
        [session.userId],
      );
      db.exec(`INSERT INTO oauth_codes (hash, client_id, member_id, org_id, redirect_uri, code_challenge, scopes, expires_at, used_at)
      VALUES ('old-code', 'old-code', 'oauth-member', 'oauth-org', 'https://client.example', '${"A".repeat(43)}', 'board', 1, 1);
      INSERT INTO oauth_tokens (hash, kind, client_id, member_id, org_id, scopes, expires_at, revoked_at, created_at, family)
      VALUES ('old-token', 'access', 'old-token', 'oauth-member', 'oauth-org', 'board', 1, 1, 1, 'old-token');`);
    },
  });
  try {
    await expectError(
      await api(server).call("POST", "/oauth/register", {
        body: { redirect_uris: ["https://client.example"] },
      }),
      503,
      "temporarily_unavailable",
    );
    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      expect(db.query("SELECT id FROM oauth_clients WHERE id = 'old-unused'").get()).toBeNull();
      expect(
        db
          .query("SELECT id FROM oauth_clients WHERE id IN ('old-code', 'old-token') ORDER BY id")
          .all(),
      ).toEqual([{ id: "old-code" }, { id: "old-token" }]);
      db.run("DELETE FROM oauth_clients WHERE id IN ('fresh-0', 'fresh-1', 'fresh-2')");
    } finally {
      db.close();
    }
    await register(server);
  } finally {
    await server.stop();
  }
});

const authorizationCases: [Record<string, string>, string, string][] = [
  [
    { client_id: "missing", redirect_uri: "https://evil.example" },
    "invalid_request",
    "unknown client or unregistered redirect_uri",
  ],
  [
    { redirect_uri: "https://example.com/cb?existing=a+b" },
    "invalid_request",
    "unknown client or unregistered redirect_uri",
  ],
  [
    { response_type: "token", code_challenge_method: "plain" },
    "unsupported_response_type",
    "response_type must be code",
  ],
  [
    { code_challenge_method: "plain", code_challenge: "bad" },
    "invalid_request",
    "code_challenge_method must be S256",
  ],
  [
    { code_challenge: "A".repeat(42), resource: "bad" },
    "invalid_request",
    "code_challenge is missing or malformed",
  ],
  [{ resource: "bad", scope: "unknown" }, "invalid_target", "resource must be the MCP resource"],
  [{ scope: "Board" }, "invalid_scope", "unknown scope"],
];

test("C2-oauth-public: authorize validates in order and forwards first exact query values [phase:2] [slice:oauth]", async () => {
  const server = await boot();
  try {
    const redirect = "https://EXAMPLE.com:443/cb?existing=a+b";
    const registered = await register(server, redirect);
    const client = api(server);
    const fields = {
      client_id: registered.client_id,
      redirect_uri: redirect,
      response_type: "code",
      code_challenge: "A".repeat(43),
      code_challenge_method: "S256",
      scope: "chat\u00a0board chat",
      state: "a +&=😀",
      resource: `${server.origin}/mcp/remote`,
    };
    for (const [changes, errorCode, description] of authorizationCases) {
      const response = await client.call(
        "GET",
        `/oauth/authorize?${new URLSearchParams({ ...fields, ...changes })}`,
        { headers: { origin: "https://client.example" } },
      );
      expect(response.status).toBe(400);
      expect(response.headers.get("location")).toBeNull();
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual({ error: errorCode, error_description: description });
    }
    const query = new URLSearchParams(fields);
    query.append("response_type", "token");
    query.append("state", "ignored");
    query.append("extra", "ignored");
    const approved = await client.call("GET", `/oauth/authorize?${query}`, {
      headers: { origin: "https://client.example", cookie: "harness_session=invalid" },
    });
    expect(approved.status).toBe(302);
    const forward = new URLSearchParams(fields);
    forward.delete("response_type");
    expect(approved.headers.get("location")).toBe(`/#/oauth/consent?${forward}`);
    expect(approved.headers.get("cache-control")).toBe("no-store");
  } finally {
    await server.stop();
  }
});
