import { type ChatMember, type MessageView, messageViewSchema } from "../../../shared/chat";
import { api } from "../../api";
import type { ChatData } from "./chat-data";
import { Composer } from "./composer";
import { LoadOlder, type MessageContext, MessageItem } from "./message-list";

export function ThreadPanel(props: {
  root: MessageView;
  ctx: MessageContext;
  members: ChatMember[];
  history: ChatData["replies"];
  onClose: () => void;
  onPosted: () => void;
}): preact.JSX.Element {
  const { root, history } = props;
  const send = async (body: string): Promise<void> => {
    await api(`/api/channels/${root.channelId}/messages`, messageViewSchema, {
      method: "POST",
      body: { body, threadRootId: root.id },
    });
    history.reload();
    props.onPosted();
  };
  return (
    <aside class="thread" aria-label="Thread">
      <div class="thread-head">
        <h3>Thread</h3>
        <button type="button" onClick={props.onClose}>
          Close
        </button>
      </div>
      {history.hasOlder && <LoadOlder onLoad={history.loadOlder} />}
      <ul class="plain messages">
        <MessageItem message={root} ctx={props.ctx} />
        {history.messages.map((m) => (
          <MessageItem key={m.id} message={m} ctx={props.ctx} />
        ))}
      </ul>
      {history.error && (
        <p class="error" role="alert">
          {history.error}
        </p>
      )}
      <Composer members={props.members} label="Reply in thread" onSend={send} />
    </aside>
  );
}
