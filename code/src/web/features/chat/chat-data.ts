import { useEffect, useRef, useState } from "preact/hooks";
import {
  type ChannelView,
  type ChatMember,
  type ChatOrgView,
  channelListSchema,
  chatMembersSchema,
  chatOrgSchema,
  type MessageView,
} from "../../../shared/chat";
import type { WsMessage } from "../../../shared/realtime";
import { api, type Loaded, useLoad, useTopic } from "../../api";
import { routeParts } from "../../route";
import { ignored } from "../auth/me";
import { type History, useHistory } from "./chat-history";

interface ChatHistory extends History {
  error: string | null;
  reload: () => void;
}

export interface ChatData {
  org: Loaded<ChatOrgView>;
  channels: Loaded<ChannelView[]>;
  channelMembers: ChatMember[];
  history: ChatHistory;
  replies: ChatHistory;
  active: ChannelView | null;
  thread: MessageView | null;
  setThread: (m: MessageView | null) => void;
}

const markRead = (channelId: string): Promise<unknown> =>
  api(`/api/channels/${channelId}/read`, ignored, { method: "POST" }).catch((err: unknown) =>
    console.error("cannot mark the channel read", err),
  );

function pickActive(channels: ChannelView[] | null): ChannelView | null {
  const wanted = routeParts()[3];
  return (
    channels?.find((c) => c.id === wanted) ??
    channels?.find((c) => c.kind === "org") ??
    channels?.[0] ??
    null
  );
}

function useConversation(orgId: string, channelId: string | null, reloadChannels: () => void) {
  const [deleted, setDeleted] = useState<ReadonlySet<string>>(() => new Set());
  const [selected, setThread] = useState<MessageView | null>(null);
  const connected = useRef(false);
  const history = useHistory(channelId, deleted);
  const selection = selected?.channelId === channelId ? selected : null;
  const thread = history.messages.find((m) => m.id === selection?.id) ?? selection;
  const replies = useHistory(thread?.channelId ?? null, deleted, thread?.id);

  useEffect(() => {
    setThread(null);
    setDeleted(new Set());
    if (channelId) void markRead(channelId).then(reloadChannels);
  }, [channelId]);

  const onOpen = (): void => {
    reloadChannels();
    if (!connected.current) {
      connected.current = true;
      history.reload();
      replies.reload();
      return;
    }
    void history.reconnect(thread ?? undefined).then((root) => {
      if (root !== undefined) setThread((current) => (current === selection ? root : current));
    });
    void replies.reconnect();
  };
  const onChat = (m: Extract<WsMessage, { type: "chat" }>): void => {
    if (m.deleted) {
      setDeleted((items) => new Set(items).add(m.messageId));
      setThread((root) => (root?.id === m.messageId ? null : root));
    }
    history.reload();
    const rootId = m.threadRootId ?? m.messageId;
    if (!m.deleted || m.threadRootId) {
      void history.refreshMessage(rootId).then((root) => {
        if (root) setThread((current) => (current?.id === root.id ? root : current));
      });
    }
    if (m.threadRootId && m.threadRootId === thread?.id) {
      replies.reload();
      if (!m.deleted) void replies.refreshMessage(m.messageId);
    }
    void markRead(m.channelId).then(reloadChannels);
  };
  useTopic(`org:${orgId}`, (m) => {
    if (!m) onOpen();
    else if (m.type === "chat" && m.channelId === channelId) onChat(m);
    else if (m.type === "chat" || m.type === "chatChannels") reloadChannels();
  });
  return { history, replies, thread, setThread };
}

export function useChatData(slug: string, orgId: string): ChatData {
  const org = useLoad(() => api(`/api/orgs/${slug}`, chatOrgSchema), [slug]);
  const channels = useLoad(() => api(`/api/orgs/${slug}/channels`, channelListSchema), [slug]);
  const active = pickActive(channels.data);
  const conversation = useConversation(orgId, active?.id ?? null, channels.reload);
  const channelMembers = useLoad(
    () =>
      active ? api(`/api/channels/${active.id}/members`, chatMembersSchema) : Promise.resolve([]),
    [active?.id],
  );
  return { org, channels, channelMembers: channelMembers.data ?? [], active, ...conversation };
}
