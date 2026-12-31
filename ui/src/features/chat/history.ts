import type { MessageView } from "@shared/chat";
import { createEffect, createMemo, createSignal } from "solid-js";

export const PAGE_SIZE = 50;

export function merge(a: MessageView[], b: MessageView[]): MessageView[] {
  const byId = new Map([...a, ...b].map((m) => [m.id, m]));
  return [...byId.values()].sort((x, y) => x.createdAt - y.createdAt || (x.id < y.id ? -1 : 1));
}

export interface History {
  messages: () => MessageView[];
  hasOlder: () => boolean;
  loadOlder: () => Promise<void>;
  refreshKnown: (id: string) => Promise<void>;
  reset: () => void;
}

// The latest page is refetched on every chat event, so what was shown before is kept here: older
// pages the person asked for must stay, and so must messages a busy channel pushed out of the
// latest window. Make one per channel or thread; it never resets.
export function createHistory(
  latest: () => MessageView[] | undefined,
  fetchOlder: (cursor: string, limit: number) => Promise<MessageView[]>,
  deleted: () => ReadonlySet<string>,
): History {
  const [seen, setSeen] = createSignal<MessageView[]>([]);
  const [exhausted, setExhausted] = createSignal<boolean | null>(null);
  const pending = new Map<string, symbol>();
  let generation = 0;
  createEffect(() => {
    const page = latest();
    if (!page || page.length === 0) return;
    setSeen((s) => merge(s, page));
    setExhausted((e) => e ?? page.length < PAGE_SIZE);
  });
  const messages = createMemo(() => {
    const hidden = deleted();
    return merge(seen(), latest() ?? []).filter((m) => !hidden.has(m.id));
  });
  const loadOlder = async (): Promise<void> => {
    const oldest = messages()[0];
    if (!oldest) return;
    const mine = generation;
    const page = await fetchOlder(`${oldest.createdAt}:${oldest.id}`, PAGE_SIZE);
    if (generation !== mine) return;
    setSeen((s) => merge(s, page));
    setExhausted(page.length < PAGE_SIZE);
  };
  const refreshKnown = async (id: string): Promise<void> => {
    if (latest()?.some((message) => message.id === id)) return;
    const cached = messages();
    const index = cached.findIndex((message) => message.id === id);
    const successor = index < 0 ? undefined : cached[index + 1];
    if (!successor) return;
    const token = Symbol(id);
    pending.set(id, token);
    try {
      const [row] = await fetchOlder(`${successor.createdAt}:${successor.id}`, 1);
      if (row?.id === id && pending.get(id) === token) setSeen((items) => merge(items, [row]));
    } catch (error) {
      console.error("cannot refresh an earlier message", error);
    } finally {
      if (pending.get(id) === token) pending.delete(id);
    }
  };
  const reset = (): void => {
    generation++;
    pending.clear();
    setSeen([]);
    setExhausted(null);
  };
  return { messages, hasOlder: () => exhausted() === false, loadOlder, refreshKnown, reset };
}
