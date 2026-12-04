import "../../test-support/no-git-env";
import { afterEach, beforeEach, expect, spyOn, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { gitOutput } from "../../git-env";
import { startMemory } from "./api";
import { drainCommits, ensureVaultRepo, queueCommit } from "./git-log";
import { noteText } from "./index-test-kit";
import * as lessonsRecoverModule from "./lessons-recover";
import * as reconcileModule from "./reconcile";
import { type Env, setup, teardown } from "./store-test-kit";
import { vaultDir } from "./vault";
import * as watcherModule from "./watcher";

let env: Env;
beforeEach(() => {
  env = setup();
});
afterEach(() => teardown(env));

// A file written while reconcile walks the vault is missed on platforms whose watcher only reports
// changes made after it attached (inotify), so the watcher has to exist before reconcile starts.
test("startMemory attaches the watcher before it reconciles", async () => {
  const order: string[] = [];
  const watch = watcherModule.watchVault;
  const walk = reconcileModule.reconcile;
  const spies = [
    spyOn(watcherModule, "watchVault").mockImplementation((...args) => {
      order.push("watch");
      return watch(...args);
    }),
    spyOn(reconcileModule, "reconcile").mockImplementation((...args) => {
      order.push("reconcile");
      return walk(...args);
    }),
  ];
  try {
    await startMemory(env.db, { home: env.dir })();
  } finally {
    for (const s of spies) s.mockRestore();
  }
  expect(order).toEqual(["watch", "reconcile"]);
});

test("startMemory closes the watcher when reconcile throws", () => {
  let closed = false;
  const spawn = spyOn(Bun, "spawn");
  const spies = [
    spyOn(watcherModule, "watchVault").mockImplementation(() => () => {
      closed = true;
    }),
    spyOn(reconcileModule, "reconcile").mockImplementation(() => {
      throw new Error("boom");
    }),
  ];
  try {
    expect(() => startMemory(env.db, { home: env.dir })).toThrow("boom");
    expect(spawn).not.toHaveBeenCalled();
  } finally {
    spawn.mockRestore();
    for (const s of spies) s.mockRestore();
  }
  expect(closed).toBe(true);
});

test("stop drains queued notes when lesson recovery fails", async () => {
  const file = join(vaultDir(env.dir), "orgs/Z/org/a.md");
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, noteText("# A"));
  await ensureVaultRepo(env.dir);
  queueCommit(env.dir, "queued note");

  const failure = new Error("lesson recovery failed");
  const finish = spyOn(lessonsRecoverModule, "finishAcceptedLessons").mockImplementation(() =>
    Promise.reject(failure),
  );
  const stop = startMemory(env.db, { home: env.dir });
  try {
    await expect(stop()).rejects.toBe(failure);
    expect(await gitOutput(vaultDir(env.dir), ["log", "--format=%s"])).toBe("2 note changes\n");
    expect(await gitOutput(vaultDir(env.dir), ["ls-tree", "-r", "--name-only", "HEAD"])).toContain(
      "orgs/Z/org/a.md",
    );
  } finally {
    finish.mockRestore();
    await drainCommits();
  }
});
