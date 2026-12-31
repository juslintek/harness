import { expect, test } from "bun:test";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import type { CheckoutOwner, NewCheckoutOwner } from "./checkout-owners-repo";
import {
  attachCheckoutAttempt,
  createCheckoutOwner,
  getCheckoutOwner,
  getCheckoutOwnerForRun,
} from "./checkout-owners-repo";
import {
  finishPublication,
  markCheckoutConflict,
  markCheckoutReady,
  stagePublication,
} from "./checkout-publication-repo";
import { insertRun } from "./runs-repo";

const ownerA = "018e1234-5678-7abc-8def-0123456789ab";
const ownerB = "018e1234-5678-7abc-8def-0123456789ac";
const runA = "018e1234-5678-7abc-8def-0123456789ad";
const runB = "018e1234-5678-7abc-8def-0123456789ae";
const base = "1".repeat(40);
const next = "2".repeat(40);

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

function expectBunRefusesWrites(upgradedDb: ReturnType<typeof openDb>, owner: CheckoutOwner): void {
  insertRun(upgradedDb, {
    id: runB,
    taskId: null,
    agentId: "claude",
    model: null,
    repo: "/source",
    prompt: "p",
  });
  const refused = "checkout owner requires a Zig runtime";
  expect(() => attachCheckoutAttempt(upgradedDb, owner.ownerId, runB)).toThrow(refused);
  expect(getCheckoutOwnerForRun(upgradedDb, runB)).toBeNull();
  expect(() => markCheckoutReady(upgradedDb, { ...owner, storageMode: "legacy" })).toThrow(refused);
  expect(() => markCheckoutConflict(upgradedDb, owner, "test conflict")).toThrow(refused);
  expect(getCheckoutOwner(upgradedDb, owner.ownerId)).toEqual(owner);
  upgradedDb.run("UPDATE private_git_owners SET state = 'ready' WHERE owner_id = ?", [
    owner.ownerId,
  ]);
  expect(() => stagePublication(upgradedDb, { ...owner, state: "ready" }, base, next)).toThrow(
    refused,
  );
  upgradedDb.run(
    `UPDATE private_git_owners SET state = 'publishing', pending_expected_oid = ?, pending_new_oid = ?,
     revision = 1, publication_generation = 1 WHERE owner_id = ?`,
    [base, next, owner.ownerId],
  );
  const pending = getCheckoutOwner(upgradedDb, owner.ownerId);
  if (!pending) throw new Error("Linux checkout publication disappeared");
  expect(() => finishPublication(upgradedDb, pending, 1)).toThrow(refused);
  expect(getCheckoutOwner(upgradedDb, owner.ownerId)).toEqual(pending);
}

function expectOwnerIdImmutable(upgradedDb: ReturnType<typeof openDb>, owner: CheckoutOwner): void {
  const updateOwnerId = "UPDATE private_git_owners SET owner_id = ? WHERE owner_id = ?";
  upgradedDb.run(updateOwnerId, [owner.ownerId, owner.ownerId]);
  expect(() => upgradedDb.run(updateOwnerId, [ownerB, owner.ownerId])).toThrow(
    "checkout owner ID is immutable",
  );
  expect(getCheckoutOwner(upgradedDb, owner.ownerId)).toEqual(owner);
}

test("storage mode survives upgrade and Linux owners are read-only to Bun", () => {
  const upgradedDb = openDb(":memory:");
  try {
    migrate(upgradedDb, migrations.slice(0, -1));
    const old = input(ownerA);
    upgradedDb.run(
      `INSERT INTO private_git_owners
        (owner_id, canonical_source_repo, source_git_dir, checkout_path, private_git_dir,
         object_format, base_oid, published_oid, state, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, 'sha1', ?, ?, 'ready', 1, 1)`,
      [
        old.ownerId,
        old.canonicalSourceRepo,
        old.sourceGitDir,
        old.checkoutPath,
        old.privateGitDir,
        base,
        base,
      ],
    );
    migrate(upgradedDb, migrations);
    const legacy = getCheckoutOwner(upgradedDb, ownerA);
    if (!legacy) throw new Error("legacy checkout owner disappeared during migration");
    expect(legacy.storageMode).toBe("legacy");
    expect(() =>
      upgradedDb.run("UPDATE private_git_owners SET storage_mode = 'linux-srt-v1'"),
    ).toThrow("checkout owner storage mode is immutable");
    expectOwnerIdImmutable(upgradedDb, legacy);
    expect(createCheckoutOwner(upgradedDb, input(ownerB)).storageMode).toBe("legacy");

    const native = input(runA);
    const insertNative = `INSERT INTO private_git_owners
      (owner_id, canonical_source_repo, source_git_dir, checkout_path, private_git_dir,
       object_format, base_oid, published_oid, state, created_at, updated_at, storage_mode)
      VALUES (?, ?, ?, ?, ?, 'sha1', ?, ?, 'preparing', 1, 1, ?)`;
    const bindings = [
      native.ownerId,
      native.canonicalSourceRepo,
      native.sourceGitDir,
      native.checkoutPath,
      native.privateGitDir,
      base,
      base,
    ];
    expect(() => upgradedDb.run(insertNative, [...bindings, "unknown"])).toThrow(
      "CHECK constraint failed",
    );
    upgradedDb.run(insertNative, [...bindings, "linux-srt-v1"]);
    expect(() =>
      upgradedDb.run(insertNative.replace("INSERT", "INSERT OR REPLACE"), [...bindings, "legacy"]),
    ).toThrow("checkout owner storage mode is immutable");
    const owner = getCheckoutOwner(upgradedDb, native.ownerId);
    if (!owner) throw new Error("Linux checkout owner was not read");
    expect(owner.storageMode).toBe("linux-srt-v1");
    expectBunRefusesWrites(upgradedDb, owner);
  } finally {
    upgradedDb.close();
  }
});
