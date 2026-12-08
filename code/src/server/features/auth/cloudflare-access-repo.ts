import type { Database } from "bun:sqlite";

export interface CloudflareAccessConfig {
  enabled: boolean;
  name: string;
  teamDomain: string;
  aud: string;
  updatedAt: number;
}

interface Row {
  enabled: number;
  name: string;
  team_domain: string;
  aud: string;
  updated_at: number;
}

const toConfig = (row: Row): CloudflareAccessConfig => ({
  enabled: row.enabled === 1,
  name: row.name,
  teamDomain: row.team_domain,
  aud: row.aud,
  updatedAt: row.updated_at,
});

export function getCloudflareConfig(db: Database): CloudflareAccessConfig | null {
  const row = db
    .query<Row, []>(
      "SELECT enabled, name, team_domain, aud, updated_at FROM cloudflare_access_config WHERE id = 1",
    )
    .get();
  return row ? toConfig(row) : null;
}

export function isCloudflareAccessEnabled(db: Database): boolean {
  const cfg = getCloudflareConfig(db);
  return cfg?.enabled === true;
}

export function upsertCloudflareConfig(
  db: Database,
  input: { enabled: boolean; name: string; teamDomain: string; aud: string },
  now: number = Date.now(),
): CloudflareAccessConfig {
  db.query(
    `INSERT INTO cloudflare_access_config (id, enabled, name, team_domain, aud, updated_at)
     VALUES (1, ?, ?, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET
       enabled = excluded.enabled,
       name = excluded.name,
       team_domain = excluded.team_domain,
       aud = excluded.aud,
       updated_at = excluded.updated_at`,
  ).run(input.enabled ? 1 : 0, input.name, input.teamDomain, input.aud, now);
  return getCloudflareConfig(db) as CloudflareAccessConfig;
}

export function deleteCloudflareConfig(db: Database): boolean {
  return db.query("DELETE FROM cloudflare_access_config WHERE id = 1").run().changes > 0;
}
