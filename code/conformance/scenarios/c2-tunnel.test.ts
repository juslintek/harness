import { expect, test } from "bun:test";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type Api, api, until } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/tunnel";
const quickOrigin = "https://fixture-name.trycloudflare.com";
const tailOrigin = "https://fixture.tail1234.ts.net";

function writeProviders(fixture: string) {
  writeFileSync(
    join(fixture, "tailscale"),
    `#!/bin/sh
printf 'tailscale %s\n' "$*" >> "$TUNNEL_FIXTURE/calls"
case "$1/$2/$3" in
  status/--json/)
    printf '%s\n' '{"Self":{"DNSName":"fixture.tail1234.ts.net."}}'
    ;;
  serve/status/--json|funnel/status/--json)
    if [ -f "$TUNNEL_FIXTURE/unreadable" ]; then printf '{bad'; exit 0; fi
    if [ ! -f "$TUNNEL_FIXTURE/port" ]; then printf 'null\n'; exit 0; fi
    read -r port < "$TUNNEL_FIXTURE/port"
    if [ -f "$TUNNEL_FIXTURE/changed" ]; then /bin/sleep 0.2; port=9; fi
    if [ -f "$TUNNEL_FIXTURE/public" ]; then public=true; else public=false; fi
    host=fixture.tail1234.ts.net
    if [ -f "$TUNNEL_FIXTURE/wrong-listener" ]; then host=foreign.tail1234.ts.net; fi
    printf '{"TCP":{"443":{"HTTPS":true}},"AllowFunnel":{"%s:443":%s},"Web":{"%s:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:%s"}}}}}\n' "$host" "$public" "$host" "$port"
    ;;
  serve/--bg/*|funnel/--bg/*)
    if [ "$4" = off ]; then
      /bin/rm -f "$TUNNEL_FIXTURE/port" "$TUNNEL_FIXTURE/public"
    else
      if [ "$1" = funnel ]; then : > "$TUNNEL_FIXTURE/public"; fi
      printf '%s\n' "$3" > "$TUNNEL_FIXTURE/port"
      if [ -f "$TUNNEL_FIXTURE/fail-start" ]; then printf 'fixture failed after mapping\n' >&2; exit 7; fi
    fi
    ;;
  *) exit 99 ;;
esac
`,
    { mode: 0o700 },
  );
  writeFileSync(
    join(fixture, "cloudflared"),
    `#!/bin/sh
[ "$1" = tunnel ] && [ "$2" = --url ] || exit 99
printf 'cloudflared %s\n' "$*" >> "$TUNNEL_FIXTURE/calls"
printf '%s\n' "$$" > "$TUNNEL_FIXTURE/cloud-pid"
if [ -f "$TUNNEL_FIXTURE/reject-cloud" ]; then exit 7; fi
if [ -f "$TUNNEL_FIXTURE/partial-url" ]; then
  printf 'INF | %s' '${quickOrigin}' >&2
  : > "$TUNNEL_FIXTURE/partial-emitted"
  while [ ! -f "$TUNNEL_FIXTURE/release" ]; do /bin/sleep 0.02; done
  printf '.other.example |\n' >&2
  exit
fi
printf 'INF | %s |\n' '${quickOrigin}' >&2
if [ -f "$TUNNEL_FIXTURE/leave-helper" ]; then
  /bin/sleep 30 &
  printf '%s\n' "$!" > "$TUNNEL_FIXTURE/cloud-helper"
  while [ ! -f "$TUNNEL_FIXTURE/release" ]; do /bin/sleep 0.02; done
  exit
fi
exec /bin/sleep 30
`,
    { mode: 0o700 },
  );
}

async function startFixture(fixture: string) {
  writeProviders(fixture);
  const sessions: Record<string, SeededSession> = {};
  const server = await boot({
    env: { PATH: `${fixture}:${process.env.PATH ?? "/usr/bin:/bin"}`, TUNNEL_FIXTURE: fixture },
    seed(db) {
      sessions.owner = seedSession(db, { admin: true, stepUp: true });
      sessions.member = seedSession(db, { stepUp: true });
      sessions.stale = seedSession(db, { admin: true });
      for (const id of ["remote", "local"]) {
        const session = seedSession(db, { admin: true });
        sessions[id] = session;
        db.run("UPDATE sessions SET last_seen_at = 1 WHERE id = ?", [session.sessionId]);
      }
    },
  });
  return { server, sessions };
}

async function expectError(response: Response, status: number, error: string) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual({ error });
}

async function checkAdmission({ server, sessions }: Awaited<ReturnType<typeof startFixture>>) {
  const owner = api(server, sessions.owner);
  await expectError(await api(server).call("GET", path), 401, "unauthorized");
  await expectError(await api(server, sessions.member).call("GET", path), 403, "forbidden");
  await expectError(
    await api(server, sessions.stale).call("POST", `${path}/setup`, {
      body: { provider: "cloudflare" },
    }),
    403,
    "step_up_required",
  );
  expect(
    (
      await owner.call("POST", `${path}/setup`, {
        body: { provider: "cloudflare" },
        headers: { origin: null },
      })
    ).status,
  ).toBe(403);
  await expectError(
    await owner.call("POST", `${path}/start`, { body: { confirm: "true" } }),
    400,
    "invalid body",
  );
  await expectError(
    await owner.call("POST", `${path}/start`, { body: { confirm: true } }),
    400,
    "no tunnel set up",
  );
}

async function checkStatus(owner: Api, port: number) {
  expect(await owner.json("GET", path)).toEqual({
    detected: {
      tailscale: { installed: true, dnsName: "fixture.tail1234.ts.net" },
      cloudflared: { installed: true },
    },
    config: null,
    running: null,
    commands: {
      "tailscale-serve": {
        start: `tailscale serve --bg ${port}`,
        stop: `tailscale serve --bg ${port} off`,
      },
      "tailscale-funnel": {
        start: `tailscale funnel --bg ${port}`,
        stop: `tailscale funnel --bg ${port} off`,
      },
      cloudflare: { start: `cloudflared tunnel --url http://127.0.0.1:${port}`, stop: null },
    },
  });
}

async function checkTailscale(owner: Api, fixture: string, port: number) {
  const calls = join(fixture, "calls");
  await expectError(
    await owner.call("POST", `${path}/setup`, { body: { provider: "tailscale-serve" } }),
    400,
    "hostname required",
  );
  expect(
    await owner.json("POST", `${path}/setup`, {
      body: { provider: "tailscale-serve", hostname: "Fixture.TAIL1234.ts.net" },
    }),
  ).toMatchObject({ provider: "tailscale-serve", origin: tailOrigin, restartRequired: false });
  expect(readFileSync(calls, "utf8")).toBe("tailscale status --json\n");
  expect(await owner.json("POST", `${path}/start`, { body: { confirm: true } })).toMatchObject({
    running: "tailscale-serve",
    origin: tailOrigin,
    restartRequired: false,
  });
  expect(await owner.json("GET", path)).toMatchObject({ running: "tailscale-serve" });
  await expectError(
    await owner.call("POST", `${path}/setup`, { body: { provider: "cloudflare" } }),
    409,
    "stop the tunnel before changing its setup",
  );
  await expectError(
    await owner.call("POST", "/api/onboarding/complete", {
      body: { tunnelProvider: "cloudflare", generateMobilePair: true },
    }),
    409,
    "stop the tunnel before changing its setup",
  );
  expect(await owner.json("GET", path)).toMatchObject({
    config: { provider: "tailscale-serve", origin: tailOrigin },
  });
  await checkStopOwnership(owner, fixture);
  expect(await owner.json("DELETE", path)).toEqual({ running: null });
  expect(readFileSync(calls, "utf8")).toContain(`tailscale serve --bg ${port} off\n`);
}

async function checkStopOwnership(owner: Api, fixture: string) {
  const calls = join(fixture, "calls");
  const previous = readFileSync(calls, "utf8").match(/tailscale serve status --json/g)?.length ?? 0;
  const changed = join(fixture, "changed");
  writeFileSync(changed, "");
  const refusals = await Promise.all([owner.call("DELETE", path), owner.call("DELETE", path)]);
  for (const response of refusals)
    await expectError(response, 409, "Tailscale mapping changed or could not be verified");
  const log = readFileSync(calls, "utf8");
  expect(log.match(/tailscale serve status --json/g)?.length).toBe(previous + 1);
  expect(log).not.toContain(" off\n");
  rmSync(changed);
}

async function checkFunnel(owner: Api, fixture: string, port: number) {
  const calls = join(fixture, "calls");
  await owner.json("POST", `${path}/setup`, {
    body: { provider: "tailscale-funnel", hostname: new URL(tailOrigin).host },
  });
  await expectError(
    await owner.call("POST", `${path}/start`, { body: { confirm: true, confirmPublic: false } }),
    400,
    "confirmPublic required: this exposes the instance to the internet",
  );
  expect(readFileSync(calls, "utf8")).not.toContain("tailscale funnel --bg");
  expect(
    await owner.json("POST", `${path}/start`, {
      body: { confirm: true, confirmPublic: true },
    }),
  ).toMatchObject({ running: "tailscale-funnel", origin: tailOrigin });
  expect(await owner.json("DELETE", path)).toEqual({ running: null });
  expect(readFileSync(calls, "utf8")).toContain(`tailscale funnel --bg ${port} off\n`);
}

async function checkCloudflare(owner: Api, fixture: string, home: string, port: number) {
  const calls = join(fixture, "calls");
  const config = join(home, "tunnel.json");
  expect(
    await owner.json("POST", `${path}/setup`, { body: { provider: "cloudflare" } }),
  ).toMatchObject({
    provider: "cloudflare",
    origin: null,
    restartRequired: false,
  });
  expect(await owner.json("GET", path)).toMatchObject({
    config: { provider: "cloudflare" },
    running: null,
  });
  expect(JSON.parse(readFileSync(config, "utf8"))).toEqual({ provider: "cloudflare" });
  expect(statSync(config).mode & 0o777).toBe(0o600);
  await expectError(
    await owner.call("POST", `${path}/start`, { body: { confirm: true, confirmPublic: "true" } }),
    400,
    "invalid body",
  );
  await expectError(
    await owner.call("POST", `${path}/start`, { body: { confirm: true } }),
    400,
    "confirmPublic required: this exposes the instance to the internet",
  );
  expect(readFileSync(calls, "utf8")).not.toContain("cloudflared");
  expect(
    await owner.json("POST", `${path}/start`, { body: { confirm: true, confirmPublic: true } }),
  ).toMatchObject({
    running: "cloudflare",
    origin: quickOrigin,
    restartRequired: false,
  });
  expect(JSON.parse(readFileSync(config, "utf8"))).toEqual({
    provider: "cloudflare",
    origin: quickOrigin,
  });
  expect(readFileSync(calls, "utf8")).toContain(
    `cloudflared tunnel --url http://127.0.0.1:${port}\n`,
  );
  const pid = Number(readFileSync(join(fixture, "cloud-pid"), "utf8"));
  expect(pid).toBeGreaterThan(0);
  expect(process.kill(pid, 0)).toBe(true);
  return pid;
}

async function checkActiveOrigins({ server, sessions }: Awaited<ReturnType<typeof startFixture>>) {
  const local = api(server, sessions.local);
  const remote = api(server, sessions.remote);
  const owner = api(server, sessions.owner);
  const remoteHeaders = { host: new URL(quickOrigin).host, origin: quickOrigin };
  const options = "/api/auth/step-up/options";
  expect(await owner.json("POST", options, { body: {}, headers: remoteHeaders })).toMatchObject({
    rpId: new URL(quickOrigin).host,
  });

  const remoteReply = await remote.call("GET", path, { headers: remoteHeaders });
  expect(remoteReply.status).toBe(200);
  expect(remoteReply.headers.get("set-cookie")).toMatch(/; Secure(?:;|$)/i);
  const localReply = await local.call("GET", path);
  expect(localReply.status).toBe(200);
  const localCookie = localReply.headers.get("set-cookie");
  expect(localCookie).toMatch(/^harness_session=/);
  expect(localCookie).not.toMatch(/; Secure(?:;|$)/i);

  for (const origin of [tailOrigin, "https://not-the-tunnel.example"]) {
    const reply = await owner.call("GET", path, {
      headers: { host: new URL(origin).host, origin },
    });
    expect(reply.status).toBe(403);
  }
  expect(
    (
      await owner.call("POST", options, {
        body: {},
        headers: { ...remoteHeaders, origin: server.origin },
      })
    ).status,
  ).toBe(403);
  expect(
    (
      await owner.call("POST", options, {
        body: {},
        headers: { origin: quickOrigin },
      })
    ).status,
  ).toBe(403);
  expect(
    (
      await owner.call("GET", path, {
        headers: { forwarded: "host=fixture-name.trycloudflare.com" },
      })
    ).status,
  ).toBe(403);
  expect(
    (
      await owner.call("POST", "/mcp/local", {
        body: { jsonrpc: "2.0", method: "tools/list", id: 1 },
        headers: remoteHeaders,
      })
    ).status,
  ).toBe(403);
}

test("C2-tunnel [phase:2] [slice:tunnel] configures, detects, starts and stops fake providers with explicit approval", async () => {
  const fixture = realpathSync(mkdtempSync(join(tmpdir(), "harness-conf-tunnel-")));
  let booted: Awaited<ReturnType<typeof startFixture>> | undefined;
  try {
    booted = await startFixture(fixture);
    const { server, sessions } = booted;
    const owner = api(server, sessions.owner);
    await checkAdmission(booted);
    expect(existsSync(join(fixture, "calls"))).toBe(false);
    await checkStatus(owner, server.port);
    await checkTailscale(owner, fixture, server.port);
    await checkFunnel(owner, fixture, server.port);
    const pid = await checkCloudflare(owner, fixture, server.home, server.port);
    await checkActiveOrigins(booted);
    await server.stop();
    booted = undefined;
    expect(() => process.kill(pid, 0)).toThrow(expect.objectContaining({ code: "ESRCH" }));
  } finally {
    try {
      await booted?.server.stop();
    } finally {
      rmSync(fixture, { recursive: true, force: true });
    }
  }
}, 30_000);

async function withFixture(run: (owner: Api, fixture: string, port: number) => Promise<void>) {
  const fixture = realpathSync(mkdtempSync(join(tmpdir(), "harness-conf-tunnel-ownership-")));
  let booted: Awaited<ReturnType<typeof startFixture>> | undefined;
  try {
    booted = await startFixture(fixture);
    await run(api(booted.server, booted.sessions.owner), fixture, booted.server.port);
  } finally {
    writeFileSync(join(fixture, "release"), "");
    try {
      await booted?.server.stop();
    } finally {
      rmSync(fixture, { recursive: true, force: true });
    }
  }
}

async function setupServe(owner: Api, hostname = new URL(tailOrigin).host) {
  await owner.json("POST", `${path}/setup`, { body: { provider: "tailscale-serve", hostname } });
}

function startServe(owner: Api) {
  return owner.call("POST", `${path}/start`, { body: { confirm: true } });
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-tunnel-ownership [phase:2] [slice:tunnel] rejects takeover and preserves foreign listeners",
  async () =>
    withFixture(async (owner, fixture, port) => {
      await setupServe(owner, "wrong.tail1234.ts.net");
      await expectError(
        await startServe(owner),
        409,
        "Tailscale hostname does not match or could not be verified",
      );
      await setupServe(owner);
      const mapping = join(fixture, "port");
      writeFileSync(mapping, `${port}\n`);
      await expectError(
        await startServe(owner),
        409,
        "Tailscale HTTPS port 443 already has a mapping",
      );
      expect(await owner.json("DELETE", path)).toEqual({ running: null });
      expect(readFileSync(join(fixture, "calls"), "utf8")).not.toContain(" --bg ");
      expect(existsSync(mapping)).toBe(true);
      rmSync(mapping);

      writeFileSync(join(fixture, "wrong-listener"), "");
      await expectError(
        await startServe(owner),
        502,
        "Tailscale did not confirm the requested HTTPS mapping",
      );
      expect(await owner.json("GET", path)).toMatchObject({ running: null });
      await expectError(
        await owner.call("DELETE", path),
        409,
        "Tailscale mapping changed or could not be verified",
      );
      expect(readFileSync(join(fixture, "calls"), "utf8")).not.toContain(" off\n");
      expect(existsSync(mapping)).toBe(true);
      rmSync(mapping);
      expect(await owner.json("DELETE", path)).toEqual({ running: null });
      await setupServe(owner);
    }),
  15_000,
);

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-tunnel-reconcile [phase:2] [slice:tunnel] cleans up the exact mapping after a side-effecting error",
  async () =>
    withFixture(async (owner, fixture, port) => {
      await setupServe(owner);
      writeFileSync(join(fixture, "fail-start"), "");
      await expectError(
        await startServe(owner),
        502,
        "tailscale exited 7: fixture failed after mapping",
      );
      expect(await owner.json("GET", path)).toMatchObject({
        running: null,
        cleanupPending: "tailscale-serve",
      });
      await expectError(
        await owner.call("POST", `${path}/setup`, { body: { provider: "cloudflare" } }),
        409,
        "stop the tunnel before changing its setup",
      );
      writeFileSync(join(fixture, "unreadable"), "");
      await expectError(
        await owner.call("DELETE", path),
        409,
        "Tailscale mapping changed or could not be verified",
      );
      expect(readFileSync(join(fixture, "calls"), "utf8")).not.toContain(" off\n");
      rmSync(join(fixture, "unreadable"));
      expect(await owner.json("DELETE", path)).toEqual({ running: null });
      expect(await owner.json("GET", path)).not.toHaveProperty("cleanupPending");
      expect(readFileSync(join(fixture, "calls"), "utf8")).toContain(
        `tailscale serve --bg ${port} off\n`,
      );
      expect(existsSync(join(fixture, "port"))).toBe(false);
    }),
  15_000,
);

function startQuick(owner: Api) {
  return owner.call("POST", `${path}/start`, { body: { confirm: true, confirmPublic: true } });
}

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-tunnel-quick-partial [phase:2] [slice:tunnel] waits for a complete vendor hostname",
  async () =>
    withFixture(async (owner, fixture) => {
      await owner.json("POST", `${path}/setup`, { body: { provider: "cloudflare" } });
      writeFileSync(join(fixture, "partial-url"), "");
      const startup = startQuick(owner);
      try {
        await until(
          () => existsSync(join(fixture, "partial-emitted")),
          "partial hostname to be emitted",
          3000,
        );
        expect(
          await Promise.race([
            startup.then(() => "response"),
            Bun.sleep(200).then(() => "pending"),
          ]),
        ).toBe("pending");
      } finally {
        writeFileSync(join(fixture, "release"), "");
      }
      await expectError(await startup, 502, "cloudflared gave no tunnel url");
    }),
  15_000,
);

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-tunnel-quick-helper [phase:2] [slice:tunnel] retires a helper after the provider leader exits",
  async () =>
    withFixture(async (owner, fixture) => {
      await owner.json("POST", `${path}/setup`, { body: { provider: "cloudflare" } });
      writeFileSync(join(fixture, "leave-helper"), "");
      expect((await startQuick(owner)).status).toBe(200);
      const marker = join(fixture, "cloud-helper");
      await until(
        () => existsSync(marker) && Number(readFileSync(marker, "utf8")) > 0,
        "fake provider helper to start",
        3000,
      );
      const helper = Number(readFileSync(marker, "utf8"));
      const leader = Number(readFileSync(join(fixture, "cloud-pid"), "utf8"));
      expect(process.kill(helper, 0)).toBe(true);
      writeFileSync(join(fixture, "release"), "");
      await until(
        async () => (await owner.json<{ running: unknown }>("GET", path)).running === null,
        "quick tunnel to stop",
        5000,
      );
      expect(await owner.json("DELETE", path)).toEqual({ running: null });
      for (const pid of [leader, helper])
        expect(() => process.kill(pid, 0)).toThrow(expect.objectContaining({ code: "ESRCH" }));
    }),
  15_000,
);

test("C2-tunnel [phase:2] [slice:tunnel] failed onboarding leaves the previous setup untouched", async () => {
  const fixture = realpathSync(mkdtempSync(join(tmpdir(), "harness-conf-onboard-")));
  const { server, sessions } = await startFixture(fixture);
  try {
    writeFileSync(join(fixture, "reject-cloud"), "");
    const owner = api(server, sessions.owner);
    const config = join(server.home, "tunnel.json");
    const start = () =>
      owner.call("POST", "/api/onboarding/complete", {
        body: { tunnelProvider: "cloudflare", startTunnel: true, confirmPublic: true },
      });
    expect((await start()).status).toBe(502);
    expect(existsSync(config)).toBe(false);
    await owner.json("POST", `${path}/setup`, {
      body: { provider: "tailscale-serve", hostname: "fixture.tail1234.ts.net" },
    });
    const previous = readFileSync(config, "utf8");
    expect((await start()).status).toBe(502);
    expect(readFileSync(config, "utf8")).toBe(previous);
  } finally {
    await server.stop();
    rmSync(fixture, { recursive: true, force: true });
  }
});
