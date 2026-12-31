import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import type { NewCheckoutOwner } from "./checkout-owners-repo";
import {
  attachCheckoutAttempt,
  CheckoutOwnerError,
  createCheckoutOwner,
  findCheckoutOwner,
  getCheckoutOwner,
  getCheckoutOwnerForRun,
} from "./checkout-owners-repo";
import { markCheckoutReady } from "./checkout-publication-repo";
import { getRun, insertRun } from "./runs-repo";

const ownerA = "018e1234-5678-7abc-8def-0123456789ab";
const ownerB = "018e1234-5678-7abc-8def-0123456789ac";
const runA = "018e1234-5678-7abc-8def-0123456789ad";
const runB = "018e1234-5678-7abc-8def-0123456789ae";
const runC = "018e1234-5678-7abc-8def-0123456789af";
const base = "1".repeat(40);
const next = "2".repeat(40);

let dir: string;
let db: ReturnType<typeof openDb>;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "harness-private-git-"));
  db = openDb(join(dir, "harness.db"));
  migrate(db, migrations);
  for (const id of [ownerA, runA, runB, runC]) {
    insertRun(db, {
      id,
      taskId: null,
      agentId: "claude",
      model: null,
      repo: "/source",
      prompt: "p",
    });
  }
});

afterEach(() => {
  db.close();
  rmSync(dir, { recursive: true, force: true });
});

function input(ownerId = ownerA, suffix = ownerId.slice(-1), baseOid = base): NewCheckoutOwner {
  return {
    ownerId,
    canonicalSourceRepo: `/repos/source-${suffix}`,
    sourceGitDir: `/repos/source-${suffix}/.git`,
    checkoutPath: `/home/worktrees/${ownerId}`,
    privateGitDir: `/home/private-git/${ownerId}`,
    objectFormat: "sha1",
    baseOid,
  };
}

function ownerReady(ownerId = ownerA): void {
  markCheckoutReady(db, createCheckoutOwner(db, input(ownerId)));
}

test("migration preserves existing run rows and their public shape", () => {
  const legacyDb = openDb(join(dir, "legacy.db"));
  try {
    migrate(legacyDb, migrations.slice(0, 42));
    insertRun(legacyDb, {
      id: ownerB,
      taskId: null,
      agentId: "claude",
      model: null,
      repo: "/source",
      prompt: "legacy",
    });
    const before = getRun(legacyDb, ownerB);
    migrate(legacyDb, migrations);
    expect(getRun(legacyDb, ownerB)).toEqual(before);
    const migratedRun = getRun(legacyDb, ownerB);
    if (!migratedRun) throw new Error("legacy run disappeared during migration");
    expect(Object.keys(migratedRun)).toEqual([
      "id",
      "taskId",
      "memberId",
      "agentId",
      "model",
      "repo",
      "worktree",
      "branch",
      "prompt",
      "state",
      "reason",
      "createdAt",
      "startedAt",
      "endedAt",
      "attempt",
      "batchId",
      "accountId",
    ]);
  } finally {
    legacyDb.close();
  }
});

test("one original checkout owns multiple attempts without depending on its old run row", () => {
  ownerReady();
  attachCheckoutAttempt(db, ownerA, runA);
  attachCheckoutAttempt(db, ownerA, runB);
  attachCheckoutAttempt(db, ownerA, runB);
  expect(getCheckoutOwnerForRun(db, runA)?.ownerId).toBe(ownerA);
  expect(getCheckoutOwnerForRun(db, runB)?.publicRef).toBe(`refs/heads/harness/${ownerA}`);
  expect(findCheckoutOwner(db, `/home/worktrees/${ownerA}`)?.branch).toBe(`harness/${ownerA}`);
  db.run("DELETE FROM runs WHERE id = ?", [ownerA]);
  expect(getCheckoutOwner(db, ownerA)?.checkoutPath).toBe(`/home/worktrees/${ownerA}`);
  expect(getCheckoutOwnerForRun(db, runA)?.ownerId).toBe(ownerA);
});

test("validation, unique ownership and foreign keys reject invalid identities without overwriting", () => {
  expect(() => createCheckoutOwner(db, { ...input(), baseOid: "bad" })).toThrow(CheckoutOwnerError);
  expect(() => createCheckoutOwner(db, { ...input(), checkoutPath: "relative" })).toThrow(
    "checkout path must be an absolute path",
  );
  expect(() => createCheckoutOwner(db, { ...input(), privateGitDir: "/bad\0path" })).toThrow(
    "private Git dir must be an absolute path",
  );
  createCheckoutOwner(db, input());
  expect(() =>
    createCheckoutOwner(db, {
      ...input(ownerB, "b"),
      checkoutPath: `/home/worktrees/${ownerA}`,
    }),
  ).toThrow();
  createCheckoutOwner(db, input(ownerB, "b"));
  attachCheckoutAttempt(db, ownerA, runB);
  expect(() => attachCheckoutAttempt(db, ownerB, runB)).toThrow(
    "run already belongs to another checkout owner",
  );
  expect(() => attachCheckoutAttempt(db, ownerA, "018e1234-5678-7abc-8def-0123456789a0")).toThrow();
  attachCheckoutAttempt(db, ownerA, runA);
  createCheckoutOwner(db, input("018e1234-5678-7abc-8def-0123456789aa", "x"));
  expect(() => attachCheckoutAttempt(db, "018e1234-5678-7abc-8def-0123456789aa", runA)).toThrow(
    "run already belongs to another checkout owner",
  );
  expect(getCheckoutOwner(db, ownerA)?.publicRef).toBe(`refs/heads/harness/${ownerA}`);
});

test("an original run cannot be owned by a different checkout in either registration order", () => {
  createCheckoutOwner(db, input(ownerB, "b"));
  attachCheckoutAttempt(db, ownerB, ownerA);
  expect(() => createCheckoutOwner(db, input(ownerA, "a"))).toThrow(CheckoutOwnerError);
  expect(getCheckoutOwnerForRun(db, ownerA)?.ownerId).toBe(ownerB);

  createCheckoutOwner(db, input(runC, "c"));
  expect(() => attachCheckoutAttempt(db, ownerB, runC)).toThrow(CheckoutOwnerError);
});

test("owner registration rejects equal incompatible path roles", () => {
  expect(() =>
    createCheckoutOwner(db, {
      ...input(),
      privateGitDir: `/repos/source-${ownerA.slice(-1)}/.git`,
    }),
  ).toThrow(CheckoutOwnerError);
  createCheckoutOwner(db, input());
  expect(() =>
    createCheckoutOwner(db, {
      ...input(ownerB, "b"),
      privateGitDir: `/repos/source-${ownerA.slice(-1)}/.git`,
    }),
  ).toThrow(CheckoutOwnerError);
  expect(() =>
    createCheckoutOwner(db, {
      ...input(ownerB, "b"),
      checkoutPath: `/home/private-git/${ownerA}`,
    }),
  ).toThrow(CheckoutOwnerError);
  const sharedSource = input(ownerB, "b");
  sharedSource.canonicalSourceRepo = input().canonicalSourceRepo;
  sharedSource.sourceGitDir = input().sourceGitDir;
  expect(createCheckoutOwner(db, sharedSource).sourceGitDir).toBe(input().sourceGitDir);
  const privateFirstDb = openDb(join(dir, "private-first.db"));
  try {
    migrate(privateFirstDb, migrations);
    createCheckoutOwner(privateFirstDb, {
      ...input(ownerA, "a"),
      privateGitDir: "/repos/shared/.git",
    });
    expect(() =>
      createCheckoutOwner(privateFirstDb, {
        ...input(ownerB, "b"),
        canonicalSourceRepo: "/repos/shared",
        sourceGitDir: "/repos/shared/.git",
      }),
    ).toThrow(CheckoutOwnerError);
  } finally {
    privateFirstDb.close();
  }
});

test("marking an owner ready requires a current observation even after another caller readies it", () => {
  const preparing = createCheckoutOwner(db, input());
  const ready = markCheckoutReady(db, preparing);
  expect(() => markCheckoutReady(db, preparing)).toThrow(
    "checkout owner changed since observation",
  );
  expect(markCheckoutReady(db, ready)).toEqual(ready);
});

test("schema rejects pending publication pairs outside the publishing state", () => {
  createCheckoutOwner(db, input());
  expect(() =>
    db.run(
      `UPDATE private_git_owners SET state = 'ready', pending_expected_oid = ?, pending_new_oid = ?,
         revision = 1, publication_generation = 1 WHERE owner_id = ?`,
      [base, next, ownerA],
    ),
  ).toThrow();
});
