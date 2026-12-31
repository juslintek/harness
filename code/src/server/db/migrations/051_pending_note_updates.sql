CREATE TABLE pending_note_updates (
  disk TEXT NOT NULL PRIMARY KEY,
  note_id TEXT NOT NULL UNIQUE,
  staged_id TEXT NOT NULL UNIQUE CHECK (length(staged_id) = 32 AND staged_id NOT GLOB '*[^0-9a-f]*'),
  before_size INTEGER NOT NULL CHECK (before_size >= 0),
  payload TEXT NOT NULL,
  payload_hash TEXT NOT NULL CHECK (length(payload_hash) = 64 AND payload_hash NOT GLOB '*[^0-9a-f]*'),
  committed INTEGER NOT NULL DEFAULT 0 CHECK (committed IN (0, 1))
) STRICT;
