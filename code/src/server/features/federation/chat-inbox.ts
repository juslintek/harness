import type { Database } from "bun:sqlite";
import { DomainError } from "../../route-kit";
import {
  applyChange,
  type BatchResult,
  type Change,
  localStamp,
  parentStaysPut,
  parseData,
  wins,
} from "./apply";
import { MAX_PAGE_BYTES, PAGE_LIMIT } from "./feed";
import { chatMayWait, permitInbound } from "./inbound";
import { type Row, rowIdFits, specOf, type TableSpec } from "./schema";

const MAX_PENDING_CHAT = 4 * PAGE_LIMIT;
const MAX_CHAT_HINT_BYTES = MAX_PAGE_BYTES / 2;

export class ChatInboxFull extends DomainError {
  constructor() {
    super("peer project chat inbox is full");
  }
}

const chatInboxKey = (peerId: string): string => `pending:chat:${peerId}`;

interface PendingChat {
  seq: number;
  change: Change;
}

function readChatInbox(db: Database, peerId: string): PendingChat[] {
  const row = db
    .query<{ value: string }, [string]>("SELECT value FROM fed_state WHERE key = ?")
    .get(chatInboxKey(peerId));
  return row ? (JSON.parse(row.value) as PendingChat[]) : [];
}

type ChatReference = [project: string, table: string, id: string];
export type ChatHints = [key: string, refs: ChatReference[]][];
export type ChatScanRestrictions = string[] | "all";

const referenceKey = (ref: ChatReference): string => JSON.stringify(ref);

function chatReferences(change: Change): ChatReference[] {
  const spec = specOf(change.table_name);
  if (!spec || !rowIdFits(spec, change.row_id)) return [];
  const row = parseData(spec, change);
  if (!row) return [];
  const refs: ChatReference[] = [[change.project_id, "projects", change.project_id]];
  for (const ref of spec.refs) {
    const id = row[ref.column];
    if (typeof id === "string") refs.push([change.project_id, ref.table, id]);
  }
  return refs;
}

export function chatScanRestrictions(
  changes: readonly Change[],
  previous: ChatScanRestrictions,
): ChatScanRestrictions {
  if (previous === "all") return previous;
  const excluded = new Set(previous);
  for (const change of changes) {
    if (
      change.table_name === "grants" ||
      (change.op === "del" && ["projects", "channels"].includes(change.table_name))
    ) {
      if (change.project_id.length > 128) continue;
      excluded.add(change.project_id);
      if (excluded.size > MAX_PENDING_CHAT) return "all";
    }
    if (change.op === "del" && ["orgs", "members"].includes(change.table_name)) return "all";
  }
  return [...excluded];
}

function scanCandidate(peerId: string, change: Change): boolean {
  if (change.origin_instance !== peerId || change.op !== "put") return false;
  switch (change.table_name) {
    case "orgs":
    case "members":
    case "projects":
    case "channels":
      return true;
    case "messages":
      return (JSON.parse(change.data ?? "{}") as Row).thread_root_id == null;
    default:
      return false;
  }
}

function followedChatReferences(
  db: Database,
  queue: ChatReference[],
  links: Map<string, ChatReference[]>,
): Set<string> {
  const missing = new Set<string>();
  const visited = new Set<string>();
  for (const ref of queue) {
    const key = referenceKey(ref);
    if (visited.has(key)) continue;
    visited.add(key);
    const spec = specOf(ref[1]);
    if (!spec || !rowIdFits(spec, ref[2])) continue;
    if (db.query(`SELECT 1 FROM ${spec.name} WHERE id = ?`).get(ref[2])) continue;
    missing.add(key);
    queue.push(...(links.get(key) ?? []));
  }
  return missing;
}

function keepChatHints(links: Map<string, ChatReference[]>, missing: Set<string>): ChatHints {
  const hints: ChatHints = [];
  let bytes = 2;
  for (const [key, refs] of links) {
    if (!missing.has(key) || !refs.length) continue;
    if (hints.length === MAX_PENDING_CHAT) break;
    const hint: ChatHints[number] = [key, refs];
    bytes += Buffer.byteLength(JSON.stringify(hint)) + 1;
    if (bytes > MAX_CHAT_HINT_BYTES) break;
    hints.push(hint);
  }
  return hints;
}

export function chatPrerequisites(
  db: Database,
  peerId: string,
  page: readonly Change[],
  blocked: readonly Change[],
  remembered: ChatHints,
  restrictions: ChatScanRestrictions,
): { candidates: Change[]; hints: ChatHints } {
  if (restrictions === "all") return { candidates: [], hints: [] };
  const excluded = new Set(restrictions);
  const pending = readChatInbox(db, peerId).map(({ change }) => change);
  const roots = [...pending, ...blocked]
    .filter((change) => !excluded.has(change.project_id) && awaitsInboundChat(db, peerId, change))
    .flatMap(chatReferences);
  const links = new Map(remembered);
  const keyOf = (change: Change): string =>
    referenceKey([change.project_id, change.table_name, change.row_id]);
  const known = [...blocked, ...page].filter((change) => scanCandidate(peerId, change));
  const keys = new Map(known.map((change) => [keyOf(change), change]));
  for (const [key, change] of keys) links.set(key, chatReferences(change));
  const missing = followedChatReferences(db, roots, links);
  const candidates = page.filter(
    (change) => scanCandidate(peerId, change) && missing.has(keyOf(change)),
  );
  return { candidates, hints: keepChatHints(links, missing) };
}

export function replayChat(
  db: Database,
  peerId: string,
  incoming: PendingChat[],
  stats: BatchResult,
  apply: typeof applyChange = applyChange,
  excludedProjects: ReadonlySet<string> = new Set(),
): void {
  const key = chatInboxKey(peerId);
  const items = new Map(readChatInbox(db, peerId).map((item) => [item.seq, item]));
  for (const item of incoming) if (!items.has(item.seq)) items.set(item.seq, item);
  if (!items.size) return;
  const order = (change: Change): number =>
    change.table_name === "channels"
      ? 0
      : JSON.parse(change.data ?? "{}").thread_root_id == null
        ? 1
        : 2;
  const pending: PendingChat[] = [];
  const sorted = [...items.values()].map((item) => ({ item, order: order(item.change) }));
  sorted.sort((a, b) => a.order - b.order || a.item.seq - b.item.seq);
  for (const { item } of sorted) {
    const { change } = item;
    if (excludedProjects.has(change.project_id) || awaitsInboundChat(db, peerId, change)) {
      pending.push(item);
      continue;
    }
    const { allowed } = permitInbound(db, peerId, [change]);
    const accepted = allowed[0];
    const outcome = accepted ? apply(db, accepted) : "rejected";
    stats[outcome] += 1;
  }
  if (!pending.length) {
    db.run("DELETE FROM fed_state WHERE key = ?", [key]);
    return;
  }
  const value = JSON.stringify(pending);
  if (pending.length > MAX_PENDING_CHAT || Buffer.byteLength(value) > MAX_PAGE_BYTES) {
    throw new ChatInboxFull();
  }
  db.run("INSERT OR REPLACE INTO fed_state (key, value) VALUES (?, ?)", [key, value]);
}

function chatReferenceState(
  db: Database,
  spec: TableSpec,
  ref: TableSpec["refs"][number],
  row: Row,
  hlc: string,
): "ready" | "missing" | "invalid" {
  const id = row[ref.column];
  if (id == null) return "ready";
  if (typeof id !== "string" || (ref.table === spec.name && id === row.id)) return "invalid";
  if (db.query(`SELECT 1 FROM ${ref.table} WHERE id = ?`).get(id)) {
    return ref.table === "messages" && !parentStaysPut(db, spec, row) ? "invalid" : "ready";
  }
  const deleted = db
    .query("SELECT 1 FROM fed_tombstones WHERE table_name = ? AND row_id = ? AND hlc >= ?")
    .get(ref.table, id, hlc);
  return deleted ? "invalid" : "missing";
}

export function isChatPut(change: Change): boolean {
  return (
    change.op === "put" && (change.table_name === "channels" || change.table_name === "messages")
  );
}

function chatFits(name: string, row: Row): boolean {
  if (name === "messages") return typeof row.body === "string";
  return (
    typeof row.org_id === "string" &&
    typeof row.name === "string" &&
    Number.isInteger(row.created_at)
  );
}

export function awaitsInboundChat(db: Database, peerId: string, change: Change): boolean {
  if (!isChatPut(change)) return false;
  const spec = specOf(change.table_name);
  if (!spec) return false;
  const row = parseData(spec, change);
  if (!row || !chatFits(spec.name, row) || !chatMayWait(db, peerId, change, row)) return false;
  if (!rowIdFits(spec, change.row_id) || !wins(change, localStamp(db, spec, change.row_id))) {
    return false;
  }
  const refs = spec.refs.map((ref) => chatReferenceState(db, spec, ref, row, change.hlc));
  return refs.includes("missing") && !refs.includes("invalid");
}
