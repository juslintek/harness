CREATE TABLE pending_note_creates (
  disk TEXT NOT NULL PRIMARY KEY,
  note_id TEXT NOT NULL UNIQUE,
  audit_id TEXT NOT NULL UNIQUE,
  staged_id TEXT NOT NULL UNIQUE CHECK (length(staged_id) = 32 AND staged_id NOT GLOB '*[^0-9a-f]*'),
  expected_hash TEXT NOT NULL CHECK (length(expected_hash) = 64 AND expected_hash NOT GLOB '*[^0-9a-f]*'),
  expected_size INTEGER NOT NULL CHECK (expected_size >= 0),
  payload TEXT NOT NULL,
  payload_hash TEXT NOT NULL CHECK (length(payload_hash) = 64 AND payload_hash NOT GLOB '*[^0-9a-f]*')
) STRICT;
