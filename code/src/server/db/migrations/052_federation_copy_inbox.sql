CREATE TABLE fed_pending_copy (
  peer_id TEXT NOT NULL REFERENCES peers(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL,
  project_id TEXT NOT NULL,
  table_name TEXT NOT NULL,
  row_id TEXT NOT NULL,
  op TEXT NOT NULL CHECK (op IN ('put', 'del')),
  hlc TEXT NOT NULL,
  data TEXT,
  PRIMARY KEY (peer_id, seq)
) STRICT;

CREATE TABLE fed_copy_tombstones (
  peer_id TEXT NOT NULL REFERENCES peers(id) ON DELETE CASCADE,
  project_id TEXT NOT NULL,
  table_name TEXT NOT NULL,
  row_id TEXT NOT NULL,
  hlc TEXT NOT NULL,
  PRIMARY KEY (peer_id, project_id, table_name, row_id)
) STRICT;
