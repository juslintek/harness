import type { Database } from "bun:sqlite";
import type { Cell, Row } from "./schema";

interface ReadMark {
  member_id: string;
  last_read_at: number;
}

export function prepareChannelCopy(
  db: Database,
  row: Row,
  peerId: string,
): (() => void) | undefined {
  const prior = db
    .query<{ id: string }, [Cell, Cell, Cell, string]>(
      `SELECT c.id FROM channels c JOIN projects p ON p.id = c.project_id
       WHERE c.kind = 'project' AND c.project_id = ? AND c.id <> ? AND c.org_id = ?
         AND p.org_id = c.org_id AND p.home_instance = ?
         AND (c.origin_instance IS NULL OR c.origin_instance = (SELECT id FROM instance LIMIT 1))
         AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.channel_id = c.id)`,
    )
    .get(row.project_id ?? null, row.id ?? null, row.org_id ?? null, peerId);
  if (!prior) return undefined;
  const marks = db
    .query<ReadMark, [string]>(
      "SELECT member_id, last_read_at FROM channel_members WHERE channel_id = ?",
    )
    .all(prior.id);
  db.run("DELETE FROM channels WHERE id = ?", [prior.id]);
  return () => {
    for (const mark of marks) {
      db.run("INSERT INTO channel_members (channel_id, member_id, last_read_at) VALUES (?, ?, ?)", [
        row.id ?? null,
        mark.member_id,
        mark.last_read_at,
      ]);
    }
  };
}
