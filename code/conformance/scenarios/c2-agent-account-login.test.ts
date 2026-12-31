import { expect, test } from "bun:test";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AccountView } from "../../src/shared/accounts";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const accounts = "/api/agents/codex/accounts";

async function expectError(response: Response, status: number, error: string) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

function writeFixture(fake: string) {
  writeFileSync(
    fake,
    `#!/bin/sh
[ "$FIXTURE_PIN" = base ] && [ -d "$CODEX_HOME" ] || exit 99
case "$1" in
  login)
    printf 'login %s\n' "$CODEX_HOME" >> "$FIXTURE_CALLS"
    printf '%s\n' "$$" > "$CODEX_HOME/pid.tmp"
    /bin/mv "$CODEX_HOME/pid.tmp" "$CODEX_HOME/pid"
    ticks=0
    while [ "$ticks" -lt 1500 ] && [ ! -f "$CODEX_HOME/release" ] && [ ! -f "$FIXTURE_STOP" ]; do
      ticks=$((ticks + 1))
      /bin/sleep 0.02
    done
    : > "$CODEX_HOME/logged-in"
    ;;
  probe)
    [ -f "$CODEX_HOME/pid" ] || exit 1
    if [ -f "$CODEX_HOME/slow-probe" ]; then
      printf '%s\n' "$$" > "$FIXTURE_CALLS.probe-pid.tmp"
      /bin/mv "$FIXTURE_CALLS.probe-pid.tmp" "$FIXTURE_CALLS.probe-pid"
      exec /bin/sleep 30
    fi
    printf 'probe %s\n' "$CODEX_HOME" >> "$FIXTURE_CALLS"
    [ -f "$CODEX_HOME/logged-in" ] || exit 1
    printf 'Logged in using ChatGPT\nPlan: Plus\n'
    ;;
  logout)
    read -r pid < "$CODEX_HOME/pid" || exit 92
    if kill -0 "$pid" 2>/dev/null; then exit 91; fi
    printf 'logout after reap %s\n' "$CODEX_HOME" >> "$FIXTURE_CALLS"
    ;;
esac
`,
    { mode: 0o700 },
  );
}

function fixtureSpecs(fake: string) {
  const codex = {
    id: "codex",
    name: "Fixture Codex",
    lane: "acp",
    bin: fake,
    args: [],
    versionArgs: [fake, "--version"],
    loginProbe: {
      args: [fake, "probe"],
      loggedInWhen: { stdoutIncludes: "Logged in using ChatGPT" },
    },
    loginArgs: [fake, "login"],
    logoutArgs: [fake, "logout"],
    modeOption: null,
    egress: [],
    stateWrite: [],
    weakerNetworkIsolation: false,
    claudeMeta: false,
    mcp: false,
    accountIsolation: true,
  };
  return [codex, { ...codex, id: "junie", accountIsolation: false, loginArgs: null }];
}

async function checkAdmission(server: Booted, sessions: Record<string, SeededSession>) {
  const owner = api(server, sessions.owner);
  const placeholder = `${accounts}/missing/login`;
  await expectError(await api(server).call("POST", placeholder), 401, "unauthorized");
  await expectError(await api(server, sessions.member).call("POST", placeholder), 403, "forbidden");
  await expectError(
    await api(server, sessions.stale).call("POST", placeholder),
    403,
    "step_up_required",
  );
  expect((await owner.call("POST", placeholder, { headers: { origin: null } })).status).toBe(403);
  await expectError(await owner.call("POST", placeholder), 404, "unknown account");
  await expectError(
    await owner.call("POST", "/api/agents/ghost/accounts/missing/login"),
    404,
    "unknown agent",
  );
  await expectError(
    await owner.call("POST", "/api/agents/junie/accounts/default%3Ajunie/login"),
    409,
    "no login command for junie",
  );
}

async function createAccount(owner: Api, label: string) {
  const account = await owner.json<AccountView>("POST", accounts, { body: { label } });
  if (!account.home) throw new Error("custom account has no isolated home");
  return { path: `${accounts}/${account.id}`, home: account.home, id: account.id };
}

async function checkPostExit(owner: Api, account: Awaited<ReturnType<typeof createAccount>>) {
  writeFileSync(join(account.home, "release"), "");
  const activated = await until(
    async () => {
      const current = (await owner.json<AccountView[]>("GET", accounts)).find(
        (v) => v.id === account.id,
      );
      return current?.state === "active" ? current : null;
    },
    "automatic login probe",
    5_000,
  );
  expect(activated).toMatchObject({
    identityHint: "ChatGPT Plus",
    lastProbeAt: expect.any(Number),
  });
  expect(existsSync(join(account.home, "logged-in"))).toBe(true);
  await owner.json("PATCH", account.path, { body: { enabled: false } });
  await expectError(
    await owner.call("POST", `${account.path}/login`),
    409,
    "the account is disabled",
  );
}

async function checkLogins(owner: Api, fake: string, calls: string) {
  const first = await createAccount(owner, "First login");
  const second = await createAccount(owner, "Second login");
  const command = { command: [fake, "login"] };
  expect(
    await Promise.all([
      owner.json("POST", `${first.path}/login`),
      owner.json("POST", `${first.path}/login`),
      owner.json("POST", `${second.path}/login`),
    ]),
  ).toEqual([command, command, command]);
  for (const account of [first, second])
    await until(() => existsSync(join(account.home, "pid")), "fixture login to start", 5_000);
  expect(readFileSync(calls, "utf8").trim().split("\n").sort()).toEqual(
    [`login ${first.home}`, `login ${second.home}`].sort(),
  );

  await checkPostExit(owner, first);
  expect(await owner.json("DELETE", second.path)).toMatchObject({ state: "removed" });
  expect(existsSync(second.home)).toBe(false);
  await expectError(
    await owner.call("POST", `${second.path}/login`),
    409,
    "the account is removed",
  );
  expect(readFileSync(calls, "utf8").trim().split("\n").sort()).toEqual(
    [
      `login ${first.home}`,
      `login ${second.home}`,
      `probe ${first.home}`,
      `logout after reap ${second.home}`,
    ].sort(),
  );
}

async function bootFixture(fixture: string) {
  const fake = join(fixture, "fixture-login");
  const calls = join(fixture, "calls");
  const stop = join(fixture, "stop");
  const sessions: Record<string, SeededSession> = {};
  writeFixture(fake);
  const server = await boot({
    env: {
      HOME: fixture,
      CODEX_HOME: fixture,
      HARNESS_TEST_AGENTS: JSON.stringify(fixtureSpecs(fake)),
      FIXTURE_PIN: "base",
      FIXTURE_CALLS: calls,
      FIXTURE_STOP: stop,
    },
    seed(db) {
      sessions.owner = seedSession(db, { admin: true, stepUp: true });
      sessions.member = seedSession(db, { stepUp: true });
      sessions.stale = seedSession(db, { admin: true });
      db.run(
        "INSERT INTO agent_accounts (id, runtime, kind, label, state, created_at, updated_at) VALUES ('default:junie', 'junie', 'login', 'default', 'unknown', 1, 1)",
      );
    },
  });
  return { server, sessions, fake, calls };
}

test("C2-agent-account-login [phase:2] [slice:agents] isolates, deduplicates, probes and reaps named logins", async () => {
  const fixture = realpathSync(mkdtempSync(join(tmpdir(), "harness-conf-login-")));
  let server: Booted | undefined;
  try {
    const booted = await bootFixture(fixture);
    server = booted.server;
    await checkAdmission(server, booted.sessions);
    expect(existsSync(booted.calls)).toBe(false);
    await checkLogins(api(server, booted.sessions.owner), booted.fake, booted.calls);
  } finally {
    writeFileSync(join(fixture, "stop"), "");
    try {
      await server?.stop();
    } finally {
      rmSync(fixture, { recursive: true, force: true });
    }
  }
}, 30_000);

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-agent-account-login-shutdown [phase:2] [slice:agents] joins the active login probe during server shutdown",
  async () => {
    const fixture = realpathSync(mkdtempSync(join(tmpdir(), "harness-conf-login-stop-")));
    let server: Booted | undefined;
    try {
      const booted = await bootFixture(fixture);
      server = booted.server;
      const owner = api(server, booted.sessions.owner);
      const account = await createAccount(owner, "Shutdown fixture");
      writeFileSync(join(account.home, "slow-probe"), "");
      writeFileSync(join(account.home, "release"), "");
      await owner.json("POST", `${account.path}/login`);

      const marker = `${booted.calls}.probe-pid`;
      await until(() => existsSync(marker), "post-login probe to start", 5_000);
      const pid = Number(readFileSync(marker, "utf8"));
      expect(pid).toBeGreaterThan(0);
      expect(process.kill(pid, 0)).toBe(true);
      await server.stop();
      server = undefined;
      expect(() => process.kill(pid, 0)).toThrow(expect.objectContaining({ code: "ESRCH" }));
      expect(booted.server.stderr()).not.toContain("panic");
    } finally {
      try {
        await server?.stop();
      } finally {
        rmSync(fixture, { recursive: true, force: true });
      }
    }
  },
  30_000,
);
