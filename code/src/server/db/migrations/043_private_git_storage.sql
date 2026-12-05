CREATE TABLE private_git_owners (
  owner_id TEXT PRIMARY KEY,
  canonical_source_repo TEXT NOT NULL,
  source_git_dir TEXT NOT NULL,
  checkout_path TEXT NOT NULL UNIQUE,
  private_git_dir TEXT NOT NULL UNIQUE,
  object_format TEXT NOT NULL CHECK (object_format IN ('sha1', 'sha256')),
  base_oid TEXT NOT NULL,
  published_oid TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('preparing', 'ready', 'publishing', 'conflict')),
  pending_expected_oid TEXT,
  pending_new_oid TEXT,
  conflict_reason TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  revision INTEGER NOT NULL DEFAULT 0 CHECK (revision BETWEEN 0 AND 9007199254740991),
  publication_generation INTEGER CHECK (publication_generation > 0 AND publication_generation <= revision),
  CHECK ((pending_expected_oid IS NULL) = (pending_new_oid IS NULL)),
  CHECK (length(base_oid) = CASE object_format WHEN 'sha1' THEN 40 ELSE 64 END),
  CHECK (base_oid NOT GLOB '*[^0-9a-f]*'),
  CHECK (length(published_oid) = CASE object_format WHEN 'sha1' THEN 40 ELSE 64 END),
  CHECK (published_oid NOT GLOB '*[^0-9a-f]*'),
  CHECK (pending_expected_oid IS NULL OR (
    length(pending_expected_oid) = CASE object_format WHEN 'sha1' THEN 40 ELSE 64 END AND
    pending_expected_oid NOT GLOB '*[^0-9a-f]*' AND pending_expected_oid = published_oid
  )),
  CHECK (pending_new_oid IS NULL OR (
    length(pending_new_oid) = CASE object_format WHEN 'sha1' THEN 40 ELSE 64 END AND
    pending_new_oid NOT GLOB '*[^0-9a-f]*'
  )),
  CHECK (state NOT IN ('preparing', 'ready') OR pending_new_oid IS NULL),
  CHECK (state != 'publishing' OR pending_new_oid IS NOT NULL),
  CHECK (pending_new_oid IS NULL OR publication_generation IS NOT NULL),
  CHECK ((state = 'conflict') = (conflict_reason IS NOT NULL))
) STRICT;

CREATE UNIQUE INDEX private_git_owners_source_ref
  ON private_git_owners (source_git_dir, 'refs/heads/harness/' || owner_id);

CREATE TABLE private_git_attempts (
  run_id TEXT PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE,
  owner_id TEXT NOT NULL REFERENCES private_git_owners(owner_id) ON DELETE RESTRICT,
  created_at INTEGER NOT NULL
) STRICT;

CREATE INDEX private_git_attempts_owner ON private_git_attempts (owner_id);
