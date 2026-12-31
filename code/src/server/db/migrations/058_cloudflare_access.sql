CREATE TABLE IF NOT EXISTS cloudflare_access_config (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  enabled INTEGER NOT NULL DEFAULT 0,
  name TEXT NOT NULL DEFAULT 'Cloudflare Access',
  team_domain TEXT NOT NULL,
  aud TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);
