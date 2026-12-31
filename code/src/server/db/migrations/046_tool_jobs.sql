CREATE TABLE tool_jobs (
  id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
  actor_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  org_id TEXT,
  tool TEXT NOT NULL CHECK (length(tool) BETWEEN 1 AND 128),
  input_json TEXT NOT NULL,
  callback_hash TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('queued', 'running', 'waiting', 'completed', 'failed', 'cancelled')),
  expires_at INTEGER NOT NULL,
  lease_owner TEXT,
  lease_until INTEGER,
  lease_generation INTEGER NOT NULL DEFAULT 0 CHECK (lease_generation >= 0),
  last_sequence INTEGER NOT NULL DEFAULT 0 CHECK (last_sequence >= 0),
  result_json TEXT,
  error TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  CHECK ((lease_owner IS NULL) = (lease_until IS NULL)),
  CHECK (status != 'running' OR lease_owner IS NOT NULL)
) STRICT;

CREATE INDEX tool_jobs_actor_created ON tool_jobs(actor_id, created_at DESC);
CREATE INDEX tool_jobs_ready ON tool_jobs(status, lease_until, created_at);
CREATE INDEX tool_jobs_expiry ON tool_jobs(expires_at, status);

CREATE TABLE tool_job_events (
  job_id TEXT NOT NULL REFERENCES tool_jobs(id) ON DELETE CASCADE,
  sequence INTEGER NOT NULL CHECK (sequence > 0),
  idempotency_key TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('progress', 'result', 'error')),
  payload_json TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (job_id, sequence),
  UNIQUE (job_id, idempotency_key)
) STRICT;
