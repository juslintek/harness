import type { Database } from "bun:sqlite";

export function hasReservedDisk(db: Database | undefined, disk: string): boolean {
  return db !== undefined && pendingWrite(db, disk) !== null;
}

type PendingOperation = "creation" | "edit" | "deletion";

export function pendingWrite(db: Database, disk: string): PendingOperation | null {
  return (
    db
      .query<{ kind: PendingOperation }, [string]>(
        `SELECT 'creation' AS kind FROM pending_note_creates WHERE disk = ?1
         UNION ALL SELECT CASE WHEN json_valid(payload) THEN
           CASE WHEN json_type(payload, '$.delete') = 'object' THEN 'deletion' ELSE 'edit' END
           ELSE 'edit' END FROM pending_note_updates WHERE disk = ?1 LIMIT 1`,
      )
      .get(disk)?.kind ?? null
  );
}

export function hasReservedNote(db: Database, disk: string | null, noteId: string): boolean {
  return (
    db
      .query(
        `SELECT 1 FROM pending_note_creates WHERE disk = ?1 OR note_id = ?2
         UNION ALL SELECT 1 FROM pending_note_updates WHERE disk = ?1 OR note_id = ?2 LIMIT 1`,
      )
      .get(disk, noteId) !== null
  );
}

export function hasPendingPromotion(db: Database, lessonId: string): boolean {
  return (
    db
      .query(
        `SELECT 1 FROM pending_note_creates
         WHERE CASE WHEN json_valid(payload) THEN json_extract(payload, '$.promotion.lesson_id') END = ?
         LIMIT 1`,
      )
      .get(lessonId) !== null
  );
}
