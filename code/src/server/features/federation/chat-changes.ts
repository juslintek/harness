import type { Database } from "bun:sqlite";
import type { WsMessage } from "../../../shared/realtime";
import { applyChange, type Change } from "./apply";

type ChatNudge = Extract<WsMessage, { type: "chat" | "chatChannels" }>;
type Listener = (projects: ReadonlyMap<string, readonly ChatNudge[]>) => void;

const listeners = new WeakMap<Database, Set<Listener>>();

export function onReplicatedChat(db: Database, listener: Listener): () => void {
  const subscribers = listeners.get(db) ?? new Set();
  subscribers.add(listener);
  listeners.set(db, subscribers);
  return () => subscribers.delete(listener);
}

function chatNudge(db: Database, change: Change): ChatNudge | null {
  if (change.table_name === "channels") {
    const channel = db
      .query("SELECT 1 FROM channels WHERE id = ? AND kind = 'project' AND project_id = ?")
      .get(change.row_id, change.project_id);
    return channel ? { type: "chatChannels" } : null;
  }
  if (change.table_name !== "messages") return null;
  const message = db
    .query<{ channelId: string; threadRootId: string | null }, [string, string]>(
      `SELECT m.channel_id AS channelId, m.thread_root_id AS threadRootId
       FROM messages m JOIN channels ch ON ch.id = m.channel_id
       WHERE m.id = ? AND ch.kind = 'project' AND ch.project_id = ?`,
    )
    .get(change.row_id, change.project_id);
  if (!message) return null;
  return {
    type: "chat",
    messageId: change.row_id,
    ...message,
    ...(change.op === "del" ? { deleted: true as const } : {}),
  };
}

export function collectChatChanges(db: Database): {
  apply: typeof applyChange;
  publish: () => void;
} {
  const subscribers = listeners.get(db);
  if (!subscribers?.size) return { apply: applyChange, publish() {} };
  const projects = new Map<string, ChatNudge[]>();
  const channelLists = new Set<string>();
  return {
    apply(db, change, bodies) {
      const deleted = change.op === "del" ? chatNudge(db, change) : null;
      const outcome = applyChange(db, change, bodies);
      if (outcome !== "applied") return outcome;
      const nudge = change.op === "put" ? chatNudge(db, change) : deleted;
      if (!nudge) return outcome;
      if (nudge.type === "chatChannels" && channelLists.has(change.project_id)) return outcome;
      if (nudge.type === "chatChannels") channelLists.add(change.project_id);
      const nudges = projects.get(change.project_id) ?? [];
      nudges.push(nudge);
      projects.set(change.project_id, nudges);
      return outcome;
    },
    publish() {
      if (!projects.size) return;
      for (const listener of subscribers) {
        try {
          listener(projects);
        } catch (error) {
          console.error("replicated chat listener failed", error);
        }
      }
    },
  };
}
