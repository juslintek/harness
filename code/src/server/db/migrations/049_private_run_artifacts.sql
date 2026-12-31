CREATE TABLE private_run_artifacts (
  run_id TEXT NOT NULL REFERENCES private_git_attempts(run_id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK (kind IN ('runs', 'run-scratch')),
  identity TEXT NOT NULL,
  PRIMARY KEY (run_id, kind)
) STRICT;
