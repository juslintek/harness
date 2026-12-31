import {
  accessSync,
  closeSync,
  constants,
  existsSync,
  fstatSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { launchdPlist, systemdUnit, windowsServiceScript } from "./features/deploy/api";

type ServiceAction = "install" | "uninstall" | "status";

export interface ServiceOptions {
  action: ServiceAction;
  platform: NodeJS.Platform;
  homeDir: string;
  harnessHome: string;
  binary: string;
  port: number;
  host: string;
  dryRun: boolean;
}

export interface CommandRunner {
  run: (argv: string[]) => { code: number; stdout: string; stderr: string };
}

const DEFAULT_RUNNER: CommandRunner = {
  run: (argv) => {
    const res = Bun.spawnSync(argv, { stdout: "pipe", stderr: "pipe" });
    return {
      code: res.exitCode,
      stdout: res.stdout.toString().trim(),
      stderr: res.stderr.toString().trim(),
    };
  },
};

const MAC_LABEL = "dev.harness.server";
const WIN_SERVICE_NAME = "HarnessServer";

function flagValue(args: string[], name: string): string | undefined {
  const idx = args.indexOf(name);
  return idx === -1 ? undefined : args[idx + 1];
}

export function parseServiceArgs(
  args: string[],
  platform: NodeJS.Platform = process.platform,
  homeDir: string = homedir(),
  execPath: string = process.execPath,
): ServiceOptions {
  const rawAction = args[0];
  if (rawAction !== "install" && rawAction !== "uninstall" && rawAction !== "status") {
    throw new Error(
      "usage: harness service <install|uninstall|status> [--port N] [--host H] [--home DIR] [--bin PATH] [--dry-run]",
    );
  }
  const portRaw = flagValue(args, "--port") ?? "4100";
  const port = Number(portRaw);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`invalid --port: ${portRaw}`);
  }
  const host = flagValue(args, "--host") ?? "127.0.0.1";
  const defaultHome =
    platform === "win32"
      ? join(process.env.LOCALAPPDATA ?? join(homeDir, "AppData", "Local"), "Harness", "home")
      : join(homeDir, ".harness");
  const harnessHome = resolve(flagValue(args, "--home") ?? defaultHome);
  const binary = resolve(flagValue(args, "--bin") ?? execPath);
  return {
    action: rawAction,
    platform,
    homeDir,
    harnessHome,
    binary,
    port,
    host,
    dryRun: args.includes("--dry-run"),
  };
}

export function serviceArtifacts(opts: ServiceOptions): { path: string; content: string } {
  if (opts.platform === "darwin") {
    return {
      path: join(opts.homeDir, "Library", "LaunchAgents", `${MAC_LABEL}.plist`),
      content: launchdPlist({
        binary: opts.binary,
        home: opts.harnessHome,
        port: opts.port,
        host: opts.host,
        label: MAC_LABEL,
        logDir: join(opts.harnessHome, "logs"),
      }),
    };
  }
  if (opts.platform === "linux") {
    return {
      path: join(opts.homeDir, ".config", "systemd", "user", "harness.service"),
      content: systemdUnit({
        binary: opts.binary,
        home: opts.harnessHome,
        port: opts.port,
        host: opts.host,
      }),
    };
  }
  if (opts.platform === "win32") {
    return {
      path: join(opts.harnessHome, "install-service.ps1"),
      content: windowsServiceScript({
        binary: opts.binary,
        home: opts.harnessHome,
        port: opts.port,
        host: opts.host,
        serviceName: WIN_SERVICE_NAME,
      }),
    };
  }
  throw new Error(`service management is not supported on ${opts.platform}`);
}

function macCommands(action: ServiceAction, unitPath: string): string[][] {
  const uid = typeof process.getuid === "function" ? process.getuid() : 0;
  const domain = `gui/${uid}`;
  if (action === "install") return [["launchctl", "bootstrap", domain, unitPath]];
  if (action === "uninstall") return [["launchctl", "bootout", `${domain}/${MAC_LABEL}`]];
  return [["launchctl", "print", `${domain}/${MAC_LABEL}`]];
}

function linuxCommands(action: ServiceAction): string[][] {
  if (action === "install") {
    return [
      ["systemctl", "--user", "daemon-reload"],
      ["systemctl", "--user", "enable", "--now", "harness.service"],
    ];
  }
  if (action === "uninstall") {
    return [
      ["systemctl", "--user", "disable", "--now", "harness.service"],
      ["systemctl", "--user", "daemon-reload"],
    ];
  }
  return [["systemctl", "--user", "status", "--no-pager", "harness.service"]];
}

function winCommands(action: ServiceAction, unitPath: string): string[][] {
  if (action === "install") {
    return [["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", unitPath]];
  }
  const cmd =
    action === "uninstall"
      ? `Unregister-ScheduledTask -TaskName '${WIN_SERVICE_NAME}' -Confirm:$false -ErrorAction SilentlyContinue`
      : `Get-ScheduledTask -TaskName '${WIN_SERVICE_NAME}' | Select-Object TaskName,State`;
  return [["powershell", "-NoProfile", "-Command", cmd]];
}

export function serviceCommands(opts: ServiceOptions, unitPath: string): string[][] {
  if (opts.platform === "darwin") return macCommands(opts.action, unitPath);
  if (opts.platform === "linux") return linuxCommands(opts.action);
  if (opts.platform === "win32") return winCommands(opts.action, unitPath);
  throw new Error(`service management is not supported on ${opts.platform}`);
}

function runInstall(
  opts: ServiceOptions,
  runner: CommandRunner,
  artifact: { path: string; content: string },
  commands: string[][],
): { code: number; message: string } {
  if (opts.platform !== "darwin") {
    mkdirSync(opts.harnessHome, { recursive: true });
    mkdirSync(resolve(artifact.path, ".."), { recursive: true });
    writeFileSync(artifact.path, artifact.content, "utf8");
    return runInstallCommands(runner, artifact.path, commands);
  }

  if (!statSync(opts.binary).isFile()) throw new Error(`Not a regular file: ${opts.binary}`);
  accessSync(opts.binary, constants.X_OK);
  mkdirSync(resolve(artifact.path, ".."), { recursive: true });
  const fd = openSync(artifact.path, "wx", 0o600);
  let installed = false;
  let written = false;
  try {
    mkdirSync(join(opts.harnessHome, "logs"), { recursive: true });
    writeFileSync(fd, artifact.content);
    written = true;
    const outcome = runInstallCommands(runner, artifact.path, commands);
    installed = outcome.code === 0;
    return outcome;
  } finally {
    try {
      if (!installed) removeOwnedPlist(fd, artifact.path, written ? artifact.content : undefined);
    } finally {
      closeSync(fd);
    }
  }
}

function removeOwnedPlist(fd: number, path: string, expected?: string) {
  const created = fstatSync(fd, { bigint: true });
  const current = lstatSync(path, { bigint: true, throwIfNoEntry: false });
  if (current?.dev !== created.dev || current.ino !== created.ino) return;
  if (expected !== undefined && readFileSync(path, "utf8") !== expected) return;
  rmSync(path, { force: true });
}

function runInstallCommands(runner: CommandRunner, path: string, commands: string[][]) {
  for (const argv of commands) {
    const res = runner.run(argv);
    if (res.code !== 0) {
      return { code: 1, message: `${argv.join(" ")} failed: ${res.stderr || res.stdout}` };
    }
  }
  return { code: 0, message: `installed ${path}` };
}

function executeAction(
  opts: ServiceOptions,
  runner: CommandRunner,
): { code: number; message: string } {
  const artifact = serviceArtifacts(opts);
  const commands = serviceCommands(opts, artifact.path);
  if (opts.dryRun) {
    return {
      code: 0,
      message: JSON.stringify(
        { path: artifact.path, installed: existsSync(artifact.path), commands },
        null,
        2,
      ),
    };
  }
  if (opts.action === "install") return runInstall(opts, runner, artifact, commands);
  if (opts.action === "uninstall") {
    for (const argv of commands) runner.run(argv);
    if (existsSync(artifact.path)) rmSync(artifact.path, { force: true });
    return { code: 0, message: `removed ${artifact.path}` };
  }
  const res = runner.run(commands[0] as string[]);
  return {
    code: res.code === 0 ? 0 : 1,
    message:
      res.stdout || res.stderr || (existsSync(artifact.path) ? "installed" : "not installed"),
  };
}

export async function runServiceCli(
  args: string[],
  runner: CommandRunner = DEFAULT_RUNNER,
  platform: NodeJS.Platform = process.platform,
  homeDir: string = homedir(),
  execPath: string = process.execPath,
): Promise<number> {
  try {
    const opts = parseServiceArgs(args, platform, homeDir, execPath);
    const out = executeAction(opts, runner);
    console.log(out.message);
    return out.code;
  } catch (err) {
    console.error(err instanceof Error ? err.message : String(err));
    return 2;
  }
}
