import type { Database } from "bun:sqlite";
import type { CheckoutOwner } from "./checkout-owners-repo";
import {
  CheckoutOwnerError,
  requireCheckoutOwner,
  requireLegacyCheckoutOwnerRevision,
  updateCheckoutOwner,
  validateCheckoutObjectId,
  validateCheckoutOwnerId,
} from "./checkout-owners-repo";

export function markCheckoutReady(db: Database, observed: CheckoutOwner): CheckoutOwner {
  validateCheckoutOwnerId(observed.ownerId);
  const updated = updateCheckoutOwner(
    db,
    `UPDATE private_git_owners SET state = 'ready', revision = revision + 1, updated_at = ?
     WHERE owner_id = ? AND state = 'preparing' AND revision = ?
       AND storage_mode = ? AND storage_mode = 'legacy' RETURNING *`,
    Date.now(),
    observed.ownerId,
    observed.revision,
    observed.storageMode,
  );
  const owner = updated ?? requireLegacyCheckoutOwnerRevision(db, observed);
  if (owner.state === "ready") return owner;
  throw new CheckoutOwnerError("conflict", `checkout owner is ${owner.state}: ${owner.ownerId}`);
}

export function stagePublication(
  db: Database,
  observed: CheckoutOwner,
  expectedOid: string,
  newOid: string,
): CheckoutOwner {
  const { ownerId } = observed;
  validateCheckoutOwnerId(ownerId);
  return db
    .transaction(() => {
      const owner = requireLegacyCheckoutOwnerRevision(db, observed);
      validateCheckoutObjectId(expectedOid, owner.objectFormat);
      validateCheckoutObjectId(newOid, owner.objectFormat);
      if (owner.state === "ready" && owner.publishedOid === newOid) return owner;
      if (
        owner.state === "publishing" &&
        owner.pendingExpectedOid === expectedOid &&
        owner.pendingNewOid === newOid
      ) {
        return owner;
      }
      if (owner.state !== "ready" || owner.publishedOid !== expectedOid) {
        throw new CheckoutOwnerError(
          "conflict",
          `publication base changed for checkout owner: ${ownerId}`,
        );
      }
      db.run(
        `UPDATE private_git_owners SET state = 'publishing', pending_expected_oid = ?, pending_new_oid = ?,
         revision = revision + 1, publication_generation = revision + 1, updated_at = ?
       WHERE owner_id = ?`,
        [expectedOid, newOid, Date.now(), ownerId],
      );
      return requireCheckoutOwner(db, ownerId);
    })
    .immediate();
}

export function finishPublication(
  db: Database,
  observed: CheckoutOwner,
  generation: number | null,
): CheckoutOwner {
  const { ownerId } = observed;
  validateCheckoutOwnerId(ownerId);
  if (generation === null || !Number.isSafeInteger(generation) || generation < 1) {
    throw new CheckoutOwnerError("invalid_input", "invalid checkout publication generation");
  }
  const finished = updateCheckoutOwner(
    db,
    `UPDATE private_git_owners SET published_oid = pending_new_oid, state = 'ready',
       pending_expected_oid = NULL, pending_new_oid = NULL, revision = revision + 1, updated_at = ?
     WHERE owner_id = ? AND state = 'publishing' AND publication_generation = ? AND revision = ?
       AND storage_mode = ? AND storage_mode = 'legacy'
     RETURNING *`,
    Date.now(),
    ownerId,
    generation,
    observed.revision,
    observed.storageMode,
  );
  if (finished) return finished;
  const owner = requireLegacyCheckoutOwnerRevision(db, observed);
  if (owner.state === "ready" && owner.publicationGeneration === generation) return owner;
  throw new CheckoutOwnerError(
    "conflict",
    `publication is not pending for checkout owner: ${ownerId}`,
  );
}

export function markCheckoutConflict(
  db: Database,
  observed: CheckoutOwner,
  reason: string,
): CheckoutOwner {
  validateCheckoutOwnerId(observed.ownerId);
  if (!reason.trim()) throw new CheckoutOwnerError("invalid_input", "conflict reason is required");
  const updated = updateCheckoutOwner(
    db,
    `UPDATE private_git_owners SET state = 'conflict', conflict_reason = ?, revision = revision + 1, updated_at = ?
     WHERE owner_id = ? AND revision = ? AND storage_mode = ? AND storage_mode = 'legacy'
       AND (state != 'conflict' OR conflict_reason != ?)
     RETURNING *`,
    reason,
    Date.now(),
    observed.ownerId,
    observed.revision,
    observed.storageMode,
    reason,
  );
  if (updated) return updated;
  return requireLegacyCheckoutOwnerRevision(db, observed);
}
