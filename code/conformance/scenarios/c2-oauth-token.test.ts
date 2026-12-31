import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { headersFor } from "../kit/client";
import { openSeedDb, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const verifier = "v".repeat(43);
const redirect = "https://client.example/callback?kept=1";
const client = "token-client";
const hash = (secret: string): string =>
  new Bun.CryptoHasher("sha256").update(secret).digest("hex");
const challenge = new Bun.CryptoHasher("sha256").update(verifier).digest("base64url");

interface Pair {
  access_token: string;
  token_type: string;
  expires_in: number;
  refresh_token: string;
  scope: string;
}

interface TokenRow {
  hash: string;
  kind: string;
  client_id: string;
  member_id: string;
  org_id: string;
  scopes: string;
  expires_at: number;
  revoked_at: number | null;
  created_at: number;
  family: string;
}

function seedSubject(db: Database): void {
  const human = seedSession(db);
  db.exec(`
    INSERT INTO orgs (id, slug, name, created_at) VALUES
      ('token-org', 'token-org', 'Tokens', 1), ('token-other-org', 'token-other-org', 'Other', 1);
    INSERT INTO oauth_clients (id, name, redirect_uris, created_at) VALUES
      ('token-client', 'Token Client', '["https://client.example/callback?kept=1"]', 1),
      ('token-other-client', 'Other Client', '["https://client.example/callback?kept=1"]', 1);
  `);
  db.run(
    `INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at)
     VALUES ('token-member', 'token-org', 'human', ?, 'token-human', 'Token Human', 'member', 1)`,
    [human.userId],
  );
}

function seedCode(
  db: Database,
  secret: string,
  opts: { expiry?: number; org?: string; challenge?: string; scopes?: string } = {},
): void {
  db.run(
    `INSERT INTO oauth_codes
       (hash, client_id, member_id, org_id, redirect_uri, code_challenge, scopes, expires_at)
     VALUES (?, ?, 'token-member', ?, ?, ?, ?, ?)`,
    [
      hash(secret),
      client,
      opts.org ?? "token-org",
      redirect,
      opts.challenge ?? challenge,
      opts.scopes ?? "board chat",
      opts.expiry ?? Date.now() + 60_000,
    ],
  );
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

function rows(server: Booted, family?: string): TokenRow[] {
  return withDb(server, (db) =>
    family === undefined
      ? db.query<TokenRow, []>("SELECT * FROM oauth_tokens ORDER BY hash").all()
      : db
          .query<TokenRow, [string]>("SELECT * FROM oauth_tokens WHERE family = ? ORDER BY hash")
          .all(hash(family)),
  );
}

function codeUsed(server: Booted, code: string): number | null | undefined {
  return withDb(
    server,
    (db) =>
      db
        .query<{ used_at: number | null }, [string]>(
          "SELECT used_at FROM oauth_codes WHERE hash = ?",
        )
        .get(hash(code))?.used_at,
  );
}

function exchange(code: string): Record<string, string> {
  return {
    grant_type: "authorization_code",
    code,
    client_id: client,
    redirect_uri: redirect,
    code_verifier: verifier,
  };
}

function refresh(secret: string, clientId = client): Record<string, string> {
  return { grant_type: "refresh_token", refresh_token: secret, client_id: clientId };
}

function post(
  server: Booted,
  fields: Record<string, string> | URLSearchParams | FormData,
): Promise<Response> {
  const multipart = fields instanceof FormData;
  const body =
    multipart || fields instanceof URLSearchParams ? fields : new URLSearchParams(fields);
  return fetch(`${server.base}/oauth/token`, {
    method: "POST",
    headers: headersFor(server, undefined, { origin: "https://client.example" }),
    body,
  });
}

async function failure(
  response: Response,
  description: string,
  code = "invalid_grant",
): Promise<void> {
  expect(response.status).toBe(400);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(response.headers.get("pragma")).toBe("no-cache");
  expect(await response.json()).toEqual({ error: code, error_description: description });
}

async function pair(response: Response, scopes = "board chat"): Promise<Pair> {
  expect(response.status).toBe(200);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(response.headers.get("pragma")).toBe("no-cache");
  const issued = (await response.json()) as Pair;
  expect(issued).toEqual({
    access_token: expect.stringMatching(/^[A-Za-z0-9_-]{43}$/),
    token_type: "Bearer",
    expires_in: 3600,
    refresh_token: expect.stringMatching(/^[A-Za-z0-9_-]{43}$/),
    scope: scopes,
  });
  expect(issued.access_token).not.toBe(issued.refresh_token);
  return issued;
}

function assertPairRows(server: Booted, code: string, issued: Pair): void {
  const stored = rows(server, code);
  for (const [kind, secret, ttl] of [
    ["access", issued.access_token, 3_600_000],
    ["refresh", issued.refresh_token, 2_592_000_000],
  ] as const) {
    const token = stored.find((row) => row.hash === hash(secret));
    expect(token).toEqual({
      hash: hash(secret),
      kind,
      client_id: client,
      member_id: "token-member",
      org_id: "token-org",
      scopes: issued.scope,
      expires_at: expect.any(Number),
      revoked_at: null,
      created_at: expect.any(Number),
      family: hash(code),
    });
    if (!token) throw new Error(`missing ${kind} token`);
    expect(token.expires_at - token.created_at).toBe(ttl);
  }
}

async function assertWrongRefreshClient(
  server: Booted,
  secret: string,
  expected: string,
): Promise<void> {
  const unchanged = rows(server);
  await failure(await post(server, refresh(secret, "token-other-client")), expected);
  expect(rows(server)).toEqual(unchanged);
}

async function assertCodeReplay(server: Booted): Promise<void> {
  await pair(await post(server, exchange("code-replay")));
  await failure(await post(server, exchange("code-replay")), "code is unknown, used or expired");
  expect(rows(server, "code-replay").every((row) => row.revoked_at !== null)).toBe(true);
  const simultaneous = await Promise.all([
    post(server, exchange("simultaneous-code")),
    post(server, exchange("simultaneous-code")),
  ]);
  expect(simultaneous.map((response) => response.status).sort()).toEqual([200, 400]);
  for (const response of simultaneous) await response.text();
  expect(rows(server, "simultaneous-code")).toHaveLength(2);
  expect(rows(server, "simultaneous-code").every((row) => row.revoked_at !== null)).toBe(true);
  const issued = await pair(await post(server, exchange("simultaneous-refresh")));
  const rotations = await Promise.all([
    post(server, refresh(issued.refresh_token)),
    post(server, refresh(issued.refresh_token)),
  ]);
  expect(rotations.map((response) => response.status).sort()).toEqual([200, 400]);
  for (const response of rotations) await response.text();
  expect(rows(server, "simultaneous-refresh")).toHaveLength(4);
  expect(rows(server, "simultaneous-refresh").every((row) => row.revoked_at !== null)).toBe(true);
}

test("C2-oauth-token: exchange, rotation, wrong client and replay revoke the family [phase:2] [slice:oauth]", async () => {
  const server = await boot({
    seed(db) {
      seedSubject(db);
      seedCode(db, "lifecycle-code");
      seedCode(db, "code-replay");
      seedCode(db, "simultaneous-code");
      seedCode(db, "simultaneous-refresh");
    },
  });
  try {
    const issued = await pair(
      await post(server, {
        ...exchange("lifecycle-code"),
        resource: `${server.origin}/mcp/remote`,
      }),
    );
    assertPairRows(server, "lifecycle-code", issued);
    expect(codeUsed(server, "lifecycle-code")).toEqual(expect.any(Number));
    await assertWrongRefreshClient(server, issued.refresh_token, "client mismatch");
    const unchanged = rows(server);
    await failure(await post(server, refresh(issued.access_token)), "unknown refresh token");
    expect(rows(server)).toEqual(unchanged);

    const rotated = await pair(
      await post(server, {
        ...refresh(issued.refresh_token),
        scope: "board",
        resource: "https://ignored.example",
      }),
    );
    assertPairRows(server, "lifecycle-code", rotated);
    expect(rows(server, "lifecycle-code")).toHaveLength(4);
    expect(
      rows(server, "lifecycle-code").find((row) => row.hash === hash(issued.refresh_token))
        ?.revoked_at,
    ).toEqual(expect.any(Number));
    await assertWrongRefreshClient(server, issued.refresh_token, "unknown refresh token");
    await failure(
      await post(server, refresh(issued.refresh_token)),
      "refresh token was already used",
    );
    expect(rows(server, "lifecycle-code").every((row) => row.revoked_at !== null)).toBe(true);
    await failure(
      await post(server, refresh(rotated.refresh_token)),
      "refresh token was already used",
    );

    await assertCodeReplay(server);
  } finally {
    await server.stop();
  }
});

const invalidCases = [
  ["wrong-client", { client_id: "token-other-client" }, "client mismatch", "invalid_grant"],
  ["missing-client", { client_id: undefined }, "client mismatch", "invalid_grant"],
  [
    "wrong-redirect",
    { redirect_uri: "https://wrong.example" },
    "redirect_uri mismatch",
    "invalid_grant",
  ],
  [
    "wrong-verifier",
    { code_verifier: "x".repeat(43) },
    "code_verifier does not match",
    "invalid_grant",
  ],
  [
    "short-verifier",
    { code_verifier: "v".repeat(42) },
    "code_verifier does not match",
    "invalid_grant",
  ],
  [
    "long-verifier",
    { code_verifier: "v".repeat(129) },
    "code_verifier does not match",
    "invalid_grant",
  ],
  [
    "invalid-verifier",
    { code_verifier: "+".repeat(43) },
    "code_verifier does not match",
    "invalid_grant",
  ],
  [
    "wrong-resource",
    { resource: "https://wrong.example/mcp/remote" },
    "resource must be the MCP resource",
    "invalid_target",
  ],
] as const;

test("C2-oauth-token: failed code validation burns once and keeps exact OAuth errors [phase:2] [slice:oauth]", async () => {
  const server = await boot({
    seed(db) {
      seedSubject(db);
      for (const [code] of invalidCases) seedCode(db, code);
      seedCode(db, "expired-code", { expiry: 1 });
      seedCode(db, "org-mismatch", { org: "token-other-org" });
      seedCode(db, "non-human-code");
      seedCode(db, "missing-user-code");
      seedCode(db, "deleted-member-code");
    },
  });
  try {
    for (const fields of [{}, { grant_type: "password" }, { grant_type: "AUTHORIZATION_CODE" }]) {
      await failure(await post(server, fields), "unsupported grant_type", "unsupported_grant_type");
    }
    await failure(await post(server, exchange("unknown")), "code is unknown, used or expired");
    const missingCode = exchange("missing");
    delete missingCode.code;
    await failure(await post(server, missingCode), "code is unknown, used or expired");
    for (const [code, replacements, description, error] of invalidCases) {
      const fields: Record<string, string | undefined> = { ...exchange(code), ...replacements };
      const form = Object.fromEntries(
        Object.entries(fields).filter((entry): entry is [string, string] => entry[1] !== undefined),
      );
      await failure(await post(server, form), description, error);
      expect(codeUsed(server, code)).toEqual(expect.any(Number));
      await failure(await post(server, exchange(code)), "code is unknown, used or expired");
    }
    await failure(await post(server, exchange("expired-code")), "code is unknown, used or expired");
    expect(codeUsed(server, "expired-code")).toEqual(expect.any(Number));
    await failure(await post(server, exchange("org-mismatch")), "member left the org");
    expect(codeUsed(server, "org-mismatch")).toEqual(expect.any(Number));
    withDb(server, (db) =>
      db.exec("UPDATE members SET kind = 'agent', agent_id = 'fixture' WHERE id = 'token-member'"),
    );
    await failure(await post(server, exchange("non-human-code")), "member left the org");
    expect(codeUsed(server, "non-human-code")).toEqual(expect.any(Number));
    withDb(server, (db) =>
      db.exec(
        "UPDATE members SET kind = 'human', user_id = 'missing-user' WHERE id = 'token-member'",
      ),
    );
    await failure(await post(server, exchange("missing-user-code")), "member left the org");
    withDb(server, (db) => db.exec("DELETE FROM members WHERE id = 'token-member'"));
    await failure(
      await post(server, exchange("deleted-member-code")),
      "code is unknown, used or expired",
    );
    expect(rows(server)).toEqual([]);
  } finally {
    await server.stop();
  }
});

async function assertExpiredRefresh(server: Booted, expired: Pair): Promise<void> {
  withDb(server, (db) =>
    db.run("UPDATE oauth_tokens SET expires_at = 1 WHERE hash = ?", [hash(expired.refresh_token)]),
  );
  await failure(await post(server, refresh(expired.refresh_token)), "refresh token expired");
  expect(rows(server, "expire-refresh").find((row) => row.kind === "refresh")?.revoked_at).toEqual(
    expect.any(Number),
  );
  expect(
    rows(server, "expire-refresh").find((row) => row.kind === "access")?.revoked_at,
  ).toBeNull();
}

test("C2-oauth-token: refresh expiry, removed membership and failed pair insertion preserve claims [phase:2] [slice:oauth]", async () => {
  const server = await boot({
    seed(db) {
      seedSubject(db);
      for (const code of ["expire-refresh", "depart-refresh", "failed-code", "failed-refresh"])
        seedCode(db, code);
    },
  });
  try {
    const expired = await pair(await post(server, exchange("expire-refresh")));
    const departing = await pair(await post(server, exchange("depart-refresh")));
    const insertion = await pair(await post(server, exchange("failed-refresh")));
    await assertExpiredRefresh(server, expired);
    withDb(server, (db) =>
      db.exec(
        "CREATE TRIGGER token_pair_failure BEFORE INSERT ON oauth_tokens WHEN NEW.kind = 'refresh' BEGIN SELECT RAISE(ABORT, 'fixture pair failure'); END",
      ),
    );
    expect((await post(server, exchange("failed-code"))).status).toBe(500);
    expect(codeUsed(server, "failed-code")).toEqual(expect.any(Number));
    expect(rows(server, "failed-code")).toEqual([]);
    expect((await post(server, refresh(insertion.refresh_token))).status).toBe(500);
    expect(rows(server, "failed-refresh")).toHaveLength(2);
    expect(
      rows(server, "failed-refresh").find((row) => row.kind === "refresh")?.revoked_at,
    ).toEqual(expect.any(Number));
    withDb(server, (db) => {
      db.exec(
        "DROP TRIGGER token_pair_failure; UPDATE members SET user_id = 'missing-user' WHERE id = 'token-member'",
      );
    });
    await failure(await post(server, refresh(departing.refresh_token)), "member left the org");
    expect(rows(server, "depart-refresh")).toHaveLength(2);
    expect(
      rows(server, "depart-refresh").find((row) => row.kind === "refresh")?.revoked_at,
    ).toEqual(expect.any(Number));
    await failure(
      await post(server, refresh(departing.refresh_token)),
      "refresh token was already used",
    );
    expect(rows(server, "depart-refresh").every((row) => row.revoked_at !== null)).toBe(true);
    withDb(server, (db) => db.exec("DELETE FROM members WHERE id = 'token-member'"));
    await failure(await post(server, refresh(insertion.refresh_token)), "unknown refresh token");
    expect(rows(server)).toEqual([]);
  } finally {
    await server.stop();
  }
});

async function assertUnreadForms(server: Booted): Promise<void> {
  const fileGrant = new FormData();
  for (const [key, value] of Object.entries(exchange("file-grant"))) fileGrant.append(key, value);
  fileGrant.append("grant_type", new File(["authorization_code"], "grant.txt"));
  await failure(await post(server, fileGrant), "unsupported grant_type", "unsupported_grant_type");
  expect(codeUsed(server, "file-grant")).toBeNull();
  const fileCode = new FormData();
  for (const [key, value] of Object.entries(exchange("file-code"))) fileCode.append(key, value);
  fileCode.append("code", new File(["file-code"], "code.txt"));
  await failure(await post(server, fileCode), "code is unknown, used or expired");
  expect(codeUsed(server, "file-code")).toBeNull();

  for (const [contentType, body] of [
    ["application/json", JSON.stringify(exchange("file-grant"))],
    ["text/plain", new URLSearchParams(exchange("file-grant")).toString()],
    ["multipart/form-data; boundary=broken", "broken"],
    [
      "multipart/form-data; boundary=fixture",
      '--fixture\r\nContent-Disposition: form-data; name="grant_type"\r\n\r\nauthorization_code\r\n',
    ],
  ] as const) {
    await failure(
      await fetch(`${server.base}/oauth/token`, {
        method: "POST",
        headers: headersFor(server, undefined, { "content-type": contentType }),
        body,
      }),
      "unsupported grant_type",
      "unsupported_grant_type",
    );
  }
  expect(codeUsed(server, "file-grant")).toBeNull();
}

test("C2-oauth-token: form duplicates, multipart files, arrays and unsupported content [phase:2] [slice:oauth]", async () => {
  const server = await boot({
    seed(db) {
      seedSubject(db);
      for (const code of [
        "duplicates",
        "multipart",
        "file-verifier",
        "array-verifier",
        "file-grant",
        "file-code",
      ])
        seedCode(db, code);
    },
  });
  try {
    const duplicates = new URLSearchParams({
      grant_type: "unsupported",
      code: "wrong",
      client_id: "wrong",
    });
    for (let index = 0; index < 24; index++) duplicates.append("unused", String(index));
    for (const [key, value] of Object.entries(exchange("duplicates")))
      duplicates.append(key, value);
    await pair(await post(server, duplicates));
    const multipart = new FormData();
    multipart.append("grant_type", new File(["unsupported"], "grant.txt"));
    for (let index = 0; index < 24; index++) multipart.append("unused", String(index));
    for (const [key, value] of Object.entries(exchange("multipart"))) multipart.append(key, value);
    await pair(await post(server, multipart));

    const fileVerifier = new FormData();
    for (const [key, value] of Object.entries(exchange("file-verifier")))
      fileVerifier.append(key, value);
    fileVerifier.append("code_verifier", new File([verifier], "verifier.txt"));
    await failure(await post(server, fileVerifier), "code_verifier does not match");
    expect(codeUsed(server, "file-verifier")).toEqual(expect.any(Number));
    const arrayVerifier = new URLSearchParams(exchange("array-verifier"));
    arrayVerifier.delete("code_verifier");
    arrayVerifier.append("code_verifier[]", verifier);
    await failure(await post(server, arrayVerifier), "code_verifier does not match");
    await assertUnreadForms(server);
  } finally {
    await server.stop();
  }
});

async function postRaw(server: Booted, body: string, contentType: string): Promise<Response> {
  return fetch(`${server.base}/oauth/token`, {
    method: "POST",
    headers: headersFor(server, undefined, { "content-type": contentType }),
    body,
  });
}

async function postMultipart(server: Booted, code: string, envelope: boolean): Promise<Response> {
  const boundary = "token-fixture-boundary";
  const body = Object.entries(exchange(code))
    .map(
      ([key, value]) =>
        `--${boundary}\r\nContent-Disposition: form-data; name="${key}"\r\n\r\n${value}\r\n`,
    )
    .join("");
  return postRaw(
    server,
    envelope ? `preamble\r\n${body}--${boundary}--\r\nepilogue` : `${body}--${boundary}--`,
    `Multipart/Form-Data; charset=utf-8; boundary="${boundary}"; unused=yes`,
  );
}

test("C2-oauth-token: form encoding and full verifier alphabet interoperate [phase:2] [slice:oauth]", async () => {
  const longVerifier = "-._~".repeat(32);
  const server = await boot({
    seed(db) {
      seedSubject(db);
      seedCode(db, "unicode-�-�-code");
      seedCode(db, "no-crlf");
      seedCode(db, "mime-envelope");
      seedCode(db, "long-valid", {
        challenge: new Bun.CryptoHasher("sha256").update(longVerifier).digest("base64url"),
        scopes: "chat board",
      });
      seedCode(db, "array-grant");
    },
  });
  try {
    await pair(
      await post(server, { ...exchange("long-valid"), code_verifier: longVerifier }),
      "chat board",
    );
    const encoded = new URLSearchParams(exchange("unicode-�-�-code")).toString();
    await pair(
      await postRaw(
        server,
        encoded.replaceAll("%EF%BF%BD", "%FF"),
        "application/x-www-form-urlencoded",
      ),
    );
    await pair(await postMultipart(server, "no-crlf", false));
    await pair(await postMultipart(server, "mime-envelope", true));
    const arrayGrant = new URLSearchParams(exchange("array-grant"));
    arrayGrant.delete("grant_type");
    arrayGrant.append("grant_type[]", "authorization_code");
    await failure(
      await post(server, arrayGrant),
      "unsupported grant_type",
      "unsupported_grant_type",
    );
    expect(codeUsed(server, "array-grant")).toBeNull();
  } finally {
    await server.stop();
  }
});
