import { afterEach, beforeEach, expect, spyOn, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import type { CheckoutOwner, NewCheckoutOwner } from "./checkout-owners-repo";
import {
  CheckoutOwnerError,
  createCheckoutOwner,
  getCheckoutOwner,
  markCheckoutReady,
} from "./checkout-owners-repo";
import {
  finishPublication,
  markCheckoutConflict,
  stagePublication,
} from "./checkout-publication-repo";

const ownerA = "018e1234-5678-7abc-8def-0123456789ab";
const ownerB = "018e1234-5678-7abc-8def-0123456789ac";
const base = "1".repeat(40);
const next = "2".repeat(40);
const alternate = "3".repeat(40);

let dir: string;
let db: ReturnType<typeof openDb>;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "harness-private-git-"));
  db = openDb(join(dir, "harness.db"));
  migrate(db, migrations);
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

function ownerReady(): CheckoutOwner {
  return markCheckoutReady(db, createCheckoutOwner(db, input()));
}

test("staging retries reuse the exact pending pair and completion retries use its generation", () => {
  const ready = ownerReady();
  expect(() => finishPublication(db, ready, ready.publicationGeneration)).toThrow(
    "invalid checkout publication generation",
  );
  const pending = stagePublication(db, ready, base, next);
  expect(pending.revision).toBe(ready.revision + 1);
  expect(pending.publicationGeneration).toBe(pending.revision);
  expect(stagePublication(db, pending, base, next)).toEqual(pending);
  expect(() => stagePublication(db, pending, base, alternate)).toThrow(CheckoutOwnerError);
  expect(() => stagePublication(db, pending, alternate, "4".repeat(40))).toThrow(
    "publication base changed",
  );
  expect(() => finishPublication(db, pending, pending.revision + 1)).toThrow(
    "publication is not pending",
  );
  const finished = finishPublication(db, pending, pending.publicationGeneration);
  expect(finished).toMatchObject({
    state: "ready",
    publishedOid: next,
    revision: pending.revision + 1,
    publicationGeneration: pending.publicationGeneration,
    pendingExpectedOid: null,
    pendingNewOid: null,
  });
  expect(() => finishPublication(db, pending, pending.publicationGeneration)).toThrow(
    "checkout owner changed since observation",
  );
  expect(finishPublication(db, finished, pending.publicationGeneration)).toEqual(finished);
  expect(stagePublication(db, finished, base, next)).toEqual(finished);
});

test("confirmed-target shortcuts cannot hide preparation, conflict or another pending pair", () => {
  const preparing = createCheckoutOwner(db, input());
  expect(() => stagePublication(db, preparing, alternate, base)).toThrow(CheckoutOwnerError);
  const ready = markCheckoutReady(db, preparing);
  const pending = stagePublication(db, ready, base, next);
  expect(() => stagePublication(db, pending, alternate, base)).toThrow(CheckoutOwnerError);
  const published = finishPublication(db, pending, pending.publicationGeneration);
  const conflict = markCheckoutConflict(db, published, "later source conflict");
  expect(() => finishPublication(db, conflict, pending.publicationGeneration)).toThrow(
    "publication is not pending",
  );
  expect(getCheckoutOwner(db, ownerA)).toMatchObject({ state: "conflict", publishedOid: next });
});

test("a delayed stage cannot create a journal or confirm its target after an owner round trip", () => {
  using peer = openDb(join(dir, "harness.db"));
  const observed = ownerReady();
  const first = stagePublication(peer, observed, base, next);
  expect(() => stagePublication(db, observed, base, next)).toThrow(
    "checkout owner changed since observation",
  );
  const published = finishPublication(peer, first, first.publicationGeneration);
  expect(() => stagePublication(db, observed, base, next)).toThrow(
    "checkout owner changed since observation",
  );
  const reverted = stagePublication(peer, published, next, base);
  const current = finishPublication(peer, reverted, reverted.publicationGeneration);

  expect(current).toMatchObject({
    publishedOid: observed.publishedOid,
    state: observed.state,
    revision: observed.revision + 4,
  });
  expect(() => stagePublication(db, observed, base, next)).toThrow(
    "checkout owner changed since observation",
  );
  expect(() => stagePublication(db, observed, next, base)).toThrow(
    "checkout owner changed since observation",
  );
  expect(getCheckoutOwner(db, ownerA)).toEqual(current);
  expect(stagePublication(db, current, base, next)).toMatchObject({
    state: "publishing",
    revision: current.revision + 1,
  });
});

test("a delayed finisher cannot complete a later journal for the same pair", () => {
  const ready = ownerReady();
  const first = stagePublication(db, ready, base, next);
  const published = finishPublication(db, first, first.publicationGeneration);
  const reverted = stagePublication(db, published, next, base);
  const current = finishPublication(db, reverted, reverted.publicationGeneration);
  const repeated = stagePublication(db, current, base, next);

  expect(repeated.publicationGeneration).not.toBe(first.publicationGeneration);
  expect(() => finishPublication(db, first, first.publicationGeneration)).toThrow(
    "checkout owner changed since observation",
  );
  expect(() => finishPublication(db, repeated, first.publicationGeneration)).toThrow(
    "publication is not pending",
  );
  expect(getCheckoutOwner(db, ownerA)).toEqual(repeated);
  const finished = finishPublication(db, repeated, repeated.publicationGeneration);
  expect(finished.publishedOid).toBe(next);
  expect(() => finishPublication(db, finished, first.publicationGeneration)).toThrow(
    "publication is not pending",
  );
});

test("a finish returns its own snapshot even when SQLite advances the owner after the update", () => {
  const ready = ownerReady();
  const pending = stagePublication(db, ready, base, next);
  db.run(`
    CREATE TEMP TRIGGER advance_after_publication
    AFTER UPDATE ON private_git_owners
    WHEN OLD.state = 'publishing' AND NEW.state = 'ready' AND NEW.published_oid = '${next}'
    BEGIN
      UPDATE private_git_owners SET state = 'publishing', pending_expected_oid = '${next}',
        pending_new_oid = '${alternate}', publication_generation = revision + 1, revision = revision + 1
      WHERE owner_id = NEW.owner_id;
      UPDATE private_git_owners SET state = 'ready', published_oid = pending_new_oid,
        pending_expected_oid = NULL, pending_new_oid = NULL, revision = revision + 1
      WHERE owner_id = NEW.owner_id;
    END
  `);

  expect(finishPublication(db, pending, pending.publicationGeneration)).toMatchObject({
    publishedOid: next,
    state: "ready",
    revision: pending.revision + 1,
    publicationGeneration: pending.publicationGeneration,
  });
  expect(getCheckoutOwner(db, ownerA)).toMatchObject({
    publishedOid: alternate,
    state: "ready",
    revision: pending.revision + 3,
    publicationGeneration: pending.revision + 2,
  });
});

test("conflicts retain both private paths and the pending publication", () => {
  const ready = ownerReady();
  const pending = stagePublication(db, ready, base, next);
  const conflict = markCheckoutConflict(db, pending, "source ref moved");
  expect(markCheckoutConflict(db, conflict, "source ref moved")).toEqual(conflict);
  expect(conflict).toMatchObject({
    state: "conflict",
    conflictReason: "source ref moved",
    checkoutPath: `/home/worktrees/${ownerA}`,
    privateGitDir: `/home/private-git/${ownerA}`,
    publishedOid: base,
    pendingExpectedOid: base,
    pendingNewOid: next,
  });
});

test("a stale conflict report cannot freeze a later publication", () => {
  const observation = ownerReady();
  const first = stagePublication(db, observation, base, next);
  const published = finishPublication(db, first, first.publicationGeneration);
  const pending = stagePublication(db, published, next, alternate);
  expect(() => markCheckoutConflict(db, observation, "delayed source error")).toThrow(
    "checkout owner changed since observation",
  );
  expect(getCheckoutOwner(db, ownerA)).toEqual(pending);
});

test("a stale conflict report cannot freeze an owner after a round trip in the same millisecond", () => {
  using _clock = spyOn(Date, "now").mockReturnValue(1234);
  const observation = ownerReady();
  const forward = stagePublication(db, observation, base, next);
  const published = finishPublication(db, forward, forward.publicationGeneration);
  const revert = stagePublication(db, published, next, base);
  const current = finishPublication(db, revert, revert.publicationGeneration);

  expect(current).toMatchObject({
    publishedOid: observation.publishedOid,
    state: observation.state,
    updatedAt: observation.updatedAt,
    revision: observation.revision + 4,
  });
  expect(() => markCheckoutConflict(db, observation, "delayed source error")).toThrow(
    "checkout owner changed since observation",
  );
  expect(getCheckoutOwner(db, ownerA)).toEqual(current);
});

test("the schema rejects a pending journal without a generation", () => {
  const ready = ownerReady();
  expect(() =>
    db.run(
      `UPDATE private_git_owners SET state = 'publishing', pending_expected_oid = ?, pending_new_oid = ?
       WHERE owner_id = ?`,
      [base, next, ownerA],
    ),
  ).toThrow("CHECK constraint failed");
  expect(getCheckoutOwner(db, ownerA)).toEqual(ready);
});

test("SHA-256 object ids are checked at their native length", () => {
  const sha256 = input(ownerB, "b", "a".repeat(64));
  sha256.objectFormat = "sha256";
  const owner = createCheckoutOwner(db, sha256);
  expect(owner.baseOid).toHaveLength(64);
  expect(() => stagePublication(db, owner, "b".repeat(40), "c".repeat(64))).toThrow(
    "invalid sha256 object id",
  );
  expect(() => stagePublication(db, owner, "a".repeat(64), "c".repeat(64))).toThrow(
    CheckoutOwnerError,
  );
});
