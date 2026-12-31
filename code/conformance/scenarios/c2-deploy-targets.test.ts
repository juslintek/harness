import { expect, test } from "bun:test";
import {
  existsSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { type Booted, boot } from "../kit/server";

const route = "/api/deploy/targets";
const tailscale = `{"Peer":{
"z":{"HostName":"Fixture Linux","DNSName":"fixture.tail.invalid.","OS":"linux","Online":true},
"12":{"DNSName":"offline.tail.invalid."},
"2":{"DNSName":"numeric.tail.invalid","OS":"darwin"},
"bad":{"DNSName":"bad.tail.invalid","Online":"true"},
"empty":{"DNSName":"."}
}}`;
const docker = `invalid JSON
{"Name":"default","DockerEndpoint":"unix:///fixture.sock"}
{"Name":"remote","Description":"Fixture context","DockerEndpoint":"ssh://fixture.invalid"}
{"Name":"missing"}
{"Name":"broken","DockerEndpoint":"tcp://broken.invalid","Description":false}
{"Name":"test","DockerEndpoint":"tcp://test.invalid:2376"}`;

function script(root: string, command: string, argv: string[], body: string): void {
  const checks = [`[ "$#" -eq ${argv.length} ]`];
  argv.forEach((value, index) => {
    checks.push(`[ "$${index + 1}" = '${value}' ]`);
  });
  writeFileSync(
    join(root, "bin", command),
    `#!/bin/sh
${checks.join(" && ")} || exit 98
if IFS= read -r input; then exit 99; fi
printf '%s\n' "$*" >> "$HOME/${command}.calls"
${body}
`,
    { mode: 0o700 },
  );
}

function output(value: string): string {
  return `printf '%s' '${value}'`;
}

function createFixture(root: string): void {
  mkdirSync(join(root, "bin"));
  mkdirSync(join(root, ".ssh", "conf.d"), { recursive: true });
  writeFileSync(join(root, "outside.conf"), "Host outside\n");
  writeFileSync(join(root, ".ssh", "deeper.conf"), "Host too-deep\n");
  writeFileSync(join(root, ".ssh", "identity"), "Host secret\n");
  writeFileSync(
    join(root, ".ssh", "config"),
    `Host * !skip web?
  User wildcard
Host jump other
  HostName = "jump.fixture.invalid"
  User deploy
  User ignored
  Port 0
  Port 0x8ae
Include identity ~/conf.d/*.conf ../outside.conf ${join(root, "outside.conf")}
  IdentityFile ~/.ssh/identity # exclude the explicit include and its aliases
Match host ignored
  User matched
Host last
`,
  );
  writeFileSync(
    join(root, ".ssh", "conf.d", "z.conf"),
    "IdentityFile ~/.ssh/conf.d/b.conf\nHost zed\n",
  );
  writeFileSync(join(root, ".ssh", "conf.d", "b.conf"), "Host earlier-key\n");
  writeFileSync(
    join(root, ".ssh", "conf.d", "a.conf"),
    "IdentityFile ~/.ssh/conf.d/y.conf\nHost alpha\nInclude deeper.conf\n",
  );
  writeFileSync(join(root, ".ssh", "conf.d", "y.conf"), "Host discovered-key\n");
  writeFileSync(join(root, ".ssh", "conf.d", ".hidden.conf"), "Host hidden\n");
  symlinkSync(join(root, "outside.conf"), join(root, ".ssh", "conf.d", "escape.conf"));
  symlinkSync(join(root, ".ssh", "identity"), join(root, ".ssh", "conf.d", "alias.conf"));
  linkSync(join(root, ".ssh", "identity"), join(root, ".ssh", "conf.d", "hardlink.conf"));
  script(
    root,
    "tailscale",
    ["status", "--json"],
    `printf '%s' 'fixture diagnostic' >&2\n${output(tailscale)}`,
  );
  script(root, "docker", ["context", "ls", "--format", "json"], output(docker));
}

const sshTargets = [
  ...["jump", "other"].map((name) => ({
    id: `ssh:${name}`,
    kind: "ssh",
    name,
    address: "jump.fixture.invalid",
    user: "deploy",
    port: 2222,
    note: "key: ~/.ssh/identity",
  })),
  ...["alpha", "zed", "last"].map((name) => ({
    id: `ssh:${name}`,
    kind: "ssh",
    name,
    address: name,
  })),
];

const tailscaleTargets = [
  ["numeric.tail.invalid", "numeric", "darwin, offline"],
  ["offline.tail.invalid", "offline", "unknown os, offline"],
  ["fixture.tail.invalid", "Fixture Linux", "linux, online"],
].map(([address, name, note]) => ({
  id: `tailscale:${address}`,
  kind: "tailscale",
  name,
  address,
  note,
}));

const dockerTargets = [
  {
    id: "docker:remote",
    kind: "docker",
    name: "remote",
    address: "ssh://fixture.invalid",
    note: "Fixture context",
  },
  { id: "docker:test", kind: "docker", name: "test", address: "tcp://test.invalid:2376" },
];

test("C2-deploy-targets returns confined ordered discovery only to instance admins [phase:2] [slice:deploy]", async () => {
  const root = mkdtempSync(join(tmpdir(), "harness-deploy-targets-"));
  let server: Booted | undefined;
  let admin!: SeededSession;
  let member!: SeededSession;
  try {
    createFixture(root);
    server = await boot({
      env: { HOME: root, PATH: join(root, "bin") },
      seed(db) {
        admin = seedSession(db, { admin: true });
        member = seedSession(db);
      },
    });
    const anonymous = await api(server).call("GET", route);
    expect(anonymous.status).toBe(401);
    expect(await anonymous.json()).toEqual({ error: "unauthorized" });
    const forbidden = await api(server, member).call("GET", route);
    expect(forbidden.status).toBe(403);
    expect(await forbidden.json()).toEqual({ error: "forbidden" });
    expect(existsSync(join(root, "tailscale.calls"))).toBe(false);
    expect(existsSync(join(root, "docker.calls"))).toBe(false);

    expect(await api(server, admin).json("GET", route, { headers: { origin: null } })).toEqual([
      ...sshTargets,
      ...tailscaleTargets,
      ...dockerTargets,
    ]);
    expect(readFileSync(join(root, "tailscale.calls"), "utf8")).toBe("status --json\n");
    expect(readFileSync(join(root, "docker.calls"), "utf8")).toBe("context ls --format json\n");

    script(root, "tailscale", ["status", "--json"], "printf '%s' 'invalid JSON'");
    expect(await api(server, admin).json("GET", route)).toEqual([...sshTargets, ...dockerTargets]);

    script(root, "tailscale", ["status", "--json"], `${output(tailscale)}\nexec /bin/sleep 20`);
    const started = performance.now();
    expect(await api(server, admin).json("GET", route)).toEqual([...sshTargets, ...dockerTargets]);
    expect(performance.now() - started).toBeLessThan(12_000);

    rmSync(join(root, "bin", "tailscale"));
    script(root, "docker", ["context", "ls", "--format", "json"], `${output(docker)}\nexit 12`);
    expect(await api(server, admin).json("GET", route)).toEqual(sshTargets);
  } finally {
    try {
      await server?.stop();
    } finally {
      rmSync(root, { force: true, recursive: true });
    }
  }
}, 30_000);
