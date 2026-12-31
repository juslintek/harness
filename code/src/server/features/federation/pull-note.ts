import type { Database } from "bun:sqlite";
import { ensureInstance } from "../../db/db";
import { applyChange } from "./apply";
import { noteBodies } from "./bodies";
import { loadHlcState, saveHlcState } from "./capture";
import { BodyTooLarge, readJsonCapped, signedFetch } from "./client";
import { type FeedChange, type FeedPage, feedPage, MAX_PAGE_BYTES, PAGE_LIMIT } from "./feed";
import { hlcReceive, parseHlc } from "./hlc";
import { permitInbound } from "./inbound";
import { getPeer, type PeerRow } from "./peers-repo";
import { toChange } from "./pull-chat-scan";
import { sha256Hex } from "./sign";

interface NoteRevision {
  disk: string;
  orgId: string;
  projectId: string;
  noteId: string;
  hash: string;
  baseHash: string;
  currentHash: () => string | null;
}

function importNoteRevision(
  db: Database,
  home: string,
  peer: PeerRow,
  revision: NoteRevision,
  entry: FeedChange,
): void {
  const row = entry.data;
  if (
    entry.op !== "put" ||
    entry.origin !== peer.id ||
    row?.disk !== revision.disk ||
    row.org_id !== revision.orgId ||
    row.hash !== revision.hash ||
    typeof row.body !== "string" ||
    sha256Hex(row.body) !== revision.hash
  )
    return;
  db.transaction(() => {
    if (!samePeer(db, peer) || revision.currentHash() !== revision.baseHash) return;
    const change = toChange(entry);
    if (parseHlc(change.hlc).instanceId !== peer.id) return;
    const clock = loadHlcState(db, ensureInstance(db));
    hlcReceive(clock, change.hlc, Date.now());
    if (permitInbound(db, peer.id, [change]).allowed.length === 0) return;
    if (applyChange(db, change, noteBodies(db, home)) === "applied") saveHlcState(db, clock);
  }).immediate();
}

function samePeer(db: Database, peer: PeerRow): boolean {
  const current = getPeer(db, peer.id);
  return (
    current?.revokedAt === null && current.url === peer.url && current.publicKey === peer.publicKey
  );
}

function findEntry(
  page: FeedPage,
  since: number,
  limit: number,
  revision: NoteRevision,
): FeedChange | null | undefined {
  if (page.changes.length > limit) return null;
  let high = since;
  let candidate: FeedChange | undefined;
  for (const entry of page.changes) {
    if (entry.seq <= high) return null;
    high = entry.seq;
    if (
      entry.table === "notes" &&
      entry.rowId === revision.noteId &&
      entry.projectId === revision.projectId
    )
      candidate = entry;
  }
  return page.next === high ? candidate : null;
}

async function readPage(response: Response, limit: number): Promise<FeedPage | null> {
  try {
    return feedPage.parse(await readJsonCapped(response, MAX_PAGE_BYTES));
  } catch (error) {
    if (!(error instanceof BodyTooLarge) || limit === 1) throw error;
    return null;
  }
}

export async function pullNoteRevision(
  db: Database,
  home: string,
  peer: PeerRow,
  since: number,
  revision: NoteRevision,
): Promise<void> {
  const deadline = performance.now() + 5_000;
  let limit = PAGE_LIMIT;
  for (let attempt = 0; attempt < 12; attempt++) {
    const timeoutMs = Math.floor(deadline - performance.now());
    if (timeoutMs < 1 || !samePeer(db, peer) || revision.currentHash() !== revision.baseHash)
      return;
    const response = await signedFetch(
      db,
      home,
      peer,
      `/federation/changes?since=${since}&limit=${limit}`,
      { timeoutMs },
    );
    if (!response.ok) return;
    const page = await readPage(response, limit);
    if (page === null) {
      limit >>= 1;
      continue;
    }
    const candidate = findEntry(page, since, limit, revision);
    if (candidate) {
      importNoteRevision(db, home, peer, revision, candidate);
      return;
    }
    if (candidate === null || page.changes.length < limit) return;
    since = page.next;
    limit = Math.min(PAGE_LIMIT, limit * 2);
  }
}
