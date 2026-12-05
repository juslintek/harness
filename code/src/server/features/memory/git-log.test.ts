import "../../test-support/no-git-env";
import { afterEach, beforeEach, expect, spyOn, test } from "bun:test";
import { join } from "node:path";
import { gitOutput } from "../../git-env";
import { drainCommits, ensureVaultRepo, queueCommit, queueUncommitted } from "./git-log";
import { createNote, updateNote } from "./store";
import { aliceA, ctx, type Env, orgNote, setup, teardown } from "./store-test-kit";
import { vaultDir } from "./vault";

let env: Env;
beforeEach(() => {
  env = setup();
});
afterEach(() => teardown(env));

async function log(format: string): Promise<string[]> {
  const out = await gitOutput(vaultDir(env.dir), ["log", `--format=${format}`]);
  return (out ?? "").split("\n").filter((l) => l !== "");
}

test("three writes within 100 ms make one commit by the harness identity", async () => {
  const c = ctx(aliceA);
  const n = (await createNote(env.db, env.dir, c, orgNote, "one")).note;
  const m = updateNote(env.db, env.dir, c, n.id, n.hash, "two").note;
  updateNote(env.db, env.dir, c, m.id, m.hash, "three");
  await drainCommits();
  expect(await log("%an <%ae>")).toEqual(["harness <harness@localhost>"]);
  const files = await gitOutput(vaultDir(env.dir), ["ls-files"]);
  expect(files).toContain(orgNote.disk);
}, 30_000);

test("drain flushes the pending debounce and ignores nothing-to-commit", async () => {
  await ensureVaultRepo(env.dir);
  await Bun.write(join(vaultDir(env.dir), orgNote.disk), "# one");
  queueCommit(env.dir, "first");
  await drainCommits();
  queueCommit(env.dir, "nothing changed");
  const started = Date.now();
  await drainCommits();
  expect(Date.now() - started).toBeLessThan(400);
  expect(await log("%s")).toEqual(["first"]);
});

test("an unchanged drain does not run git commit", async () => {
  await ensureVaultRepo(env.dir);
  const real = Bun.spawn;
  let ranCommit = false;
  const spy = spyOn(Bun, "spawn").mockImplementation(((cmd: string[], opts: object) => {
    if (cmd.includes("commit")) ranCommit = true;
    return real(cmd, opts);
  }) as typeof Bun.spawn);
  try {
    queueCommit(env.dir, "nothing changed");
    await drainCommits();
    expect(ranCommit).toBe(false);
  } finally {
    spy.mockRestore();
  }
});

test("drain waits for commits queued while an earlier commit is running", async () => {
  await ensureVaultRepo(env.dir);
  let releaseFirst!: () => void;
  let releaseSecond!: () => void;
  let firstFinished!: () => void;
  let secondFinished!: () => void;
  const firstGate = new Promise<void>((resolve) => (releaseFirst = resolve));
  const secondGate = new Promise<void>((resolve) => (releaseSecond = resolve));
  const firstDone = new Promise<void>((resolve) => (firstFinished = resolve));
  const secondDone = new Promise<void>((resolve) => (secondFinished = resolve));
  const real = Bun.spawn;
  let commits = 0;
  const spy = spyOn(Bun, "spawn").mockImplementation(((cmd: string[], opts: object) => {
    const proc = real(cmd, opts);
    if (!cmd.includes("commit")) return proc;
    const number = ++commits;
    const exited = proc.exited.then(async (code) => {
      if (number === 1) {
        firstFinished();
        await firstGate;
      } else if (number === 2) {
        secondFinished();
        await secondGate;
      }
      return code;
    });
    return new Proxy(proc, {
      get(target, property) {
        return property === "exited" ? exited : Reflect.get(target, property, target);
      },
    });
  }) as typeof Bun.spawn);

  try {
    await Bun.write(join(vaultDir(env.dir), "orgs/o1/org/first.md"), "# first");
    queueCommit(env.dir, "first");
    let drained = false;
    const drain = drainCommits().then(() => (drained = true));
    await waitFor(firstDone, "first git commit");

    await Bun.write(join(vaultDir(env.dir), "orgs/o1/org/second.md"), "# second");
    queueCommit(env.dir, "second");
    await Bun.sleep(600);
    releaseFirst();
    await waitFor(secondDone, "second git commit");
    await Bun.sleep(0);
    expect(drained).toBe(false);

    releaseSecond();
    await drain;
    expect(await log("%s")).toEqual(["second", "first"]);
  } finally {
    releaseFirst();
    releaseSecond();
    spy.mockRestore();
    await drainCommits();
  }
});

async function waitFor(promise: Promise<void>, label: string): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    await Promise.race([
      promise,
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), 3000);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

test("startup queues a commit for valid notes left uncommitted", async () => {
  await ensureVaultRepo(env.dir);
  await Bun.write(join(vaultDir(env.dir), orgNote.disk), "# left behind");
  await queueUncommitted(env.dir, env.db);
  await drainCommits();
  expect(await log("%s")).toEqual(["commit notes left uncommitted"]);
});

test("a failed git status at startup still queues a commit instead of reading as no changes", async () => {
  await ensureVaultRepo(env.dir);
  await Bun.write(join(vaultDir(env.dir), orgNote.disk), "# left behind");
  const real = Bun.spawn;
  const spy = spyOn(Bun, "spawn").mockImplementation(((cmd: string[], opts: object) =>
    real(
      cmd.map((a) => (a === "status" ? "status-broken" : a)),
      opts,
    )) as typeof Bun.spawn);
  try {
    await queueUncommitted(env.dir, env.db);
  } finally {
    spy.mockRestore();
  }
  await drainCommits();
  expect(await log("%s")).toEqual(["commit notes left uncommitted"]);
});
