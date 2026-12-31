import { expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AccountView } from "../../src/shared/accounts";
import { type Api, api, until } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const accounts = "/api/agents/codex/accounts";
const defaultProbe = `${accounts}/default%3Acodex/test`;
const fakeSecret = "sensitivefixturesecret";

async function expectError(response: Response, status: number, error: string) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

function writeProbe(fake: string) {
  writeFileSync(
    fake,
    `#!/bin/sh
if [ "$1" = claude ]; then
  printf '%s' '{"loggedIn":true,"subscriptionType":"Max 20x","orgName":"fixture@example.invalid","accessToken":"${fakeSecret}"}'
  exit 0
fi
[ "$1" = probe ] && [ -n "$PROBE_PIN" ] && [ -d "$CODEX_HOME" ] || exit 99
printf '%s %s\n' "$CODEX_HOME" "$PROBE_PIN" >> "$PROBE_CALLS"
if [ -f "$CODEX_HOME/slow" ]; then exec /bin/sleep 30; fi
if [ -f "$CODEX_HOME/stdout-large" ]; then printf '%65537s' ''; fi
if [ -f "$CODEX_HOME/stderr-large" ]; then printf '%65537s' '' >&2; fi
if [ -f "$CODEX_HOME/race" ]; then
  : > "$PROBE_FIXTURE/started"
  while [ ! -f "$PROBE_FIXTURE/release" ]; do /bin/sleep 0.02; done
  printf 'Plan: Team'
else
  [ -f "$CODEX_HOME/plan" ] || exit 1
  printf 'Plan: %s' "$(/bin/cat "$CODEX_HOME/plan")"
fi
printf 'Logged in using ChatGPT\n${fakeSecret}%4096s' '' >&2
`,
    { mode: 0o700 },
  );
}

function fixtureAgents(fake: string, pinned: string) {
  const codex = {
    id: "codex",
    name: "Fixture Codex",
    lane: "acp" as const,
    bin: fake,
    args: [],
    versionArgs: [fake, "--version"],
    loginProbe: {
      args: [fake, "probe"],
      loggedInWhen: { stdoutIncludes: "Logged in using ChatGPT" },
      env: { CODEX_HOME: pinned, PROBE_PIN: "pinned" },
    },
    loginArgs: null,
    modeOption: null,
    egress: [],
    stateWrite: [],
    weakerNetworkIsolation: false,
    claudeMeta: false,
    mcp: false,
    accountIsolation: true,
  };
  return [
    codex,
    {
      ...codex,
      id: "claude",
      accountIsolation: false,
      loginProbe: { args: [fake, "claude"], loggedInWhen: "exit0" as const },
    },
    { ...codex, id: "junie", accountIsolation: false, loginProbe: null },
  ];
}

async function bootFixture(fixture: string) {
  const fake = join(fixture, "fixture-probe");
  const calls = join(fixture, "calls");
  const pinned = join(fixture, "pinned");
  mkdirSync(pinned);
  writeFileSync(join(pinned, "plan"), "Plus");
  writeProbe(fake);
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({
    env: {
      HOME: fixture,
      CODEX_HOME: fixture,
      HARNESS_TEST_AGENTS: JSON.stringify(fixtureAgents(fake, pinned)),
      PROBE_PIN: "base",
      PROBE_CALLS: calls,
      PROBE_FIXTURE: fixture,
    },
    seed(db) {
      sessions.owner = seedSession(db, { admin: true, stepUp: true });
      sessions.member = seedSession(db, { stepUp: true });
      sessions.stale = seedSession(db, { admin: true });
      for (const runtime of ["codex", "claude", "junie"]) {
        db.run(
          "INSERT INTO agent_accounts (id, runtime, kind, label, state, created_at, updated_at) VALUES (?, ?, 'login', 'default', 'unknown', 1, 1)",
          [`default:${runtime}`, runtime],
        );
      }
    },
  });
  return { server, sessions, calls, pinned };
}

async function checkAdmission({
  server,
  sessions,
  calls,
}: Awaited<ReturnType<typeof bootFixture>>) {
  const owner = api(server, sessions.owner);
  await expectError(await api(server).call("POST", defaultProbe), 401, "unauthorized");
  await expectError(
    await api(server, sessions.member).call("POST", defaultProbe),
    403,
    "forbidden",
  );
  await expectError(
    await api(server, sessions.stale).call("POST", defaultProbe),
    403,
    "step_up_required",
  );
  expect((await owner.call("POST", defaultProbe, { headers: { origin: null } })).status).toBe(403);
  await expectError(
    await owner.call("POST", "/api/agents/unknown/accounts/default%3Acodex/test"),
    404,
    "unknown agent",
  );
  await expectError(
    await owner.call("POST", "/api/agents/junie/accounts/default%3Acodex/test"),
    404,
    "unknown account",
  );
  expect(existsSync(calls)).toBe(false);
}

async function checkRace(
  owner: Api,
  path: string,
  fixture: string,
  change: () => Promise<AccountView>,
) {
  const started = join(fixture, "started");
  const release = join(fixture, "release");
  rmSync(started, { force: true });
  rmSync(release, { force: true });
  const probe = owner.call("POST", `${path}/test`);
  try {
    await until(() => existsSync(started), "fixture probe to start", 2_500);
    const changed = await change();
    writeFileSync(release, "");
    await expectError(await probe, 409, `the account is ${changed.state}`);
    const latest = (await owner.json<AccountView[]>("GET", accounts)).find(
      (v) => v.id === changed.id,
    );
    expect(latest).toEqual(changed);
  } finally {
    writeFileSync(release, "");
    await probe;
  }
}

async function checkAccounts(owner: Api, booted: Awaited<ReturnType<typeof bootFixture>>) {
  expect(await owner.json("POST", defaultProbe)).toMatchObject({
    id: "default:codex",
    state: "active",
    identityHint: "ChatGPT Plus",
    lastProbeAt: expect.any(Number),
  });
  expect(await owner.json("POST", "/api/agents/junie/accounts/default%3Ajunie/test")).toMatchObject(
    {
      state: "probe_failed",
      identityHint: null,
    },
  );
  expect(
    await owner.json("POST", "/api/agents/claude/accounts/default%3Aclaude/test"),
  ).toMatchObject({ state: "active", identityHint: "Max 20x" });
  const account = await owner.json<AccountView>("POST", accounts, {
    body: { label: "Probe fixture" },
  });
  if (!account.home) throw new Error("custom account has no isolated home");
  const home = account.home;
  const probe = `${accounts}/${account.id}/test`;
  expect(await owner.json("POST", probe)).toMatchObject({
    state: "logged_out",
    identityHint: null,
  });
  writeFileSync(join(home, "plan"), fakeSecret);
  expect(await owner.json("POST", probe)).toMatchObject({
    state: "active",
    identityHint: "ChatGPT",
    lastProbeAt: expect.any(Number),
  });
  expect(readFileSync(booted.calls, "utf8").trim().split("\n")).toEqual([
    `${booted.pinned} pinned`,
    `${home} pinned`,
    `${home} pinned`,
  ]);
  return { id: account.id, home };
}

async function checkSymlink(owner: Api, probe: string, home: string, target: string) {
  if (process.env.HARNESS_TARGET === "zig") {
    rmSync(home, { recursive: true });
    symlinkSync(target, home);
    await expectError(
      await owner.call("POST", probe),
      409,
      "the account home is not a dedicated accounts directory",
    );
    rmSync(home);
    mkdirSync(home, { mode: 0o700 });
  }
}

async function checkTimeout(owner: Api, probe: string, home: string) {
  writeFileSync(join(home, "slow"), "");
  const started = performance.now();
  expect(await owner.json("POST", probe)).toMatchObject({
    state: "probe_failed",
    identityHint: null,
    lastProbeAt: expect.any(Number),
  });
  expect(performance.now() - started).toBeLessThan(9_000);
  rmSync(join(home, "slow"));
}

async function checkOutputLimits(owner: Api, probe: string, home: string) {
  if (process.env.HARNESS_TARGET !== "zig") return 0;
  for (const stream of ["stdout", "stderr"]) {
    const marker = join(home, `${stream}-large`);
    writeFileSync(marker, "");
    writeFileSync(join(home, "plan"), "Plus");
    expect(await owner.json("POST", probe)).toMatchObject({
      state: "probe_failed",
      identityHint: null,
    });
    rmSync(marker);
  }
  return 2;
}

function checkAudit(server: Booted, id: string, probes: number) {
  const db = openSeedDb(join(server.home, "harness.db"));
  try {
    const events = db.query(
      "SELECT kind, agent, account_id, source FROM events WHERE account_id = ? AND kind = 'account.tested' ORDER BY rowid",
    );
    expect(events.all(id)).toEqual(
      Array.from({ length: probes }, () => ({
        kind: "account.tested",
        agent: "codex",
        account_id: id,
        source: "accounts",
      })),
    );
    expect(
      db.query("SELECT rowid FROM events_fts WHERE events_fts MATCH ?").all(fakeSecret),
    ).toEqual([]);
  } finally {
    db.close();
  }
}

test("C2-agent-account-probe [phase:2] [slice:agents] probes only the requested account and preserves later mutations", async () => {
  const fixture = realpathSync(mkdtempSync(join(tmpdir(), "harness-conf-probe-")));
  let server: Booted | undefined;
  try {
    const booted = await bootFixture(fixture);
    server = booted.server;
    await checkAdmission(booted);
    const owner = api(server, booted.sessions.owner);
    const { id, home } = await checkAccounts(owner, booted);
    const path = `${accounts}/${id}`;
    const probe = `${path}/test`;
    await checkSymlink(owner, probe, home, booted.pinned);
    await checkTimeout(owner, probe, home);
    const overflowProbes = await checkOutputLimits(owner, probe, home);

    writeFileSync(join(home, "race"), "");
    const zig = process.env.HARNESS_TARGET === "zig";
    await checkRace(owner, path, fixture, async () => {
      if (zig) {
        await expectError(await owner.call("DELETE", path), 409, "the account is being tested");
        expect(existsSync(join(home, "race"))).toBe(true);
      }
      return owner.json("PATCH", path, { body: { enabled: false } });
    });
    await expectError(await owner.call("POST", probe), 409, "the account is disabled");
    await owner.json("PATCH", path, { body: { enabled: true } });
    if (zig) {
      expect(await owner.json("DELETE", path)).toMatchObject({ state: "removed" });
      expect(existsSync(home)).toBe(false);
    } else {
      await checkRace(owner, path, fixture, () => owner.json("DELETE", path));
    }
    await expectError(await owner.call("POST", probe), 409, "the account is removed");
    checkAudit(server, id, 3 + overflowProbes);
  } finally {
    try {
      await server?.stop();
    } finally {
      rmSync(fixture, { recursive: true, force: true });
    }
  }
}, 30_000);
