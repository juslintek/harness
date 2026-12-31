import {
  type ChannelView,
  type ChatMember,
  channelListSchema,
  chatMembersSchema,
  chatOrgSchema,
  type MessageView,
  messageListSchema,
  messageViewSchema,
} from "@shared/chat";
import { createEffect, createMemo, createSignal, type JSX, on, Show } from "solid-js";
import { api } from "../../api";
import { ignored, me } from "../../auth/me";
import { createLoad } from "../../load";
import { createTopic } from "../../realtime";
import { routeParts } from "../../route";
import { State } from "../../ui/molecules";
import { ChannelDialog, type DialogKind } from "./channel-dialog";
import { ChannelList, channelLabel } from "./channel-list";
import { Composer } from "./composer";
import "./chat.css";
import { createHistory, PAGE_SIZE } from "./history";
import { type MessageContext, MessageList } from "./messages";
import { ThreadPanel, type ThreadRefresh } from "./thread-panel";
import { WorkingStrip } from "./working-strip";

interface ChatEvent {
  seq: number;
  // null: the socket just (re)opened, so everything may be stale.
  channelId: string | null;
  threadRootId: string | null;
  messageId: string | null;
  deleted: boolean;
  reconnect: boolean;
}

const markRead = (channelId: string): Promise<unknown> =>
  api(`/api/channels/${channelId}/read`, ignored, { method: "POST" }).catch((err: unknown) =>
    console.error("cannot mark the channel read", err),
  );

const text = (v: unknown): string | null => (typeof v === "string" ? v : null);

function Conversation(props: {
  channel: () => ChannelView | undefined;
  channelId: string;
  ctx: MessageContext;
  myHandle: string;
  agents: Set<string>;
  event: () => ChatEvent | null;
}): JSX.Element {
  const id = props.channelId;
  const base = `/api/channels/${id}/messages`;
  const messages = createLoad(`${base}?limit=${PAGE_SIZE}`, messageListSchema);
  const members = createLoad(`/api/channels/${id}/members`, chatMembersSchema);
  const [deleted, setDeleted] = createSignal<ReadonlySet<string>>(new Set());
  const fetchOlder = (cursor: string, limit: number) =>
    api(`${base}?before=${cursor}&limit=${limit}`, messageListSchema);
  const history = createHistory(
    () => messages.data()?.filter((m) => m.channelId === id && m.threadRootId === null),
    fetchOlder,
    deleted,
  );
  const [thread, setThread] = createSignal<MessageView | null>(null);
  const [threadNudge, setThreadNudge] = createSignal<ThreadRefresh | null>(null);
  const others = (): ChatMember[] =>
    (members.data() ?? []).filter((m) => m.handle !== props.myHandle);

  let threadRequest = 0;
  const checkThread = async (root: MessageView): Promise<void> => {
    const request = ++threadRequest;
    let cursor = String(root.createdAt + 1);
    try {
      while (thread() === root) {
        const page = await fetchOlder(cursor, PAGE_SIZE);
        if (thread() !== root || request !== threadRequest) return;
        const refreshed = page.find((row) => row.id === root.id);
        if (refreshed) {
          setThread(refreshed);
          return;
        }
        const oldest = page[0];
        if (
          !oldest ||
          page.length < PAGE_SIZE ||
          oldest.createdAt < root.createdAt ||
          oldest.id < root.id
        ) {
          setThread(null);
          return;
        }
        cursor = `${oldest.createdAt}:${oldest.id}`;
      }
    } catch (error) {
      console.error("cannot check the thread root", error);
    }
  };

  createEffect(
    on(
      props.event,
      (e) => {
        if (!e) return;
        if (e.channelId === null) {
          if (e.reconnect) history.reset();
          setThreadNudge({ reconnect: e.reconnect, messageId: null });
          const root = thread();
          void messages.reload().then(() => {
            if (
              e.reconnect &&
              root &&
              !messages.error() &&
              !messages.data()?.some((row) => row.id === root.id)
            ) {
              void checkThread(root);
            }
          });
          return;
        }
        if (e.channelId !== id) return;
        const messageId = e.messageId;
        if (e.deleted && messageId !== null) {
          setDeleted((items) => new Set(items).add(messageId));
          if (thread()?.id === messageId) setThread(null);
        }
        const refreshId = e.threadRootId ?? (e.deleted ? null : messageId);
        void messages.reload().then(() => {
          if (refreshId === null) return;
          const root = thread();
          if (root?.id === refreshId && !history.messages().some((row) => row.id === refreshId)) {
            return checkThread(root);
          }
          return history.refreshKnown(refreshId);
        });
        if (e.threadRootId && e.threadRootId === thread()?.id) {
          setThreadNudge({ reconnect: false, messageId: e.deleted ? null : messageId });
        }
      },
      { defer: true },
    ),
  );

  // New messages move the view only when the person was already at the bottom.
  let scroller!: HTMLDivElement;
  let atBottom = true;
  let lastScrollTop = 0;
  let lastScrollHeight = 0;
  const toBottom = (): void => {
    scroller.scrollTop = scroller.scrollHeight;
    atBottom = true;
    lastScrollTop = scroller.scrollTop;
    lastScrollHeight = scroller.scrollHeight;
  };
  createEffect(
    on(
      () => history.messages().length,
      (len) => {
        if (len === 0 || scroller.clientHeight === 0) return;
        // Re-check against the prior height so a scroll before onScroll fires is not missed.
        if (scroller.scrollTop !== lastScrollTop && lastScrollHeight > 0) {
          atBottom = lastScrollHeight - scroller.scrollTop - scroller.clientHeight < 48;
        }
        if (atBottom) toBottom();
        else lastScrollHeight = scroller.scrollHeight;
      },
    ),
  );

  const send = async (body: string): Promise<void> => {
    await api(base, messageViewSchema, { method: "POST", body: { body } });
    atBottom = true;
    lastScrollTop = scroller.scrollTop;
    await messages.reload();
  };
  return (
    <>
      <section class="pane" aria-label="Conversation">
        <header class="pane-head">
          <a class="chat-back" href={`#/o/${props.ctx.slug}/chat`}>
            <span aria-hidden="true">‹</span> Channels
          </a>
          <h2>
            <Show when={props.channel()} fallback="Channel">
              {(c) => channelLabel(c(), props.myHandle, props.agents)}
            </Show>
          </h2>
        </header>
        <WorkingStrip
          slug={props.ctx.slug}
          channelId={id}
          members={props.ctx.byHandle}
          bump={() => props.event()?.seq}
        />
        <Show when={messages.error()}>
          {(message) => (
            <p class="error" role="alert">
              {message()}
            </p>
          )}
        </Show>
        <div
          class="pane-scroll"
          ref={scroller}
          onScroll={() => {
            if (scroller.clientHeight === 0) return;
            lastScrollTop = scroller.scrollTop;
            lastScrollHeight = scroller.scrollHeight;
            atBottom = scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < 48;
          }}
        >
          <Show when={!messages.loading()} fallback={<State kind="loading" />}>
            <MessageList history={history} ctx={props.ctx} onOpenThread={setThread} />
          </Show>
        </div>
        <Composer members={others()} label="Message" onSend={send} />
      </section>
      <Show when={thread()?.id} keyed>
        {(rootId) => {
          const initial = thread();
          if (!initial) return null;
          return (
            <ThreadPanel
              root={
                history.messages().find((message) => message.id === rootId) ?? thread() ?? initial
              }
              ctx={props.ctx}
              members={others()}
              nudge={threadNudge}
              deleted={deleted}
              onClose={() => setThread(null)}
              onPosted={() => void messages.reload()}
            />
          );
        }}
      </Show>
    </>
  );
}

function ChatView(props: { slug: string; orgId: string }): JSX.Element {
  const org = createLoad(`/api/orgs/${props.slug}`, chatOrgSchema);
  const channels = createLoad(`/api/orgs/${props.slug}/channels`, channelListSchema);
  const [dialog, setDialog] = createSignal<DialogKind | null>(null);
  const [event, setEvent] = createSignal<ChatEvent | null>(null);
  const activeId = createMemo(() => {
    const list = channels.data();
    const wanted = routeParts()[3];
    return (list?.find((c) => c.id === wanted) ?? list?.find((c) => c.kind === "org") ?? list?.[0])
      ?.id;
  });
  const active = (): ChannelView | undefined => channels.data()?.find((c) => c.id === activeId());
  const readAndReload = (channelId: string): void => {
    void markRead(channelId).then(channels.reload);
  };
  createEffect(on(activeId, (id) => id && readAndReload(id)));
  let hasConnected = false;
  createTopic(`org:${props.orgId}`, (m) => {
    if (m?.type === "chatChannels") {
      void channels.reload();
      return;
    }
    if (m && m.type !== "chat") return;
    const channelId = m ? text(m.channelId) : null;
    setEvent((e) => ({
      seq: (e?.seq ?? 0) + 1,
      channelId,
      threadRootId: m ? text(m.threadRootId) : null,
      messageId: m ? text(m.messageId) : null,
      deleted: m?.deleted === true,
      reconnect: m === null && hasConnected,
    }));
    if (m === null) hasConnected = true;
    if (channelId !== null && channelId === activeId()) readAndReload(channelId);
    else void channels.reload();
  });
  const ctx = (): MessageContext => ({
    slug: props.slug,
    byHandle: new Map((org.data()?.members ?? []).map((m) => [m.handle, m])),
  });
  const agents = (): Set<string> =>
    new Set((org.data()?.members ?? []).filter((m) => m.kind === "agent").map((m) => m.handle));
  const failure = (): string | null => org.error() ?? channels.error();
  return (
    <Show
      when={org.data() && channels.data()}
      fallback={
        <Show when={failure()} fallback={<State kind="loading" />}>
          {(message) => <State kind="error" message={message()} />}
        </Show>
      }
    >
      <div class="chat" data-view={routeParts()[3] ? "conversation" : "list"}>
        <ChannelList
          channels={channels.data() ?? []}
          activeId={activeId() ?? null}
          slug={props.slug}
          myHandle={org.data()?.me.handle ?? ""}
          agents={agents()}
          onNewGroup={() => setDialog("group")}
          onNewDm={() => setDialog("dm")}
        />
        <Show when={activeId()} keyed fallback={<State kind="empty" message="No channels yet." />}>
          {(id) => (
            <Conversation
              channel={active}
              channelId={id}
              ctx={ctx()}
              myHandle={org.data()?.me.handle ?? ""}
              agents={agents()}
              event={event}
            />
          )}
        </Show>
        <Show when={dialog()} keyed>
          {(kind) => (
            <ChannelDialog
              kind={kind}
              slug={props.slug}
              members={(org.data()?.members ?? []).filter((m) => m.id !== org.data()?.me.id)}
              onClose={() => setDialog(null)}
              onCreated={(c) => {
                setDialog(null);
                location.hash = `#/o/${props.slug}/chat/${c.id}`;
                void channels.reload();
              }}
            />
          )}
        </Show>
      </div>
    </Show>
  );
}

export function ChatPage(props: { slug: string }): JSX.Element {
  const org = () => me()?.orgs.find((o) => o.slug === props.slug);
  return (
    <Show when={me()} fallback={<State kind="loading" />}>
      <Show when={org()} keyed fallback={<State kind="error" message="Org not found" />}>
        {(o) => <ChatView slug={props.slug} orgId={o.id} />}
      </Show>
    </Show>
  );
}
