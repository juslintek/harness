import type { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import type { AccountView } from "../../src/shared/accounts";
import { type Api, api } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot, commandFor } from "../kit/server";

const path = "/api/agents/codex/accounts";
const defaultId = "default:codex";

async function expectError(response: Response, status: number, error: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

const body = { label: "Fixture +1" };

async function bootFixture(fixture: string, logoutProof: string) {
  const fake = join(fixture, "fixture-codex");
  writeFileSync(
    fake,
    `#!/bin/sh
[ "$1" = logout ] && [ -f "$CODEX_HOME/fixture-token" ] || exit 1
(cd "$CODEX_HOME" && pwd -P) >> "$FIXTURE_LOGOUT_PROOF"
if [ -f "$CODEX_HOME/fixture-replace" ]; then
  mv "$CODEX_HOME" "$CODEX_HOME.saved" &&
    mkdir "$CODEX_HOME" &&
    printf replacement > "$CODEX_HOME/fixture-marker"
fi
`,
    { mode: 0o700 },
  );
  let ownerSession: SeededSession | undefined;
  let plainSession: SeededSession | undefined;
  let staleSession: SeededSession | undefined;
  const spec = {
    id: "codex",
    name: "Fixture Codex",
    lane: "acp" as const,
    bin: fake,
    args: [],
    versionArgs: [fake, "--version"],
    loginProbe: null,
    loginArgs: null,
    modeOption: null,
    egress: [],
    stateWrite: [],
    weakerNetworkIsolation: false,
    claudeMeta: false,
    mcp: false,
    accountIsolation: true,
    logoutArgs: [fake, "logout"],
  };
  const claude = { ...spec, id: "claude", accountIsolation: false };
  const server = await boot({
    env: { HOME: fixture, CODEX_HOME: fixture, FIXTURE_LOGOUT_PROOF: logoutProof },
    agents: [spec, claude],
    seed(db) {
      ownerSession = seedSession(db, { admin: true, stepUp: true });
      plainSession = seedSession(db, { stepUp: true });
      staleSession = seedSession(db, { admin: true });
      db.run(
        "INSERT INTO agent_accounts (id, runtime, kind, label, state, created_at, updated_at) VALUES (?, 'codex', 'login', 'default', 'active', 1, 1)",
        [defaultId],
      );
    },
  });
  return { server, ownerSession, plainSession, staleSession };
}

async function checkAdmission({
  server,
  ownerSession,
  plainSession,
  staleSession,
}: Awaited<ReturnType<typeof bootFixture>>) {
  const owner = api(server, ownerSession);
  await expectError(await api(server).call("POST", path, { body }), 401, "unauthorized");
  await expectError(await api(server, plainSession).call("POST", path, { body }), 403, "forbidden");
  await expectError(
    await api(server, staleSession).call("POST", path, { body }),
    403,
    "step_up_required",
  );
  const stale = api(server, staleSession);
  const defaultPath = `${path}/${encodeURIComponent(defaultId)}`;
  await expectError(
    await stale.call("PATCH", defaultPath, { body: { enabled: false } }),
    403,
    "step_up_required",
  );
  await expectError(await stale.call("DELETE", defaultPath), 403, "step_up_required");
  expect((await owner.call("POST", path, { body, headers: { origin: null } })).status).toBe(403);
  for (const label of [" bad", "x\n", "x".repeat(65), [65]]) {
    await expectError(await owner.call("POST", path, { body: { label } }), 400, "invalid label");
  }
  await expectError(
    await owner.call("POST", path, { body: { label: "Default" } }),
    409,
    "the label default is reserved for the runtime's own login",
  );
  await expectError(
    await owner.call("POST", "/api/agents/claude/accounts", { body }),
    409,
    "this runtime is not enabled for extra accounts yet",
  );
}

async function addConcurrently(owner: Api, server: Booted): Promise<AccountView> {
  const creates = await Promise.all([
    owner.call("POST", path, { body }),
    owner.call("POST", path, { body }),
  ]);
  const success = creates.find((response) => response.status === 201);
  if (!success) throw new Error(`account creation failed: ${await creates[0].text()}`);
  const duplicate = creates.find((response) => response !== success);
  if (!duplicate) throw new Error("the concurrent account creation did not return");
  await expectError(duplicate, 409, "an account named Fixture +1 already exists for codex");
  const account = (await success.json()) as AccountView;
  expect(account.id).toMatch(
    /^[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/,
  );
  const accountHome = join(server.home, "accounts", account.id);
  expect(account).toEqual({
    id: account.id,
    runtime: "codex",
    kind: "login",
    label: body.label,
    home: accountHome,
    state: "pending",
    identityHint: null,
    maxConcurrent: 1,
    priority: 0,
    exhaustedUntil: null,
    lastProbeAt: null,
    createdAt: expect.any(Number),
    updatedAt: account.createdAt,
  });
  expect(readdirSync(join(server.home, "accounts"))).toEqual([account.id]);
  expect(statSync(accountHome).mode & 0o777).toBe(0o700);
  return account;
}

async function checkPatch(owner: Api, account: AccountView) {
  const accountPath = `${path}/${account.id}`;
  const defaultPath = `${path}/${encodeURIComponent(defaultId)}`;
  await expectError(
    await owner.call("DELETE", defaultPath),
    409,
    "the default account cannot be removed, unlink the runtime instead",
  );
  const kept = await owner.json<AccountView>("PATCH", defaultPath, { body: { enabled: true } });
  expect(kept.state).toBe("active");
  expect(kept.updatedAt).toBe(1);
  await expectError(
    await owner.call("PATCH", accountPath, { body: { enabled: "false" } }),
    400,
    "invalid body",
  );
  await expectError(
    await owner.call("PATCH", `/api/agents/claude/accounts/${account.id}`, {
      body: { enabled: true },
    }),
    404,
    "unknown account",
  );
  const disabled = await owner.json<AccountView>("PATCH", accountPath, {
    body: { enabled: false },
  });
  expect(disabled.state).toBe("disabled");
  expect(await owner.json("PATCH", accountPath, { body: { enabled: false } })).toEqual(disabled);
  expect(
    (await owner.json<AccountView>("PATCH", accountPath, { body: { enabled: true } })).state,
  ).toBe("unknown");
}

async function drainLiveAccount(
  owner: Api,
  db: Database,
  account: AccountView,
  logoutProof: string,
) {
  const accountPath = `${path}/${account.id}`;
  db.run(
    "INSERT INTO runs (id, agent_id, repo, prompt, state, created_at, account_id) VALUES ('fixture-live', 'codex', '/fixture', 'fixture', 'running', 1, ?)",
    [account.id],
  );
  await expectError(
    await owner.call("DELETE", accountPath),
    409,
    "the account has live runs, retry with ?drain=1",
  );
  const drained = await owner.json<AccountView>("DELETE", `${accountPath}?drain=1`);
  expect(drained.state).toBe("removing");
  expect(await owner.json("DELETE", `${accountPath}?drain=1`)).toEqual(drained);
  expect(existsSync(logoutProof)).toBe(false);
  await expectError(
    await owner.call("PATCH", accountPath, { body: { enabled: true } }),
    409,
    "the account is removing",
  );

  db.run("UPDATE runs SET state = 'failed' WHERE id = 'fixture-live'");
}

async function checkHomeProtection(
  owner: Api,
  db: Database,
  account: AccountView,
  accountHome: string,
  outsideMarker: string,
  zig: boolean,
) {
  const accountPath = `${path}/${account.id}`;
  if (zig) {
    db.run("UPDATE agent_accounts SET home = ? WHERE id = ?", [
      `${outsideMarker}.missing`,
      account.id,
    ]);
    await expectError(
      await owner.call("DELETE", accountPath),
      409,
      "the account home is outside the accounts directory, not deleting",
    );
    expect(existsSync(accountHome)).toBe(true);
  }
  db.run("UPDATE agent_accounts SET home = ? WHERE id = ?", [outsideMarker, account.id]);
  await expectError(
    await owner.call("DELETE", accountPath),
    409,
    "the account home is outside the accounts directory, not deleting",
  );
  db.run("UPDATE agent_accounts SET home = ? WHERE id = ?", [accountHome, account.id]);
  rmSync(accountHome, { recursive: true });
  symlinkSync(outsideMarker, accountHome);
  await expectError(
    await owner.call("DELETE", accountPath),
    409,
    "the account home is outside the accounts directory, not deleting",
  );
  rmSync(accountHome);
  mkdirSync(accountHome, { mode: 0o700 });
  writeFileSync(join(accountHome, "fixture-token"), "fake-only");
  symlinkSync(outsideMarker, join(accountHome, "fixture-symlink"));
}

async function removeConcurrently(
  owner: Api,
  account: AccountView,
  accountHome: string,
  outsideMarker: string,
  logoutProof: string,
) {
  const accountPath = `${path}/${account.id}`;
  const deletes = await Promise.all([
    owner.call("DELETE", accountPath),
    owner.call("DELETE", accountPath),
  ]);
  expect(deletes.map((response) => response.status).sort()).toEqual([200, 409]);
  const removed = (await deletes.find((response) => response.ok)?.json()) as AccountView;
  expect(removed).toMatchObject({
    id: account.id,
    state: "removed",
    label: `${body.label}~removed~${account.id}`,
  });
  expect(existsSync(accountHome)).toBe(false);
  expect(readFileSync(outsideMarker, "utf8")).toBe("outside");
  expect(readFileSync(logoutProof, "utf8")).toBe(`${accountHome}\n`);
  await expectError(
    await owner.call("PATCH", accountPath, { body: { enabled: true } }),
    409,
    "the account is removed",
  );
  expect(await owner.json<AccountView[]>("GET", path)).toContainEqual(removed);
  expect((await owner.call("POST", path, { body })).status).toBe(201);
}

function checkAudit(db: Database, account: AccountView) {
  expect(
    db
      .query(
        "SELECT kind, agent, account_id, source FROM events WHERE account_id = ? ORDER BY rowid",
      )
      .all(account.id),
  ).toEqual(
    [
      "account.added",
      "account.disabled",
      "account.enabled",
      "account.removed",
      "account.removed",
    ].map((kind) => ({ kind, agent: "codex", account_id: account.id, source: "accounts" })),
  );
}

async function checkReplacement(owner: Api, server: Booted) {
  const account = await owner.json<AccountView>("POST", path, { body: { label: "Replacement" } });
  const home = join(server.home, "accounts", account.id);
  writeFileSync(join(home, "fixture-token"), "fake-only");
  writeFileSync(join(home, "fixture-replace"), "");
  const accountPath = `${path}/${account.id}`;
  await expectError(
    await owner.call("DELETE", accountPath),
    409,
    "removal failed (the account home changed during logout, not deleting), the account stays in removing",
  );
  expect(readFileSync(join(home, "fixture-marker"), "utf8")).toBe("replacement");
  expect(readFileSync(join(`${home}.saved`, "fixture-token"), "utf8")).toBe("fake-only");
  expect(
    (await owner.json<AccountView[]>("GET", path)).find((row) => row.id === account.id),
  ).toMatchObject({ state: "removing" });
}

test("C2-agent-accounts-mutations [phase:2] [slice:agents] protects isolated account metadata and homes", async () => {
  const fixture = realpathSync(mkdtempSync(join(tmpdir(), "harness-conf-account-")));
  const logoutProof = join(fixture, "logout-proof");
  const outsideMarker = join(fixture, "outside-marker");
  writeFileSync(outsideMarker, "outside");
  let server: Booted | undefined;
  try {
    const booted = await bootFixture(fixture, logoutProof);
    server = booted.server;
    const owner = api(server, booted.ownerSession);
    await checkAdmission(booted);
    const account = await addConcurrently(owner, server);
    const accountHome = join(server.home, "accounts", account.id);
    const target = process.env.HARNESS_TARGET === "zig" ? "zig" : "ts";
    await checkPatch(owner, account);
    const db = openSeedDb(join(server.home, "harness.db"));
    try {
      await drainLiveAccount(owner, db, account, logoutProof);
      await checkHomeProtection(owner, db, account, accountHome, outsideMarker, target === "zig");
      const legacyHome = relative(realpathSync(commandFor(target).cwd), accountHome);
      db.run("UPDATE agent_accounts SET home = ? WHERE id = ?", [legacyHome, account.id]);
      await removeConcurrently(owner, account, accountHome, outsideMarker, logoutProof);
      checkAudit(db, account);
      if (target === "zig") await checkReplacement(owner, server);
    } finally {
      db.close();
    }
  } finally {
    try {
      await server?.stop();
    } finally {
      rmSync(fixture, { recursive: true, force: true });
    }
  }
});
