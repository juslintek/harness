import "../../test-support/no-git-env";
import { afterEach, beforeEach, expect, spyOn, test } from "bun:test";
import {
  chmodSync,
  mkdirSync,
  mkdtempSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { gitOutput } from "../../git-env";
import { startMemory } from "./api";
import { drainCommits, ensureVaultRepo } from "./git-log";
import { getIndexedByDisk } from "./index-repo";
import { noteText } from "./index-test-kit";
import { type Env, setup, teardown } from "./store-test-kit";
import { vaultDir } from "./vault";

let env: Env;
beforeEach(() => {
  env = setup();
});
afterEach(() => teardown(env));

test("stop waits for startup recovery before draining commits", async () => {
  const file = join(vaultDir(env.dir), "orgs/Z/org/a.md");
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, noteText("# A"));
  await ensureVaultRepo(env.dir);

  let releaseStatus!: () => void;
  let statusFinished!: () => void;
  const statusGate = new Promise<void>((resolve) => (releaseStatus = resolve));
  const statusDone = new Promise<void>((resolve) => (statusFinished = resolve));
  const real = Bun.spawn;
  let statuses = 0;
  const spy = spyOn(Bun, "spawn").mockImplementation(((cmd: string[], opts: object) => {
    const proc = real(cmd, opts);
    if (!cmd.includes("status") || statuses++ > 0) return proc;
    const exited = proc.exited.then(async (code) => {
      statusFinished();
      await statusGate;
      return code;
    });
    return new Proxy(proc, {
      get(target, property) {
        return property === "exited" ? exited : Reflect.get(target, property, target);
      },
    });
  }) as typeof Bun.spawn);

  const stop = startMemory(env.db, { home: env.dir });
  let stopping: Promise<void> | undefined;
  try {
    await waitFor(statusDone, "startup git status");
    let stopped = false;
    stopping = stop().then(() => {
      stopped = true;
    });
    expect(stopped).toBe(false);
    releaseStatus();
    await waitFor(stopping, "memory stop");
    expect(await gitOutput(vaultDir(env.dir), ["log", "--format=%s"])).toBe(
      "commit notes left uncommitted\n",
    );
  } finally {
    releaseStatus();
    spy.mockRestore();
    await (stopping ?? stop());
    await Bun.sleep(0);
    await drainCommits();
  }
});

async function waitFor<T>(promise: Promise<T>, label: string): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      promise,
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), 3000);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

test("startMemory reconciles existing files, and stop commits an outside edit", async () => {
  const file = join(vaultDir(env.dir), "orgs/A/org/a.md");
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, noteText("# A"));
  const stop = startMemory(env.db, { home: env.dir });
  expect(getIndexedByDisk(env.db, "orgs/A/org/a.md")).not.toBeNull();
  // FSEvents drops changes made in the first moments after a stream starts.
  await Bun.sleep(300);
  writeFileSync(file, noteText("# A\nedited"));
  for (const end = Date.now() + 2000; Date.now() < end; ) {
    if (env.db.query("SELECT 1 FROM note_writes WHERE op = 'outside'").get() !== null) break;
    await Bun.sleep(25);
  }
  await stop();
  // The note existed uncommitted at start, so its recovery commit and the outside edit are one commit.
  expect(await gitOutput(vaultDir(env.dir), ["log", "--format=%s"])).toBe("2 note changes\n");
  expect(await gitOutput(vaultDir(env.dir), ["show", "HEAD:orgs/A/org/a.md"])).toContain("edited");
});

test("startMemory tightens a 0755 vault to 0700 and refuses a symlinked one", async () => {
  mkdirSync(vaultDir(env.dir), { recursive: true, mode: 0o755 });
  chmodSync(vaultDir(env.dir), 0o755);
  const stop = startMemory(env.db, { home: env.dir });
  await stop();
  expect(statSync(vaultDir(env.dir)).mode & 0o777).toBe(0o700);

  const other = mkdtempSync(join(tmpdir(), "harness-vault-link-"));
  const home = mkdtempSync(join(tmpdir(), "harness-vault-home-"));
  try {
    symlinkSync(other, vaultDir(home));
    expect(() => startMemory(env.db, { home })).toThrow(/not usable: not a real directory/);
    expect(statSync(other).mode & 0o777).not.toBe(0o000);
  } finally {
    rmSync(other, { recursive: true, force: true });
    rmSync(home, { recursive: true, force: true });
  }
});
