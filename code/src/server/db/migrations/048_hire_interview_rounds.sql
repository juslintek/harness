CREATE TABLE hire_interview_rounds (
  candidate_id TEXT NOT NULL REFERENCES hire_candidates(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK (kind IN ('base', 'followup')),
  run_id TEXT UNIQUE,
  created_at INTEGER NOT NULL,
  settled_at INTEGER,
  PRIMARY KEY (candidate_id, kind)
) STRICT;

CREATE INDEX hire_interview_rounds_pending ON hire_interview_rounds(created_at, candidate_id)
  WHERE run_id IS NULL AND settled_at IS NULL;
