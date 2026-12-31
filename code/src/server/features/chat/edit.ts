import type { Database } from "bun:sqlite";
import { type MessageView, messageBodySchema } from "../../../shared/chat";
import {
  ChatError,
  type ChatEvent,
  channelAccess,
  channelMember,
  getChannel,
  messageReferences,
  notifyChatListeners,
} from "./api";
import { getMessage, insertReferences, type NewMessage } from "./repo";

type ChatChange = Pick<ChatEvent, "message" | "channel">;
const editListeners = new WeakMap<Database, Set<(event: ChatChange) => void>>();

export function onMessageEdit(db: Database, fn: (event: ChatChange) => void): () => void {
  const subscribers = editListeners.get(db) ?? new Set();
  subscribers.add(fn);
  editListeners.set(db, subscribers);
  return () => subscribers.delete(fn);
}

export function editMessage(
  db: Database,
  input: { channelId: string; messageId: string; userId: string; body: string },
): MessageView | "not_found" | "forbidden" {
  if (!messageBodySchema.safeParse(input.body).success) {
    throw new ChatError("invalid", "body must be 1 to 8000 characters");
  }
  const edited = db
    .transaction(() => {
      const channel = getChannel(db, input.channelId);
      if (!channel) return "not_found";
      const member = channelMember(db, input.userId, channel);
      if (!member) return "not_found";
      const access = channelAccess(db, member.id, channel.id);
      if (access === "none") return "not_found";
      const current = messageEditScope(db, channel.id, input.messageId);
      if (!current) return "not_found";
      if (access !== "write" || current.author_id !== member.id || !current.is_local) {
        return "forbidden";
      }
      const message = updateMessage(db, input.messageId, member.id, {
        body: input.body,
        ...messageReferences(db, channel, input.body),
      });
      return { channel, message };
    })
    .immediate();
  if (typeof edited === "string") return edited;
  const subscribers = editListeners.get(db);
  if (subscribers) notifyChatListeners(edited, subscribers);
  return edited.message;
}

function messageEditScope(
  db: Database,
  channelId: string,
  messageId: string,
): { author_id: string | null; is_local: 0 | 1 | null } | null {
  return db
    .query<{ author_id: string | null; is_local: 0 | 1 | null }, [string, string]>(
      `SELECT author_id, origin_instance IS NULL OR origin_instance = (SELECT id FROM instance LIMIT 1) AS is_local
     FROM messages WHERE channel_id = ? AND id = ?`,
    )
    .get(channelId, messageId);
}

function updateMessage(
  db: Database,
  id: string,
  authorId: string,
  input: Pick<NewMessage, "body" | "mentions" | "taskIds">,
): MessageView {
  db.query("UPDATE messages SET body = ?, edited_at = ? WHERE id = ?").run(
    input.body,
    Date.now(),
    id,
  );
  db.query("DELETE FROM message_mentions WHERE message_id = ?").run(id);
  db.query("DELETE FROM message_tasks WHERE message_id = ?").run(id);
  insertReferences(db, id, input);
  return getMessage(db, id, authorId) as MessageView;
}
