import type { Database } from "bun:sqlite";
import { ensureInstance } from "../../db/db";
import { DomainError } from "../../route-kit";
import { applyBatch, applyChange, type BatchResult, type Change, wins } from "./apply";
import { loadHlcState, saveHlcState } from "./capture";
import { collectChatChanges } from "./chat-changes";
import {
  type ChatHints,
  ChatInboxFull,
  type ChatScanRestrictions,
  chatPrerequisites,
  chatScanRestrictions,
  replayChat,
} from "./chat-inbox";
import { BodyTooLarge, readJsonCapped, signedFetch } from "./client";
import { type FeedChange, type FeedPage, feedPage, MAX_PAGE_BYTES, PAGE_LIMIT } from "./feed";
import { type HlcState, hlcReceive } from "./hlc";
import { permitInbound } from "./inbound";
import { getPeer, type PeerRow } from "./peers-repo";

export const MAX_CHAT_SCAN_PAGES = 8;

export const cursorKey = (peerId: string): string => `cursor:${peerId}`;
export const scanKey = (peerId: string): string => `${cursorKey(peerId)}:chat-lookahead`;

interface ScanState {
  primary: string;
  since: number;
  hints: ChatHints;
  lookaheadRestrictions: ChatScanRestrictions;
}

function readState(db: Database, key: string): string | undefined {
  return db.query<{ value: string }, [string]>("SELECT value FROM fed_state WHERE key = ?").get(key)
    ?.value;
}

export function readCursor(db: Database, key: string): number {
  return Number(readState(db, key) ?? 0);
}

export function writeCursor(db: Database, key: string, value: number): void {
  db.run("INSERT OR REPLACE INTO fed_state (key, value) VALUES (?, ?)", [key, String(value)]);
}

export function stillPulling(db: Database, peer: PeerRow, cursor: number): boolean {
  const current = getPeer(db, peer.id);
  return (
    current?.revokedAt === null &&
    current.url === peer.url &&
    current.publicKey === peer.publicKey &&
    readCursor(db, cursorKey(peer.id)) === cursor
  );
}

export function toChange(c: FeedChange): Change {
  return {
    project_id: c.projectId,
    table_name: c.table,
    row_id: c.rowId,
    op: c.op,
    hlc: c.hlc,
    origin_instance: c.origin,
    data: c.data === null ? null : JSON.stringify(c.data),
  };
}

export async function fetchPage(
  db: Database,
  home: string,
  peer: PeerRow,
  since: number,
  limit: number,
): Promise<{ page: FeedPage; limit: number }> {
  for (;;) {
    const res = await signedFetch(
      db,
      home,
      peer,
      `/federation/changes?since=${since}&limit=${limit}`,
    );
    if (!res.ok) throw new DomainError(`peer answered ${res.status}`);
    try {
      const page = feedPage.safeParse(await readJsonCapped(res, MAX_PAGE_BYTES));
      if (!page.success) throw new DomainError("peer sent an unreadable page");
      return { page: page.data, limit };
    } catch (e) {
      if (!(e instanceof BodyTooLarge) || limit === 1) throw e;
      limit >>= 1;
    }
  }
}

function primaryRevocations(db: Database, peerId: string, changes: readonly Change[]): Set<Change> {
  const grant = db.query<
    { project_id: string; hlc: string | null; origin_instance: string | null },
    [string]
  >("SELECT project_id, hlc, origin_instance FROM grants WHERE id = ?");
  const tombstone = db.query(
    "SELECT 1 FROM fed_tombstones WHERE table_name = 'grants' AND row_id = ? AND hlc = ? AND origin_instance = ?",
  );
  const deletes = changes.filter((change) => {
    if (change.table_name !== "grants" || change.op !== "del" || change.data !== null) return false;
    const stored = grant.get(change.row_id);
    return stored
      ? stored.project_id === change.project_id &&
          stored.origin_instance === peerId &&
          wins(change, stored)
      : tombstone.get(change.row_id, change.hlc, peerId) !== null;
  });
  return new Set(permitInbound(db, peerId, deletes).allowed);
}

function fromPeer(change: Change, peerId: string, clock: HlcState, now: number): boolean {
  if (change.origin_instance !== peerId) return false;
  try {
    hlcReceive({ ...clock }, change.hlc, now);
    return true;
  } catch {
    return false;
  }
}

function applyRevocations(
  db: Database,
  revocations: Set<Change>,
  excluded: ReadonlySet<string>,
  clock: HlcState,
  now: number,
): number {
  let applied = 0;
  for (const change of revocations) {
    if (excluded.has(change.project_id)) continue;
    const outcome = applyChange(db, change);
    if (outcome === "rejected") throw new ChatInboxFull();
    if (outcome === "applied") {
      hlcReceive(clock, change.hlc, now);
      applied += 1;
    }
  }
  return applied;
}

function applyChatScan(
  db: Database,
  peer: PeerRow,
  cursor: number,
  saved: string | undefined,
  next: number,
  page: FeedPage,
  blocked: { primary: string; changes: Change[] },
  now: number,
): { result: BatchResult; checkpoint: string | undefined } | null {
  const chat = collectChatChanges(db);
  const stats = db
    .transaction(() => {
      const key = scanKey(peer.id);
      if (!stillPulling(db, peer, cursor) || readState(db, key) !== saved) return null;
      const clock = loadHlcState(db, ensureInstance(db));
      const fresh = (change: Change) => fromPeer(change, peer.id, clock, now);
      const current = scanState(saved, blocked.primary);
      const changes = page.changes.map(toChange).filter(fresh);
      const ordinary = blocked.changes.filter(fresh);
      const revocations = primaryRevocations(db, peer.id, ordinary);
      const lookaheadRestrictions = chatScanRestrictions(changes, current.lookaheadRestrictions);
      const restrictions = chatScanRestrictions(
        ordinary.filter((change) => !revocations.has(change)),
        lookaheadRestrictions,
      );
      const { candidates, hints } = chatPrerequisites(
        db,
        peer.id,
        changes,
        ordinary,
        current.hints,
        restrictions,
      );
      const { allowed } = permitInbound(db, peer.id, candidates);
      const writes = applyBatch(db, allowed, undefined, (db, change) => {
        const outcome = chat.apply(db, change);
        if (outcome === "applied") hlcReceive(clock, change.hlc, now);
        return outcome;
      });
      const result = { applied: writes.applied, stale: 0, rejected: 0 };
      if (result.applied > 0 && restrictions !== "all") {
        const excluded = new Set(restrictions);
        result.applied += applyRevocations(db, revocations, excluded, clock, now);
        replayChat(db, peer.id, [], result, chat.apply, excluded);
        saveHlcState(db, clock);
      }
      const state = { ...current, since: next, hints, lookaheadRestrictions };
      const checkpoint = saveScanState(db, key, result.applied > 0 || next === 0 ? null : state);
      return { result, checkpoint };
    })
    .immediate();
  if (stats) chat.publish();
  return stats;
}

function saveScanState(db: Database, key: string, state: ScanState | null): string | undefined {
  if (!state) {
    db.run("DELETE FROM fed_state WHERE key = ?", [key]);
    return undefined;
  }
  const checkpoint = JSON.stringify(state);
  db.run("INSERT OR REPLACE INTO fed_state (key, value) VALUES (?, ?)", [key, checkpoint]);
  return checkpoint;
}

function scanState(saved: string | undefined, primary: string): ScanState {
  const parsed = JSON.parse(saved ?? "null") as ScanState | null;
  return parsed?.primary === primary
    ? parsed
    : { primary, since: 0, hints: [], lookaheadRestrictions: [] };
}

function scanHigh(page: FeedPage, since: number, limit: number): number {
  if (page.changes.length > limit) throw new DomainError("peer sent too many changes");
  let high = since;
  for (const change of page.changes) {
    if (change.seq <= high) throw new DomainError("peer sent an unordered lookahead page");
    high = change.seq;
  }
  return high;
}

export async function scanForChat(
  db: Database,
  home: string,
  peer: PeerRow,
  cursor: number,
  ordinary: { page: FeedPage; limit: number },
  budget: { pages: number },
  now: () => number,
): Promise<BatchResult | null> {
  const { page, limit } = ordinary;
  const next = scanHigh(page, cursor, limit);
  if (page.changes.length < limit) throw new ChatInboxFull();
  const primary = Bun.CryptoHasher.hash(
    "sha256",
    page.changes.map(({ seq }) => seq).join(","),
    "hex",
  );
  const blocked = { primary, changes: page.changes.map(toChange) };
  let saved = readState(db, scanKey(peer.id));
  let since = Math.max(next, scanState(saved, primary).since);
  let scanLimit = PAGE_LIMIT;
  while (budget.pages > 0) {
    budget.pages -= 1;
    const scan = await fetchPage(db, home, peer, since, scanLimit);
    const high = scanHigh(scan.page, since, scan.limit);
    const hasMore = scan.page.changes.length === scan.limit;
    const scanned = applyChatScan(
      db,
      peer,
      cursor,
      saved,
      hasMore ? high : 0,
      scan.page,
      blocked,
      now(),
    );
    if (!scanned || scanned.result.applied > 0) return scanned?.result ?? null;
    if (!hasMore) throw new ChatInboxFull();
    since = high;
    saved = scanned.checkpoint;
    scanLimit = Math.min(PAGE_LIMIT, scan.limit * 2);
  }
  return null;
}
