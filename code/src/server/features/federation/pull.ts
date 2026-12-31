import type { Database } from "bun:sqlite";
import { ensureInstance } from "../../db/db";
import { adoptRemoteOrgs } from "../orgs/api";
import { applyBatch, type applyChange, type Change, hasReservedNoteChange } from "./apply";
import { flushPending, noteBodies } from "./bodies";
import { loadHlcState, saveHlcState } from "./capture";
import { collectChatChanges } from "./chat-changes";
import { awaitsInboundChat, ChatInboxFull, isChatPut, replayChat } from "./chat-inbox";
import { type FeedPage, PAGE_LIMIT } from "./feed";
import { hlcReceive } from "./hlc";
import { permitInbound } from "./inbound";
import { listPeers, type PeerRow } from "./peers-repo";
import {
  cursorKey,
  fetchPage,
  MAX_CHAT_SCAN_PAGES,
  readCursor,
  scanForChat,
  scanKey,
  stillPulling,
  toChange,
  writeCursor,
} from "./pull-chat-scan";
import type { NoteBodies } from "./schema";

const DEFAULT_INTERVAL_MS = 5_000;
const MAX_BACKOFF_MS = 60_000;

export interface PullDeps {
  bodies?: NoteBodies;
  now?: () => number;
}

export interface PullStats {
  applied: number;
  stale: number;
  // Refused by the permission filter, the clock check or the apply rules.
  rejected: number;
}

// The cursor is the highest seq actually received, never the `next` the peer claims: a peer that
// lies could otherwise skip rows or steer which part of its feed we ask for.
const received = (page: FeedPage, cursor: number): number =>
  page.changes.reduce((high, c) => Math.max(high, c.seq), cursor);

function applyNotes(db: Database, allowed: readonly Change[], bodies: NoteBodies): PullStats {
  return applyBatch(
    db,
    allowed.filter((change) => change.table_name === "notes"),
    bodies,
  );
}

// The cursor moves in the same transaction as the rows, so a failed apply leaves it where it was
// and the page is fetched again. Local edits are flushed first: their hlc must exist before a
// remote row can compete with them, otherwise the remote value would overwrite a newer local one.
function applyPage(
  db: Database,
  home: string,
  peer: PeerRow,
  page: FeedPage,
  cursor: number,
  deps: PullDeps,
  applyChat: typeof applyChange,
): PullStats | null {
  const apply = db.transaction(() => {
    if (!stillPulling(db, peer, cursor)) return null;
    const peerId = peer.id;
    const now = (deps.now ?? Date.now)();
    flushPending(db, home, now);
    const instanceId = ensureInstance(db);
    const clock = loadHlcState(db, instanceId);
    let skewed = 0;
    const heard = page.changes
      .map((c) => ({ seq: c.seq, change: toChange(c) }))
      .filter(({ change }) => {
        try {
          hlcReceive(clock, change.hlc, now);
          return true;
        } catch {
          skewed += 1;
          return false;
        }
      });
    const { allowed, dropped } = permitInbound(
      db,
      peerId,
      heard.map(({ change }) => change),
    );
    if (hasReservedNoteChange(db, allowed)) return null;
    const permitted = new Set(allowed);
    const retry = new Set<Change>();
    for (const { seq, change } of heard) {
      if (seq > cursor && !permitted.has(change) && awaitsInboundChat(db, peerId, change)) {
        retry.add(change);
      }
    }
    const result = applyBatch(
      db,
      allowed.filter((change) => change.table_name !== "notes"),
      undefined,
      (db, change) => {
        const outcome = applyChat(db, change);
        if (outcome === "rejected" && isChatPut(change)) retry.add(change);
        return outcome;
      },
    );
    const incoming = heard.filter(({ seq, change }) => seq > cursor && retry.has(change));
    result.rejected += dropped + skewed - incoming.length;
    replayChat(db, peerId, incoming, result, applyChat);
    const noteResult = applyNotes(db, allowed, deps.bodies ?? noteBodies(db, home));
    result.applied += noteResult.applied;
    result.stale += noteResult.stale;
    result.rejected += noteResult.rejected;
    saveHlcState(db, clock);
    adoptRemoteOrgs(db, instanceId);
    writeCursor(db, cursorKey(peerId), received(page, cursor));
    db.run("DELETE FROM fed_state WHERE key = ?", [scanKey(peerId)]);
    return result;
  });
  return apply.immediate();
}

function addStats(total: PullStats, stats: PullStats): void {
  total.applied += stats.applied;
  total.stale += stats.stale;
  total.rejected += stats.rejected;
}

function moreFeedRows(page: FeedPage, limit: number, cursor: number, next: number): boolean {
  return page.changes.length >= limit && next > cursor;
}

// Catch-up runs until the feed ends or the chat lookahead budget is spent. For big note bodies, a
// page over the byte cap is asked again from the same cursor for half as many rows.
// Every page that fits doubles the size again up to PAGE_LIMIT, so a few big rows do not leave the
// rest of the catch-up at a row or two per signed request. A single row over the cap cannot be
// split, so that pull fails with BodyTooLarge instead.
export async function pullPeer(
  db: Database,
  home: string,
  peer: PeerRow,
  deps: PullDeps = {},
): Promise<PullStats> {
  const total: PullStats = { applied: 0, stale: 0, rejected: 0 };
  let cursor = readCursor(db, cursorKey(peer.id));
  let limit = PAGE_LIMIT;
  const budget = { pages: MAX_CHAT_SCAN_PAGES };
  for (;;) {
    const ordinary = await fetchPage(db, home, peer, cursor, limit);
    const page = ordinary.page;
    limit = ordinary.limit;
    const chat = collectChatChanges(db);
    let stats: PullStats | null;
    try {
      stats = applyPage(db, home, peer, page, cursor, deps, chat.apply);
    } catch (e) {
      if (!(e instanceof ChatInboxFull)) throw e;
      const scanned = await scanForChat(
        db,
        home,
        peer,
        cursor,
        ordinary,
        budget,
        deps.now ?? Date.now,
      );
      if (!scanned) break;
      addStats(total, scanned);
      continue;
    }
    if (!stats) break;
    chat.publish();
    addStats(total, stats);
    const next = received(page, cursor);
    // Judged against the size this page was asked for, so it comes before the limit grows.
    if (!moreFeedRows(page, limit, cursor, next)) break;
    cursor = next;
    limit = Math.min(PAGE_LIMIT, limit * 2);
  }
  if (total.rejected > 0) {
    console.warn(`federation: dropped ${total.rejected} changes from peer ${peer.id}`);
  }
  return total;
}

// Returns how many peers failed, so the loop can back off. One bad peer does not stop the others.
async function pullAll(db: Database, home: string, deps: PullDeps = {}): Promise<number> {
  // Edits get their clock stamp when flushed, so flushing on every round keeps "last writer"
  // close to the time of the edit instead of the time a peer happened to ask.
  flushPending(db, home, (deps.now ?? Date.now)());
  let failures = 0;
  for (const peer of listPeers(db)) {
    if (peer.revokedAt !== null) continue;
    try {
      await pullPeer(db, home, peer, deps);
    } catch (e) {
      failures += 1;
      console.warn(`federation: pull from peer ${peer.id} failed: ${(e as Error).message}`);
    }
  }
  return failures;
}

export function startPull(
  db: Database,
  home: string,
  opts: { intervalMs?: number } = {},
): () => Promise<void> {
  const interval = opts.intervalMs ?? DEFAULT_INTERVAL_MS;
  let stopped = false;
  let failedRounds = 0;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let running: Promise<void> = Promise.resolve();
  const round = (): void => {
    running = pullAll(db, home)
      .then((failed) => {
        failedRounds = failed > 0 ? failedRounds + 1 : 0;
      })
      .catch(() => {
        failedRounds += 1;
      })
      .finally(() => {
        if (stopped) return;
        timer = setTimeout(round, Math.min(MAX_BACKOFF_MS, interval * 2 ** failedRounds));
      });
  };
  timer = setTimeout(round, interval);
  return async () => {
    stopped = true;
    clearTimeout(timer);
    await running;
  };
}
