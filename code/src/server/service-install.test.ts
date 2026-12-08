import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  parseServiceArgs,
  runServiceCli,
  serviceArtifacts,
  serviceCommands,
} from "./service-install";

const dirs: string[] = [];
function scratch(): string {
  const dir = mkdtempSync(join(tmpdir(), "harness-svc-"));
  dirs.push(dir);
  return dir;
}

afterEach(() => {
  while (dirs.length > 0) rmSync(dirs.pop() as string, { recursive: true, force: true });
});

test("serviceArtifacts generates launchd plist for macOS, systemd unit for Linux, and ps1 for Windows", () => {
  const mac = serviceArtifacts(
    parseServiceArgs(
      ["install", "--port", "4200", "--home", "/tmp/h", "--bin", "/usr/local/bin/harness"],
      "darwin",
      "/Users/u",
    ),
  );
  expect(mac.path).toBe("/Users/u/Library/LaunchAgents/dev.harness.server.plist");
  expect(mac.content).toContain("<string>4200</string>");

  const lin = serviceArtifacts(
    parseServiceArgs(
      ["install", "--port", "4200", "--home", "/tmp/h", "--bin", "/usr/local/bin/harness"],
      "linux",
      "/home/u",
    ),
  );
  expect(lin.path).toBe("/home/u/.config/systemd/user/harness.service");
  expect(lin.content).toContain("Environment=HARNESS_PORT=4200");

  const win = serviceArtifacts(
    parseServiceArgs(
      ["install", "--port", "4200", "--home", "/tmp/h", "--bin", "/tmp/harness.exe"],
      "win32",
      "C:\\Users\\u",
    ),
  );
  expect(win.path).toMatch(/install-service\.ps1$/);
  expect(win.content).toContain("Register-ScheduledTask");
});

test("runServiceCli writes unit file and runs platform service commands without mutating real host", async () => {
  const home = scratch();
  const hHome = join(home, "harness-home");
  const seen: string[][] = [];
  const runner = {
    run(argv: string[]) {
      seen.push(argv);
      return { code: 0, stdout: "ok", stderr: "" };
    },
  };
  const code = await runServiceCli(
    ["install", "--port", "4321", "--home", hHome, "--bin", "/usr/local/bin/harness"],
    runner,
    "linux",
    home,
  );
  expect(code).toBe(0);
  const unitPath = join(home, ".config", "systemd", "user", "harness.service");
  expect(existsSync(unitPath)).toBe(true);
  expect(readFileSync(unitPath, "utf8")).toContain("HARNESS_PORT=4321");
  expect(seen).toEqual(serviceCommands(parseServiceArgs(["install"], "linux", home), unitPath));

  const unCode = await runServiceCli(["uninstall", "--home", hHome], runner, "linux", home);
  expect(unCode).toBe(0);
  expect(existsSync(unitPath)).toBe(false);
});

test("runServiceCli returns exit code 2 on invalid action or port", async () => {
  const runner = { run: () => ({ code: 0, stdout: "", stderr: "" }) };
  expect(await runServiceCli(["bogus"], runner, "linux", "/tmp")).toBe(2);
  expect(await runServiceCli(["install", "--port", "99999"], runner, "linux", "/tmp")).toBe(2);
});
