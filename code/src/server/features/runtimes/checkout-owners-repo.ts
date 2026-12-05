import type { Database } from "bun:sqlite";
import { isAbsolute } from "node:path";

export type CheckoutObjectFormat = "sha1" | "sha256";
export type CheckoutOwnerState = "preparing" | "ready" | "publishing" | "conflict";

export interface CheckoutOwner {
  ownerId: string;
  canonicalSourceRepo: string;
  sourceGitDir: string;
  checkoutPath: string;
  privateGitDir: string;
  objectFormat: CheckoutObjectFormat;
  baseOid: string;
  publishedOid: string;
  state: CheckoutOwnerState;
  pendingExpectedOid: string | null;
  pendingNewOid: string | null;
  conflictReason: string | null;
  revision: number;
  publicationGeneration: number | null;
  createdAt: number;
  updatedAt: number;
  publicRef: string;
  branch: string;
}

export interface NewCheckoutOwner {
  ownerId: string;
  canonicalSourceRepo: string;
  sourceGitDir: string;
  checkoutPath: string;
  privateGitDir: string;
  objectFormat: CheckoutObjectFormat;
  baseOid: string;
}

interface DbCheckoutOwner {
  owner_id: string;
  canonical_source_repo: string;
  source_git_dir: string;
  checkout_path: string;
  private_git_dir: string;
  object_format: CheckoutObjectFormat;
  base_oid: string;
  published_oid: string;
  state: CheckoutOwnerState;
  pending_expected_oid: string | null;
  pending_new_oid: string | null;
  conflict_reason: string | null;
  revision: number;
  publication_generation: number | null;
  created_at: number;
  updated_at: number;
}

export class CheckoutOwnerError extends Error {
  constructor(
    readonly code: "invalid_input" | "not_found" | "conflict",
    message: string,
  ) {
    super(message);
    this.name = "CheckoutOwnerError";
  }
}

const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;

export function validateCheckoutOwnerId(value: string, label = "owner id"): void {
  if (!uuid.test(value)) throw new CheckoutOwnerError("invalid_input", `invalid ${label}`);
}

function absolutePath(value: string, label: string): void {
  if (value.includes("\0") || !isAbsolute(value)) {
    throw new CheckoutOwnerError("invalid_input", `${label} must be an absolute path`);
  }
}

export function validateCheckoutObjectId(value: string, format: CheckoutObjectFormat): void {
  const length = format === "sha1" ? 40 : 64;
  if (value.length !== length || !/^[0-9a-f]+$/.test(value)) {
    throw new CheckoutOwnerError("invalid_input", `invalid ${format} object id`);
  }
}

function toOwner(row: DbCheckoutOwner): CheckoutOwner {
  const branch = `harness/${row.owner_id}`;
  return {
    ownerId: row.owner_id,
    canonicalSourceRepo: row.canonical_source_repo,
    sourceGitDir: row.source_git_dir,
    checkoutPath: row.checkout_path,
    privateGitDir: row.private_git_dir,
    objectFormat: row.object_format,
    baseOid: row.base_oid,
    publishedOid: row.published_oid,
    state: row.state,
    pendingExpectedOid: row.pending_expected_oid,
    pendingNewOid: row.pending_new_oid,
    conflictReason: row.conflict_reason,
    revision: row.revision,
    publicationGeneration: row.publication_generation,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
    publicRef: `refs/heads/${branch}`,
    branch,
  };
}

function readOwner(db: Database, ownerId: string): CheckoutOwner | null {
  const row = db
    .query<DbCheckoutOwner, [string]>("SELECT * FROM private_git_owners WHERE owner_id = ?")
    .get(ownerId);
  return row ? toOwner(row) : null;
}

export function updateCheckoutOwner(
  db: Database,
  sql: string,
  ...bindings: (string | number)[]
): CheckoutOwner | null {
  const row = db.query<DbCheckoutOwner, (string | number)[]>(sql).get(...bindings);
  return row ? toOwner(row) : null;
}

export function requireCheckoutOwner(db: Database, ownerId: string): CheckoutOwner {
  const owner = readOwner(db, ownerId);
  if (!owner) throw new CheckoutOwnerError("not_found", `checkout owner not found: ${ownerId}`);
  return owner;
}

export function requireCheckoutOwnerRevision(db: Database, observed: CheckoutOwner): CheckoutOwner {
  const { ownerId, revision } = observed;
  const owner = requireCheckoutOwner(db, ownerId);
  if (owner.revision === revision) return owner;
  throw new CheckoutOwnerError("conflict", `checkout owner changed since observation: ${ownerId}`);
}

function conflictsWithOwner(db: Database, input: NewCheckoutOwner): string | null {
  const sourcePaths = new Set([input.canonicalSourceRepo, input.sourceGitDir]);
  const checkoutPaths = [input.checkoutPath, input.privateGitDir];
  if (new Set(checkoutPaths).size !== checkoutPaths.length) return checkoutPaths[1] ?? null;
  if (checkoutPaths.some((path) => sourcePaths.has(path))) {
    return checkoutPaths.find((path) => sourcePaths.has(path)) ?? null;
  }
  const owners = db
    .query<
      Pick<
        DbCheckoutOwner,
        "canonical_source_repo" | "source_git_dir" | "checkout_path" | "private_git_dir"
      >,
      []
    >(
      "SELECT canonical_source_repo, source_git_dir, checkout_path, private_git_dir FROM private_git_owners",
    )
    .all();
  for (const owner of owners) {
    const sources = [owner.canonical_source_repo, owner.source_git_dir];
    const checkouts = [owner.checkout_path, owner.private_git_dir];
    const collision = checkoutPaths.find(
      (path) => sources.includes(path) || checkouts.includes(path),
    );
    if (collision) return collision;
    const sourceCollision = [...sourcePaths].find((path) => checkouts.includes(path));
    if (sourceCollision) return sourceCollision;
  }
  return null;
}

export function createCheckoutOwner(db: Database, input: NewCheckoutOwner): CheckoutOwner {
  validateCheckoutOwnerId(input.ownerId);
  if (input.objectFormat !== "sha1" && input.objectFormat !== "sha256") {
    throw new CheckoutOwnerError("invalid_input", "invalid object format");
  }
  const paths: [string, string][] = [
    [input.canonicalSourceRepo, "canonical source repo"],
    [input.sourceGitDir, "source Git dir"],
    [input.checkoutPath, "checkout path"],
    [input.privateGitDir, "private Git dir"],
  ];
  for (const [value, label] of paths) {
    absolutePath(value, label);
  }
  validateCheckoutObjectId(input.baseOid, input.objectFormat);
  // This compares stored strings only; the controller must resolve real paths and ancestors before registration.
  return db
    .transaction(() => {
      const originalAttempt = db
        .query<{ owner_id: string }, [string]>(
          "SELECT owner_id FROM private_git_attempts WHERE run_id = ?",
        )
        .get(input.ownerId);
      if (originalAttempt && originalAttempt.owner_id !== input.ownerId) {
        throw new CheckoutOwnerError(
          "conflict",
          `original run already belongs to checkout owner: ${input.ownerId}`,
        );
      }
      const collision = conflictsWithOwner(db, input);
      if (collision) {
        throw new CheckoutOwnerError(
          "conflict",
          `checkout path overlaps a protected path: ${collision}`,
        );
      }
      const now = Date.now();
      db.run(
        `INSERT INTO private_git_owners
         (owner_id, canonical_source_repo, source_git_dir, checkout_path, private_git_dir,
          object_format, base_oid, published_oid, state, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'preparing', ?, ?)`,
        [
          input.ownerId,
          input.canonicalSourceRepo,
          input.sourceGitDir,
          input.checkoutPath,
          input.privateGitDir,
          input.objectFormat,
          input.baseOid,
          input.baseOid,
          now,
          now,
        ],
      );
      return requireCheckoutOwner(db, input.ownerId);
    })
    .immediate();
}

export function getCheckoutOwner(db: Database, ownerId: string): CheckoutOwner | null {
  validateCheckoutOwnerId(ownerId);
  return readOwner(db, ownerId);
}

export function findCheckoutOwner(db: Database, checkoutPath: string): CheckoutOwner | null {
  absolutePath(checkoutPath, "checkout path");
  const row = db
    .query<DbCheckoutOwner, [string]>("SELECT * FROM private_git_owners WHERE checkout_path = ?")
    .get(checkoutPath);
  return row ? toOwner(row) : null;
}

export function attachCheckoutAttempt(db: Database, ownerId: string, runId: string): void {
  validateCheckoutOwnerId(ownerId);
  validateCheckoutOwnerId(runId, "run id");
  db.transaction(() => {
    const originalOwner = readOwner(db, runId);
    if (originalOwner && originalOwner.ownerId !== ownerId) {
      throw new CheckoutOwnerError(
        "conflict",
        `original run belongs to its own checkout owner: ${runId}`,
      );
    }
    db.run(
      "INSERT INTO private_git_attempts (run_id, owner_id, created_at) VALUES (?, ?, ?) ON CONFLICT(run_id) DO NOTHING",
      [runId, ownerId, Date.now()],
    );
    const attempt = db
      .query<{ owner_id: string }, [string]>(
        "SELECT owner_id FROM private_git_attempts WHERE run_id = ?",
      )
      .get(runId);
    if (attempt?.owner_id !== ownerId) {
      throw new CheckoutOwnerError(
        "conflict",
        `run already belongs to another checkout owner: ${runId}`,
      );
    }
  }).immediate();
}

export function getCheckoutOwnerForRun(db: Database, runId: string): CheckoutOwner | null {
  validateCheckoutOwnerId(runId, "run id");
  const row = db
    .query<DbCheckoutOwner, [string]>(
      `SELECT o.* FROM private_git_owners o
       JOIN private_git_attempts a ON a.owner_id = o.owner_id WHERE a.run_id = ?`,
    )
    .get(runId);
  return row ? toOwner(row) : null;
}

export function markCheckoutReady(db: Database, observed: CheckoutOwner): CheckoutOwner {
  validateCheckoutOwnerId(observed.ownerId);
  const updated = updateCheckoutOwner(
    db,
    `UPDATE private_git_owners SET state = 'ready', revision = revision + 1, updated_at = ?
     WHERE owner_id = ? AND state = 'preparing' AND revision = ? RETURNING *`,
    Date.now(),
    observed.ownerId,
    observed.revision,
  );
  const owner = updated ?? requireCheckoutOwnerRevision(db, observed);
  if (owner.state === "ready") return owner;
  throw new CheckoutOwnerError("conflict", `checkout owner is ${owner.state}: ${owner.ownerId}`);
}
