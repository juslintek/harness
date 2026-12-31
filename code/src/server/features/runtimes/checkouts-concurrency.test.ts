import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import type { CheckoutOwner, NewCheckoutOwner } from "./checkout-owners-repo";
import {
  createCheckoutOwner,
  getCheckoutOwner,
  getCheckoutOwnerForRun,
} from "./checkout-owners-repo";
import { markCheckoutReady } from "./checkout-publication-repo";

const ownerA = "018e1234-5678-7abc-8def-0123456789ab";
const ownerB = "018e1234-5678-7abc-8def-0123456789ac";
const base = "1".repeat(40);
const next = "2".repeat(40);
const alternate = "3".repeat(40);

let dir: string;
let db: ReturnType<typeof openDb>;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "harness-private-git-race-"));
  db = openDb(join(dir, "harness.db"));
  migrate(db, migrations);
  for (const id of [ownerA, ownerB]) {
    db.run(
      `INSERT INTO runs (id, agent_id, repo, prompt, state, created_at)
       VALUES (?, 'claude', '/source', 'p', 'queued', 1)`,
      [id],
    );
  }
});

afterEach(() => {
  db.close();
  rmSync(dir, { recursive: true, force: true });
});

function input(ownerId: string, suffix: string): NewCheckoutOwner {
  return {
    ownerId,
    canonicalSourceRepo: `/repos/source-${suffix}`,
    sourceGitDir: `/repos/source-${suffix}/.git`,
    checkoutPath: `/home/worktrees/${ownerId}`,
    privateGitDir: `/home/private-git/${ownerId}`,
    objectFormat: "sha1",
    baseOid: base,
  };
}

interface RaceAction {
  operation: "createCheckoutOwner" | "attachCheckoutAttempt" | "stagePublication";
  args: unknown[];
}

interface RaceOutcome {
  status: "accepted" | "conflict";
  value: unknown;
}

async function raceSqliteActions(actions: RaceAction[]) {
  const raceDir = mkdtempSync(join(dir, "actions-"));
  const start = join(raceDir, "start");
  const ownerModule = new URL("./checkout-owners-repo.ts", import.meta.url).href;
  const publicationModule = new URL("./checkout-publication-repo.ts", import.meta.url).href;
  const dbModule = new URL("../../db/db.ts", import.meta.url).href;
  const workerScript = `
    import { existsSync, writeFileSync } from "node:fs";
    const [{ openDb }, owners, publications] = await Promise.all([
      import(process.env.DB_MODULE), import(process.env.OWNER_MODULE), import(process.env.PUBLICATION_MODULE)
    ]);
    const operations = new Map([
      ["createCheckoutOwner", owners.createCheckoutOwner],
      ["attachCheckoutAttempt", owners.attachCheckoutAttempt],
      ["stagePublication", publications.stagePublication],
    ]);
    const operation = operations.get(process.env.OPERATION);
    if (!operation) throw new Error("unsupported race operation: " + process.env.OPERATION);
    const db = openDb(process.env.DB_FILE);
    writeFileSync(process.env.READY, "ready");
    while (!existsSync(process.env.START)) await Bun.sleep(5);
    try {
      const result = operation(db, ...JSON.parse(process.env.ARGS));
      writeFileSync(process.env.OUTPUT, JSON.stringify({ status: "accepted", value: result ?? null }));
    } catch (error) {
      if (error?.name === "CheckoutOwnerError" && error.code === "conflict") {
        writeFileSync(process.env.OUTPUT, JSON.stringify({ status: "conflict", value: null }));
      } else {
        console.error(error);
        process.exitCode = 1;
      }
    } finally {
      db.close();
    }
  `;
  const workers = actions.map((action, index) => {
    const ready = join(raceDir, `ready-${index}`);
    const output = join(raceDir, `output-${index}`);
    const child = Bun.spawn([process.execPath, "-e", workerScript], {
      env: {
        DB_MODULE: dbModule,
        OWNER_MODULE: ownerModule,
        PUBLICATION_MODULE: publicationModule,
        DB_FILE: join(dir, "harness.db"),
        OPERATION: action.operation,
        ARGS: JSON.stringify(action.args),
        READY: ready,
        START: start,
        OUTPUT: output,
      },
      stdout: "ignore",
      stderr: "pipe",
    });
    return { child, ready, output, stderr: new Response(child.stderr).text() };
  });
  try {
    for (let attempt = 0; attempt < 200; attempt++) {
      const allReady = await Promise.all(workers.map(({ ready }) => Bun.file(ready).exists()));
      if (allReady.every(Boolean)) break;
      await Bun.sleep(10);
    }
    const ready = await Promise.all(workers.map(({ ready }) => Bun.file(ready).exists()));
    if (!ready.every(Boolean)) {
      throw new Error(`race workers did not become ready: ${JSON.stringify(ready)}`);
    }
    writeFileSync(start, "go");
    const [exits, errors] = await Promise.all([
      Promise.all(workers.map(({ child }) => child.exited)),
      Promise.all(workers.map(({ stderr }) => stderr)),
    ]);
    const outcomes = await Promise.all(
      workers.map(async ({ output }) =>
        (await Bun.file(output).exists()) ? ((await Bun.file(output).json()) as RaceOutcome) : null,
      ),
    );
    return { ready, exits, errors, outcomes };
  } finally {
    for (const { child } of workers) {
      if (child.exitCode === null) child.kill("SIGKILL");
    }
    await Promise.all(workers.map(({ child }) => child.exited));
    rmSync(raceDir, { recursive: true, force: true });
  }
}

test("competing publications store exactly the OID reported by the winning process", async () => {
  const first = createCheckoutOwner(db, input(ownerA, "a"));
  const ready = markCheckoutReady(db, first);
  const raced = await raceSqliteActions([
    { operation: "stagePublication", args: [ready, base, next] },
    { operation: "stagePublication", args: [ready, base, alternate] },
  ]);
  expect(raced.ready).toEqual([true, true]);
  expect(raced.exits).toEqual([0, 0]);
  expect(raced.errors).toEqual(["", ""]);
  expect(raced.outcomes.filter((outcome) => outcome?.status === "accepted")).toHaveLength(1);
  expect(raced.outcomes.filter((outcome) => outcome?.status === "conflict")).toHaveLength(1);
  const winner = raced.outcomes.find((outcome) => outcome?.status === "accepted");
  const winningRow = winner?.value as CheckoutOwner | null;
  if (!winningRow) throw new Error("winning process did not return its owner snapshot");
  const pending = getCheckoutOwner(db, ownerA);
  if (!pending) throw new Error("checkout owner disappeared after publication race");
  const pendingNewOid = pending.pendingNewOid;
  if (!pendingNewOid) throw new Error("winning publication was not retained");
  const reportedNewOid = winningRow.pendingNewOid;
  if (!reportedNewOid) throw new Error("winning process did not return its pending OID");
  expect(pendingNewOid).toBe(reportedNewOid);
  expect([next, alternate]).toContain(pendingNewOid);
  expect(pending.publishedOid).toBe(first.baseOid);
});

test("owner creation and original-run attachment cannot race into split ownership", async () => {
  createCheckoutOwner(db, input(ownerB, "b"));
  const raced = await raceSqliteActions([
    { operation: "createCheckoutOwner", args: [input(ownerA, "a")] },
    { operation: "attachCheckoutAttempt", args: [ownerB, ownerA] },
  ]);
  expect(raced.ready).toEqual([true, true]);
  expect(raced.exits).toEqual([0, 0]);
  expect(raced.errors).toEqual(["", ""]);
  expect(raced.outcomes.filter((outcome) => outcome?.status === "accepted")).toHaveLength(1);
  expect(raced.outcomes.filter((outcome) => outcome?.status === "conflict")).toHaveLength(1);
  const ownerCreated = getCheckoutOwner(db, ownerA) !== null;
  expect(getCheckoutOwnerForRun(db, ownerA)?.ownerId).toBe(ownerCreated ? undefined : ownerB);
});

test("concurrent owner records cannot cross source and private path roles", async () => {
  const sourceOwner = {
    ...input(ownerA, "a"),
    canonicalSourceRepo: "/repos/shared",
    sourceGitDir: "/repos/shared/.git",
  };
  const privateOwner = {
    ...input(ownerB, "b"),
    privateGitDir: sourceOwner.sourceGitDir,
  };
  const raced = await raceSqliteActions([
    { operation: "createCheckoutOwner", args: [sourceOwner] },
    { operation: "createCheckoutOwner", args: [privateOwner] },
  ]);
  expect(raced.ready).toEqual([true, true]);
  expect(raced.exits).toEqual([0, 0]);
  expect(raced.errors).toEqual(["", ""]);
  expect(raced.outcomes.filter((outcome) => outcome?.status === "accepted")).toHaveLength(1);
  expect(raced.outcomes.filter((outcome) => outcome?.status === "conflict")).toHaveLength(1);
  expect(
    Number(getCheckoutOwner(db, ownerA) !== null) + Number(getCheckoutOwner(db, ownerB) !== null),
  ).toBe(1);
});
