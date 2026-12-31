import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { createSoftAuthenticator } from "../../src/server/test-support/soft-authenticator";
import { type Api, api, headersFor } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const title = "C2-oauth-consent [phase:2] [slice:oauth]";
const redirectUri = "https://client.example/callback?kept=1&state=old&iss=old";
const verifier = "v".repeat(43);
const challenge = new Bun.CryptoHasher("sha256").update(verifier).digest("base64url");
const hash = (secret: string) => new Bun.CryptoHasher("sha256").update(secret).digest("hex");
type Authenticator = ReturnType<typeof createSoftAuthenticator>;
type Options = Parameters<Authenticator["get"]>[0] & { challengeId: string };
interface Grant {
  client_id: string;
  redirect_uri: string;
  code_challenge: string;
  code_challenge_method: string;
  scope?: string;
  state?: string;
  resource: string;
  org_id: string;
  granted: string[];
}
interface Fixture {
  server: Booted;
  owner: Api;
  session: SeededSession;
  otherSession: SeededSession;
  stranger: SeededSession;
  authn: Authenticator;
  grant: Grant;
}
function withDb<T>(server: Booted, read: (db: Database) => T): T {
  const db = openSeedDb(join(server.home, "harness.db"));
  try {
    db.exec("PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;");
    return read(db);
  } finally {
    db.close();
  }
}
async function error(response: Response, status: number, message: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error: message });
}
async function registerPasskey(owner: Api, authn: Authenticator): Promise<void> {
  const registration = await owner.json<
    Parameters<Authenticator["create"]>[0] & { challengeId: string }
  >("POST", "/api/auth/passkeys/options", { body: {} });
  expect(
    (
      await owner.call("POST", "/api/auth/passkeys/verify", {
        body: {
          challengeId: registration.challengeId,
          response: await authn.create(registration),
          name: "Consent fixture",
        },
      })
    ).status,
  ).toBe(200);
}
async function fixture(): Promise<Fixture> {
  let session!: SeededSession;
  let otherSession!: SeededSession;
  let stranger!: SeededSession;
  const server = await boot({
    seed(db) {
      session = seedSession(db, { stepUp: true });
      stranger = seedSession(db, { stepUp: true });
      otherSession = seedSession(db, { stepUp: true });
      db.run("UPDATE sessions SET user_id = ? WHERE id = ?", [
        session.userId,
        otherSession.sessionId,
      ]);
      db.exec(`INSERT INTO orgs (id, slug, name, created_at)
      VALUES ('consent-org', 'consent', 'Consent', 1), ('consent-other', 'other', 'Other', 1)`);
      db.run(
        `INSERT INTO members
      (id, org_id, kind, user_id, handle, display_name, role, created_at)
      VALUES ('consent-human', 'consent-org', 'human', ?, 'owner', 'Owner', 'owner', 1),
             ('consent-other-human', 'consent-other', 'human', ?, 'owner', 'Owner', 'owner', 1)`,
        [session.userId, session.userId],
      );
    },
  });
  try {
    const owner = api(server, session);
    const authn = createSoftAuthenticator({ id: "localhost", origin: server.origin });
    await registerPasskey(owner, authn);
    const registered = await api(server).call("POST", "/oauth/register", {
      body: { client_name: "Consent Client", redirect_uris: [redirectUri] },
    });
    expect(registered.status).toBe(201);
    const { client_id } = (await registered.json()) as { client_id: string };
    return {
      server,
      owner,
      session,
      otherSession,
      stranger,
      authn,
      grant: {
        client_id,
        redirect_uri: redirectUri,
        code_challenge: challenge,
        code_challenge_method: "S256",
        resource: `${server.origin}/mcp/remote`,
        org_id: "consent-org",
        granted: ["chat", "board"],
        state: 'state +&="😀',
      },
    };
  } catch (failure) {
    await server.stop();
    throw failure;
  }
}
function grantHash(grant: Grant): string {
  return hash(
    JSON.stringify([
      grant.client_id,
      grant.redirect_uri,
      grant.code_challenge,
      grant.code_challenge_method,
      grant.scope ?? null,
      grant.state ?? null,
      grant.resource,
      grant.org_id,
      grant.granted,
    ]),
  );
}
async function proof(fixture: Fixture, grant = fixture.grant) {
  const options = await fixture.owner.json<Options>("POST", "/oauth/consent/options", {
    body: grant,
  });
  expect(options.userVerification).toBe("required");
  expect(options.allowCredentials).toHaveLength(1);
  const binding = withDb(fixture.server, (db) =>
    db
      .query<
        { grant_hash: string; session_id: string; user_id: string; verified_at: number | null },
        [string]
      >(
        "SELECT grant_hash, session_id, user_id, verified_at FROM oauth_consent_challenges WHERE challenge_id = ?",
      )
      .get(options.challengeId),
  );
  expect(binding).toEqual({
    grant_hash: grantHash(grant),
    session_id: fixture.session.sessionId,
    user_id: fixture.session.userId,
    verified_at: null,
  });
  return { challengeId: options.challengeId, response: await fixture.authn.get(options) };
}
async function verified(fixture: Fixture, grant = fixture.grant): Promise<void> {
  const assertion = await proof(fixture, grant);
  const response = await fixture.owner.call("POST", "/oauth/consent/verify", {
    body: { ...grant, ...assertion },
  });
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({ ok: true });
}
async function approve(fixture: Fixture, grant = fixture.grant): Promise<string> {
  const response = await fixture.owner.call("POST", "/oauth/consent", { body: grant });
  expect(response.status).toBe(200);
  const { redirect } = (await response.json()) as { redirect: string };
  const url = new URL(redirect);
  expect(url.searchParams.get("state")).toBe(grant.state ?? "old");
  expect(url.searchParams.get("iss")).toBe(fixture.server.origin);
  expect(url.searchParams.get("kept")).toBe("1");
  const code = url.searchParams.get("code");
  expect(code).toMatch(/^[A-Za-z0-9_-]{43}$/);
  if (!code) throw new Error("missing authorization code");
  const stored = withDb(fixture.server, (db) =>
    db
      .query<{ scopes: string; used_at: number | null; member_id: string }, [string]>(
        "SELECT scopes, used_at, member_id FROM oauth_codes WHERE hash = ?",
      )
      .get(hash(code)),
  );
  expect(stored).toEqual({
    scopes: grant.granted.join(" "),
    used_at: null,
    member_id: "consent-human",
  });
  return code;
}
async function exchange(fixture: Fixture, code: string): Promise<string> {
  const response = await fetch(`${fixture.server.base}/oauth/token`, {
    method: "POST",
    headers: headersFor(fixture.server, undefined),
    body: new URLSearchParams({
      grant_type: "authorization_code",
      client_id: fixture.grant.client_id,
      redirect_uri: redirectUri,
      code,
      code_verifier: verifier,
      resource: fixture.grant.resource,
    }),
  });
  expect(response.status).toBe(200);
  const tokens = (await response.json()) as { access_token: string; scope: string };
  expect(tokens.scope).toBe("chat board");
  return tokens.access_token;
}
async function remote(fixture: Fixture, accessToken: string): Promise<void> {
  const client = new Client({ name: "consent-conformance", version: "1" });
  try {
    await client.connect(
      new StreamableHTTPClientTransport(new URL(`${fixture.server.base}/mcp/remote`), {
        requestInit: {
          headers: headersFor(fixture.server, undefined, {
            authorization: `Bearer ${accessToken}`,
          }),
        },
      }),
    );
    const listed = await client.listTools();
    expect(listed.tools.some((tool) => tool.name === "board_list")).toBe(true);
    const tasks = await client.callTool({ name: "board_list", arguments: {} });
    expect(tasks.isError).not.toBe(true);
  } finally {
    await client.close();
  }
}

test(`${title} full WebAuthn consent, code exchange and remote MCP`, async () => {
  const fixtureState = await fixture();
  try {
    const { owner, grant, server } = fixtureState;
    await error(
      await owner.call("POST", "/oauth/consent", { body: grant }),
      403,
      "step_up_required",
    );
    await verified(fixtureState);
    const code = await approve(fixtureState);
    await error(
      await owner.call("POST", "/oauth/consent", { body: grant }),
      403,
      "step_up_required",
    );
    expect(
      withDb(server, (db) => db.query("SELECT 1 FROM oauth_consent_challenges").all()),
    ).toHaveLength(0);
    await remote(fixtureState, await exchange(fixtureState, code));
  } finally {
    await fixtureState.server.stop();
  }
});

async function expiredProofs(fixtureState: Fixture): Promise<void> {
  const { owner, grant, server } = fixtureState;
  const expiring = await proof(fixtureState);
  withDb(server, (db) =>
    db.run("UPDATE oauth_consent_challenges SET expires_at = 1 WHERE challenge_id = ?", [
      expiring.challengeId,
    ]),
  );
  await error(
    await owner.call("POST", "/oauth/consent/verify", { body: { ...grant, ...expiring } }),
    403,
    "step_up_required",
  );
  await verified(fixtureState);
  withDb(server, (db) => db.exec("UPDATE oauth_consent_challenges SET expires_at = 1"));
  await error(await owner.call("POST", "/oauth/consent", { body: grant }), 403, "step_up_required");
}

test(`${title} exact grant, session, user and expiry bindings cannot replay`, async () => {
  const fixtureState = await fixture();
  try {
    const { owner, grant, server, otherSession, stranger } = fixtureState;
    const assertion = await proof(fixtureState);
    for (const change of [
      { client_id: "other" },
      { redirect_uri: `${redirectUri}/other` },
      { code_challenge: "A".repeat(43) },
      { code_challenge_method: "plain" },
      { scope: "chat board" },
      { state: "changed" },
      { resource: "https://other/mcp/remote" },
      { org_id: "consent-other" },
      { granted: ["board", "chat"] },
    ])
      await error(
        await owner.call("POST", "/oauth/consent/verify", {
          body: { ...grant, ...change, ...assertion },
        }),
        403,
        "step_up_required",
      );
    for (const session of [otherSession, stranger])
      await error(
        await api(server, session).call("POST", "/oauth/consent/verify", {
          body: { ...grant, ...assertion },
        }),
        403,
        "step_up_required",
      );
    await error(
      await owner.call("POST", "/oauth/consent/verify", {
        body: { ...grant, ...assertion, challengeId: "not-a-uuid" },
      }),
      403,
      "step_up_required",
    );
    expect(
      (await owner.call("POST", "/oauth/consent/verify", { body: { ...grant, ...assertion } }))
        .status,
    ).toBe(200);
    await error(
      await owner.call("POST", "/oauth/consent/verify", { body: { ...grant, ...assertion } }),
      403,
      "step_up_required",
    );
    await error(
      await api(server, otherSession).call("POST", "/oauth/consent", { body: grant }),
      403,
      "step_up_required",
    );
    await error(
      await owner.call("POST", "/oauth/consent", { body: { ...grant, granted: ["board"] } }),
      403,
      "step_up_required",
    );
    await approve(fixtureState);
    await expiredProofs(fixtureState);
  } finally {
    await fixtureState.server.stop();
  }
});

test(`${title} membership and requested subset errors precede proof consumption`, async () => {
  const fixtureState = await fixture();
  try {
    const { owner, grant, server, stranger } = fixtureState;
    for (const path of ["/oauth/consent/options", "/oauth/consent"]) {
      await error(
        await owner.call("POST", path, {
          body: { ...grant, client_id: "unknown", scope: "unknown" },
        }),
        400,
        "unknown client or unregistered redirect_uri",
      );
      await error(
        await owner.call("POST", path, { body: { ...grant, code_challenge_method: "plain" } }),
        400,
        "code_challenge_method must be S256",
      );
      await error(
        await owner.call("POST", path, { body: { ...grant, scope: "chat", granted: ["board"] } }),
        400,
        "granted scopes exceed the request",
      );
      await error(
        await api(server, stranger).call("POST", path, { body: grant }),
        403,
        "forbidden",
      );
    }
    await verified(fixtureState);
    withDb(server, (db) => db.exec("DELETE FROM members WHERE id = 'consent-human'"));
    await error(await owner.call("POST", "/oauth/consent", { body: grant }), 403, "forbidden");
    expect(withDb(server, (db) => db.query("SELECT 1 FROM oauth_codes").all())).toHaveLength(0);
    expect(
      withDb(server, (db) =>
        db.query("SELECT 1 FROM oauth_consent_challenges WHERE verified_at IS NOT NULL").all(),
      ),
    ).toHaveLength(1);
  } finally {
    await fixtureState.server.stop();
  }
});

test(`${title} null and malformed bodies, exact redirect and denial`, async () => {
  const fixtureState = await fixture();
  try {
    const { owner, grant, server } = fixtureState;
    const invalid = [
      null,
      [],
      {},
      { ...grant, scope: null },
      { ...grant, state: null },
      { ...grant, granted: [] },
      { ...grant, granted: ["chat", "board", "chat"] },
      { ...grant, granted: ["unknown"] },
      { ...grant, client_id: "😀".repeat(101) },
      { ...grant, org_id: 1 },
    ];
    for (const path of ["/oauth/consent/options", "/oauth/consent", "/oauth/consent/verify"])
      for (const body of invalid)
        await error(await owner.call("POST", path, { body }), 400, "invalid body");
    for (const path of [
      "/oauth/consent/options",
      "/oauth/consent/verify",
      "/oauth/consent",
      "/oauth/deny",
    ]) {
      expect((await api(server).call("POST", path, { body: grant })).status).toBe(401);
      expect(
        (
          await owner.call("POST", path, {
            body: grant,
            headers: { origin: "https://evil.example" },
          })
        ).status,
      ).toBe(403);
    }
    await error(
      await owner.call("POST", "/oauth/deny", {
        body: { ...grant, redirect_uri: `${redirectUri}/` },
      }),
      400,
      "unknown client or unregistered redirect_uri",
    );
    const denied = await owner.json<{ redirect: string }>("POST", "/oauth/deny", { body: grant });
    const expected = new URL(redirectUri);
    expected.searchParams.set("error", "access_denied");
    expected.searchParams.set("state", grant.state ?? "");
    expected.searchParams.set("iss", server.origin);
    expect(denied.redirect).toBe(expected.toString());
    expect(withDb(server, (db) => db.query("SELECT 1 FROM oauth_codes").all())).toHaveLength(0);
  } finally {
    await fixtureState.server.stop();
  }
});

test(`${title} duplicate granted scopes and absent optional fields keep canonical binding`, async () => {
  const fixtureState = await fixture();
  try {
    const grant = { ...fixtureState.grant, granted: ["chat", "chat"] };
    delete grant.state;
    await verified(fixtureState, grant);
    await approve(fixtureState, grant);
    const empty = { ...grant, scope: "", state: "" };
    await verified(fixtureState, empty);
    await approve(fixtureState, empty);
  } finally {
    await fixtureState.server.stop();
  }
});

test(`${title} assertion failure, unverified grant and failed code insertion preserve consent claims`, async () => {
  const fixtureState = await fixture();
  try {
    const { owner, grant, server, authn } = fixtureState;
    const options = await owner.json<Options>("POST", "/oauth/consent/options", { body: grant });
    await error(
      await owner.call("POST", "/oauth/consent", { body: grant }),
      403,
      "step_up_required",
    );
    const response = await authn.get(options, { userVerified: false });
    await error(
      await owner.call("POST", "/oauth/consent/verify", {
        body: { ...grant, challengeId: options.challengeId, response },
      }),
      401,
      "step-up failed",
    );
    await verified(fixtureState);
    withDb(server, (db) =>
      db.exec(
        "CREATE TRIGGER consent_code_failure BEFORE INSERT ON oauth_codes BEGIN SELECT RAISE(ABORT, 'fixture insertion failure'); END",
      ),
    );
    expect((await owner.call("POST", "/oauth/consent", { body: grant })).status).toBe(500);
    expect(
      withDb(server, (db) =>
        db.query("SELECT 1 FROM oauth_consent_challenges WHERE verified_at IS NOT NULL").all(),
      ),
    ).toHaveLength(1);
    withDb(server, (db) => db.exec("DROP TRIGGER consent_code_failure"));
    const responses = await Promise.all([
      owner.call("POST", "/oauth/consent", { body: grant }),
      owner.call("POST", "/oauth/consent", { body: grant }),
    ]);
    expect(responses.map((response) => response.status).sort()).toEqual([200, 403]);
    for (const response of responses) await response.text();
    expect(withDb(server, (db) => db.query("SELECT 1 FROM oauth_codes").all())).toHaveLength(1);
  } finally {
    await fixtureState.server.stop();
  }
});

test(`${title} denial retains WHATWG URL serialization for every registered redirect`, async () => {
  const fixtureState = await fixture();
  try {
    const { owner, grant, server } = fixtureState;
    for (const redirect of [
      "HTTPS://Example.COM:443/a/../callback?foo=%20&error=old&error=second#fragment",
      "harness://HOST/cb?x=~",
      "https://例え.テスト/callback?x=a%20b",
      "https://example.com:443",
      "https://[::1]:443/a?x=a%20b",
    ]) {
      withDb(server, (db) =>
        db.run("UPDATE oauth_clients SET redirect_uris = ? WHERE id = ?", [
          JSON.stringify([redirect]),
          grant.client_id,
        ]),
      );
      const denied = await owner.json<{ redirect: string }>("POST", "/oauth/deny", {
        body: { client_id: grant.client_id, redirect_uri: redirect, state: "" },
      });
      const expected = new URL(redirect);
      expected.searchParams.set("error", "access_denied");
      expected.searchParams.set("state", "");
      expected.searchParams.set("iss", server.origin);
      expect(denied.redirect).toBe(expected.toString());
    }
  } finally {
    await fixtureState.server.stop();
  }
});

test(`${title} renews browser cookies on protected OAuth paths only`, async () => {
  const { server, owner, session } = await fixture();
  const previous = Date.now() - 2 * 60 * 60 * 1000;
  const ageSession = () =>
    withDb(server, (db) => {
      db.run("UPDATE sessions SET last_seen_at = ?, expires_at = ? WHERE id = ?", [
        previous,
        Date.now() + 60_000,
        session.sessionId,
      ]);
    });
  try {
    for (const path of [
      "/oauth/consent",
      "/oauth/consent/options",
      "/oauth/consent/verify",
      "/oauth/deny",
    ]) {
      ageSession();
      const response = await owner.call("GET", path);
      expect(response.status).toBe(404);
      expect(response.headers.get("set-cookie")).toContain(session.token);
      expect(response.headers.get("set-cookie")).toContain("HttpOnly");
      expect(response.headers.get("set-cookie")).toContain("SameSite=Strict");
      const stored = withDb(server, (db) =>
        db
          .query<{ last_seen_at: number }, [string]>(
            "SELECT last_seen_at FROM sessions WHERE id = ?",
          )
          .get(session.sessionId),
      );
      expect(stored?.last_seen_at).toBeGreaterThan(previous);
    }
    for (const path of ["/oauth/deny/", "/oauth/authorize"]) {
      ageSession();
      const response = await owner.call("GET", path);
      expect(response.headers.get("set-cookie")).toBeNull();
      const stored = withDb(server, (db) =>
        db
          .query<{ last_seen_at: number }, [string]>(
            "SELECT last_seen_at FROM sessions WHERE id = ?",
          )
          .get(session.sessionId),
      );
      expect(stored?.last_seen_at).toBe(previous);
    }
  } finally {
    await server.stop();
  }
});
