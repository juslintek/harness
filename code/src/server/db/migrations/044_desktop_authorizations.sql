CREATE TABLE desktop_authorizations (
  id TEXT PRIMARY KEY,
  origin TEXT NOT NULL,
  purpose TEXT NOT NULL CHECK (purpose IN ('login', 'step_up')),
  callback_uri TEXT NOT NULL,
  state TEXT NOT NULL,
  code_challenge TEXT NOT NULL,
  target_session_id TEXT REFERENCES sessions(id) ON DELETE CASCADE,
  browser_session_id TEXT REFERENCES sessions(id) ON DELETE CASCADE,
  challenge_id TEXT UNIQUE,
  code_hash TEXT UNIQUE,
  verified_at INTEGER,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('pending', 'approved')),
  CHECK (length(id) = 43 AND id NOT GLOB '*[^A-Za-z0-9_-]*' AND substr(id, -1) GLOB '[AEIMQUYcgkosw048]'),
  CHECK (length(state) = 43 AND state NOT GLOB '*[^A-Za-z0-9_-]*' AND substr(state, -1) GLOB '[AEIMQUYcgkosw048]'),
  CHECK (length(code_challenge) = 43 AND code_challenge NOT GLOB '*[^A-Za-z0-9_-]*' AND substr(code_challenge, -1) GLOB '[AEIMQUYcgkosw048]'),
  CHECK (code_hash IS NULL OR (length(code_hash) = 64 AND code_hash NOT GLOB '*[^0-9a-f]*')),
  CHECK (created_at < expires_at),
  CHECK (verified_at IS NULL OR verified_at >= created_at),
  CHECK ((purpose = 'login' AND target_session_id IS NULL) OR
         (purpose = 'step_up' AND target_session_id IS NOT NULL)),
  CHECK (purpose = 'step_up' OR verified_at IS NULL),
  CHECK ((status = 'approved') = (code_hash IS NOT NULL)),
  CHECK ((purpose = 'step_up' AND status = 'approved') = (verified_at IS NOT NULL)),
  CHECK (status = 'pending' OR browser_session_id IS NOT NULL),
  CHECK (purpose != 'step_up' OR status != 'approved' OR challenge_id IS NOT NULL),
  CHECK (purpose != 'step_up' OR status != 'approved' OR browser_session_id != target_session_id)
) STRICT;

CREATE INDEX desktop_authorizations_expires_at ON desktop_authorizations (expires_at);
