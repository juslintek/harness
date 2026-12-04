import "../../test-support/no-git-env";
import { afterEach, beforeEach, expect, spyOn, test } from "bun:test";
import { Buffer } from "node:buffer";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { gitOutput } from "../../git-env";
import { readCatFileBatch } from "./git-batch";
import { drainCommits, ensureVaultRepo, queueCommit } from "./git-log";
import { type Env, orgNote, setup, teardown } from "./store-test-kit";
import { vaultDir } from "./vault";

let env: Env;
beforeEach(() => {
  env = setup();
});
afterEach(() => teardown(env));

async function log(format: string): Promise<string[]> {
  const out = await gitOutput(vaultDir(env.dir), ["log", `--format=${format}`]);
  return (out ?? "").split("\n").filter((line) => line !== "");
}

test("staged note blobs are checked in batches and only safe content reaches history", async () => {
  const vault = vaultDir(env.dir);
  await ensureVaultRepo(env.dir);
  const dir = join(vault, "orgs", "o1", "org");
  mkdirSync(dir, { recursive: true });
  for (let i = 0; i < 204; i++) {
    writeFileSync(join(dir, `bulk-${i}.md`), `# Ąžuolas ${i}\nline two\n`);
  }
  writeFileSync(join(dir, "bulk-204.md"), "# Late note\npassword=hunter2\n");

  const real = Bun.spawn;
  const launches: string[][] = [];
  const spy = spyOn(Bun, "spawn").mockImplementation(((cmd: string[], opts: object) => {
    if (cmd[0] === "git") launches.push(cmd);
    return real(cmd, opts);
  }) as typeof Bun.spawn);
  const realSync = Bun.spawnSync;
  const syncLaunches: string[][] = [];
  const syncSpy = spyOn(Bun, "spawnSync").mockImplementation(((cmd: string[], opts: object) => {
    if (cmd[0] === "git") syncLaunches.push(cmd);
    return realSync(cmd, opts);
  }) as typeof Bun.spawnSync);
  const errors: string[] = [];
  const originalError = console.error;
  const beforeTrace = process.env.GIT_TRACE_PERFORMANCE;
  console.error = (...args: unknown[]) => errors.push(args.join(" "));
  process.env.GIT_TRACE_PERFORMANCE = "1";
  try {
    queueCommit(env.dir, "bulk notes");
    await drainCommits();
  } finally {
    if (beforeTrace === undefined) delete process.env.GIT_TRACE_PERFORMANCE;
    else process.env.GIT_TRACE_PERFORMANCE = beforeTrace;
    console.error = originalError;
    spy.mockRestore();
    syncSpy.mockRestore();
  }

  const files = (await gitOutput(vault, ["ls-tree", "-r", "--name-only", "HEAD"])) ?? "";
  const committed = files.split("\n").filter(Boolean);
  expect(committed).toEqual(
    Array.from({ length: 204 }, (_, i) => `orgs/o1/org/bulk-${i}.md`).sort(),
  );
  expect(await gitOutput(vault, ["show", "HEAD:orgs/o1/org/bulk-0.md"])).toContain("Ąžuolas 0");
  expect(await gitOutput(vault, ["diff", "--cached", "--name-only"])).toBe("");
  expect(launches.filter((cmd) => cmd.includes("--batch"))).toHaveLength(2);
  expect(launches.filter((cmd) => cmd.includes("show"))).toHaveLength(0);
  expect(launches.length + syncLaunches.length).toBeLessThan(30);
  expect(errors.join("\n")).toContain("bulk-204.md: it still holds a secret");
  expect(errors.join("\n")).not.toContain("not a note");
});

test("cat-file batch framing reads exact UTF-8 blobs and rejects malformed records", () => {
  const oid = "a".repeat(40);
  const content = Buffer.from("# Ąžuolas\nline two\n");
  const batch = Buffer.concat([
    Buffer.from(`${oid} blob ${content.length}\n`),
    content,
    Buffer.from("\n"),
  ]);
  expect(readCatFileBatch([oid], batch)).toEqual([content.toString("utf8")]);
  expect(() => readCatFileBatch([oid], Buffer.from(`${oid} missing\n`))).toThrow();
  expect(() => readCatFileBatch([oid], Buffer.from(`${"b".repeat(40)} blob 0\n\n`))).toThrow(
    "unexpected staged object",
  );
  expect(() => readCatFileBatch([oid], Buffer.from(`${oid} tree 0\n\n`))).toThrow(
    "unexpected staged object",
  );
  expect(() =>
    readCatFileBatch([oid], Buffer.from(`${oid} blob 999999999999999999999999\n`)),
  ).toThrow("invalid blob size");
  expect(() => readCatFileBatch([oid], Buffer.from(`${oid} blob 5\nabc\n`))).toThrow(
    "truncated blob",
  );
  expect(() =>
    readCatFileBatch(
      [oid],
      Buffer.concat([Buffer.from(`${oid} blob 1\n`), Buffer.from([255]), Buffer.from("\n")]),
    ),
  ).toThrow("non-UTF-8 note blob");
  expect(() =>
    readCatFileBatch(
      [oid],
      Buffer.concat([Buffer.from(`${oid} blob 1`), Buffer.from([255, 10, 120, 10])]),
    ),
  ).toThrow("malformed header");
  expect(() => readCatFileBatch([oid], Buffer.from(`${oid} blob 1\nx\nextra`))).toThrow(
    "trailing batch data",
  );
});

test("a failed real cat-file batch cannot commit or log the staged secret", async () => {
  const vault = vaultDir(env.dir);
  const secret = "password=cat-file-fault-secret";
  await ensureVaultRepo(env.dir);
  await Bun.write(join(vault, orgNote.disk), `# Note\n${secret}\n`);
  await gitOutput(vault, ["add", orgNote.disk]);
  expect(await gitOutput(vault, ["show", `:${orgNote.disk}`])).toContain(secret);

  const real = Bun.spawn;
  const spy = spyOn(Bun, "spawn").mockImplementation(((cmd: string[], opts: object) => {
    if (!cmd.includes("--batch")) return real(cmd, opts);
    return real(
      [
        process.execPath,
        "-e",
        'import { spawnSync } from "node:child_process"; const result = spawnSync("git", process.argv.slice(1), { stdio: "inherit" }); process.exit(result.error || result.status !== 0 ? 74 : 73)',
        "--",
        ...cmd.slice(1),
      ],
      opts,
    );
  }) as typeof Bun.spawn);
  const errors: string[] = [];
  const originalError = console.error;
  console.error = (...args: unknown[]) => errors.push(args.join(" "));
  try {
    queueCommit(env.dir, "failed batch");
    await drainCommits();
  } finally {
    console.error = originalError;
    spy.mockRestore();
  }

  expect(await log("%s")).toEqual([]);
  expect(await gitOutput(vault, ["show", `:${orgNote.disk}`])).toContain(secret);
  expect(errors.join("\n")).toContain("git cat-file --batch failed: exit code 73");
  expect(errors.join("\n")).not.toContain(secret);
});
