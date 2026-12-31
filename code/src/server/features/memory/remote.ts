import type { Database } from "bun:sqlite";
import type { NoteType, NoteView } from "../../../shared/memory";
import { redact } from "../logs/api";
import { hashText, type NoteMeta, parseNote } from "./frontmatter";
import { getIndexed, type IndexedNote } from "./index-repo";
import { diskToLocated } from "./paths";
import { updateNote } from "./store";
import {
  locate,
  MemoryError,
  needWrite,
  toView,
  type WriteCtx,
  type WriteResult,
} from "./store-kit";
import { readNoteFile } from "./vault";

export interface RemoteNoteEdit {
  projectId: string;
  noteId: string;
  memberId: string;
  baseHash: string;
  text: string;
  meta: {
    type?: NoteType | undefined;
    tags?: string[] | undefined;
    confidence?: number | undefined;
  };
}

// Set by the federation slice at startup, so memory never imports it. Null means the project is
// not a remote copy and the local write runs; a refusal comes back as a MemoryError.
interface Replica {
  disk: string;
  orgId: string;
  peerId: string;
  currentHash: () => string | null;
}

type NoteWriteAttempt = Omit<RemoteNoteEdit, "memberId"> & {
  memberId: string | null;
  replica?: Replica;
};
export type RemoteNoteWriter = (db: Database, edit: NoteWriteAttempt) => Promise<string | null>;

let writer: RemoteNoteWriter | null = null;

export function setRemoteNoteWriter(fn: RemoteNoteWriter | null): void {
  writer = fn;
}

// A note of a project whose home is another instance is written there, with the same hash check;
// the new text comes back through replication.
export async function saveNote(
  db: Database,
  home: string,
  ctx: WriteCtx,
  id: string,
  baseHash: string,
  body: string,
  meta: Partial<NoteMeta> = {},
): Promise<WriteResult> {
  const { loc } = locate(db, ctx.viewer, id);
  if (writer !== null && loc.scope === "project" && loc.projectId !== null) {
    needWrite(ctx.viewer, loc);
    const edit: NoteWriteAttempt = {
      projectId: loc.projectId,
      noteId: id,
      memberId: ctx.viewer.memberId,
      baseHash,
      text: body,
      meta: {
        ...(meta.type !== undefined && { type: meta.type }),
        ...(meta.tags !== undefined && { tags: meta.tags }),
        ...(meta.confidence !== undefined && { confidence: meta.confidence }),
      },
    };
    const confirmed = await writer(db, edit);
    if (confirmed !== null) {
      const note = locate(db, ctx.viewer, id).note;
      const text = replicaText(home, note);
      if (text === null || note.hash !== confirmed) throw replicaPending();
      return { note: toView(note, bodyOf(text), ctx.viewer), redacted: false };
    }
  }
  return updateNote(db, home, ctx, id, baseHash, body, meta);
}

interface CopyMember {
  id: string;
  orgId: string;
  userId: string;
  canWrite: boolean;
}

interface CopiedNote {
  note: IndexedNote;
  orgId: string;
  projectId: string;
  peerId: string;
  canWrite: boolean;
}

function copyOf(db: Database, member: CopyMember, id: string): CopiedNote | null {
  const row = db
    .query<
      { orgId: string; projectId: string; peerId: string; permission: string },
      [string, string, string, string]
    >(`SELECT p.org_id AS orgId, p.id AS projectId, peer.id AS peerId, g.permission
     FROM notes n JOIN projects p ON p.id = n.project_id AND p.org_id = n.org_id
     JOIN peers peer ON peer.id = p.home_instance AND peer.revoked_at IS NULL
     JOIN grants g ON g.project_id = p.id AND g.origin_instance = peer.id
     JOIN orgs o ON o.id = g.org_id AND o.origin_instance = peer.id
     JOIN instance i ON i.id = o.home_instance AND i.id <> peer.id
     JOIN members m ON m.id = ? AND m.org_id = o.id AND m.kind = 'human'
     WHERE o.id = ? AND n.id = ? AND m.user_id = ? AND n.scope = 'project' AND n.member_id IS NULL
       AND NULLIF(m.user_id, '') NOT GLOB 'remote:*'
       AND (m.origin_instance IS NULL OR m.origin_instance = i.id)
       AND p.origin_instance = peer.id AND n.origin_instance = peer.id
       AND g.permission IN ('read', 'write')
       AND NOT EXISTS (SELECT 1 FROM fed_copy_tombstones t WHERE t.peer_id = peer.id
         AND t.project_id = p.id AND t.table_name = 'notes' AND t.row_id = n.id
         AND t.hlc >= COALESCE(n.hlc, ''))`)
    .get(member.id, member.orgId, id, member.userId);
  if (!row) return null;
  const note = getIndexed(db, id);
  const loc = note && diskToLocated(note.disk);
  if (
    !note ||
    loc?.scope !== "project" ||
    loc.orgId !== row.orgId ||
    loc.projectId !== row.projectId
  )
    return null;
  return {
    note,
    orgId: row.orgId,
    projectId: row.projectId,
    peerId: row.peerId,
    canWrite: member.canWrite && row.permission === "write",
  };
}

function replicaText(home: string, note: IndexedNote): string | null {
  const text = readNoteFile(home, note.disk);
  return text !== null && hashText(text) === note.hash ? text : null;
}

function bodyOf(text: string): string {
  return parseNote(redact(text)).body;
}

function replicaPending(): MemoryError {
  return new MemoryError("replica_pending", "home saved the note, but this copy has not refreshed");
}

export function readCopiedNote(
  db: Database,
  home: string,
  viewer: WriteCtx["viewer"],
  member: CopyMember,
  id: string,
): NoteView | null {
  const copy = copyOf(db, member, id);
  if (copy === null) return null;
  const text = readNoteFile(home, copy.note.disk);
  if (text === null) throw new MemoryError("not_found", "note file is missing");
  if (hashText(text) !== copy.note.hash) {
    throw new MemoryError("conflict", "note changed since it was indexed");
  }
  return { ...toView(copy.note, bodyOf(text), viewer), canWrite: copy.canWrite };
}

export async function saveCopiedNote(
  db: Database,
  home: string,
  ctx: WriteCtx,
  member: CopyMember,
  id: string,
  baseHash: string,
  text: string,
  meta: RemoteNoteEdit["meta"],
): Promise<WriteResult | null> {
  const copy = copyOf(db, member, id);
  if (copy === null) return null;
  if (!copy.canWrite) throw new MemoryError("forbidden", "not allowed to write this note");
  if (writer === null)
    throw new MemoryError("invalid", "home instance is unavailable, note not saved");
  const currentCopy = (): CopiedNote | null => {
    const viewer = ctx.refreshViewer?.();
    if (viewer === null) return null;
    const current = copyOf(db, member, id);
    if (current?.peerId !== copy.peerId || current.note.disk !== copy.note.disk) return null;
    return { ...current, canWrite: current.canWrite && (viewer?.canWrite ?? true) };
  };
  const confirmed = await writer(db, {
    projectId: copy.projectId,
    noteId: id,
    memberId: member.id,
    baseHash,
    text,
    meta,
    replica: {
      disk: copy.note.disk,
      orgId: copy.orgId,
      peerId: copy.peerId,
      currentHash: () => {
        const current = currentCopy();
        return current?.canWrite && replicaText(home, current.note) !== null
          ? current.note.hash
          : null;
      },
    },
  });
  if (confirmed === null)
    throw new MemoryError("invalid", "home instance is unavailable, note not saved");
  const current = currentCopy();
  if (current === null) throw new MemoryError("not_found", "note not found");
  const bytes = replicaText(home, current.note);
  if (bytes === null || confirmed !== current.note.hash) throw replicaPending();
  return {
    note: { ...toView(current.note, bodyOf(bytes), ctx.viewer), canWrite: current.canWrite },
    redacted: false,
  };
}
