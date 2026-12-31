import { useEffect, useMemo, useState } from "preact/hooks";
import { type MessageView, messageListSchema } from "../../../shared/chat";
import { api } from "../../api";

const PAGE_SIZE = 50;

function merge(a: MessageView[], b: MessageView[]): MessageView[] {
  const byId = new Map([...a, ...b].map((m) => [m.id, m]));
  return [...byId.values()].sort((x, y) => x.createdAt - y.createdAt || (x.id < y.id ? -1 : 1));
}

function successor(items: MessageView[], id: string): MessageView | undefined {
  const index = items.findIndex((m) => m.id === id);
  return index < 0 ? undefined : items[index + 1];
}

export interface History {
  messages: MessageView[];
  hasOlder: boolean;
  loadOlder: () => Promise<void>;
}

interface RealtimeHistory extends History {
  error: string | null;
  reload: () => void;
  refreshMessage: (id: string) => Promise<MessageView | undefined>;
  reconnect: (root?: MessageView) => Promise<MessageView | null | undefined>;
}

export class MessageHistory {
  items: MessageView[] = [];
  hasOlder = false;
  error: string | null = null;
  private latest: MessageView[] = [];
  private generation = 0;
  private latestRequest = 0;
  private exact = new Map<string, symbol>();
  private live = false;
  private rootCursor: { id: string; before: MessageView } | undefined;

  constructor(
    private readonly channelId: string | null,
    private readonly threadRootId: string | null,
    private readonly notify: () => void,
  ) {}

  start(): Promise<MessageView[] | undefined> {
    this.live = true;
    return this.reload();
  }

  stop(): void {
    this.live = false;
    this.generation++;
    this.exact.clear();
  }

  private isCurrent(generation: number): boolean {
    return this.live && this.generation === generation;
  }

  private page(
    generation: number,
    before?: MessageView,
    limit = PAGE_SIZE,
  ): Promise<MessageView[]> {
    if (!this.channelId) return Promise.resolve([]);
    const query = new URLSearchParams({ limit: String(limit) });
    if (this.threadRootId) query.set("thread", this.threadRootId);
    if (before) query.set("before", `${before.createdAt}:${before.id}`);
    return api(`/api/channels/${this.channelId}/messages?${query}`, messageListSchema, {
      isCurrent: () => this.isCurrent(generation),
    });
  }

  async reload(): Promise<MessageView[] | undefined> {
    if (!this.live) return;
    const generation = this.generation;
    const request = ++this.latestRequest;
    const current = (): boolean => this.isCurrent(generation) && this.latestRequest === request;
    try {
      const latest = await this.page(generation);
      if (current()) {
        if (this.items.length === 0) this.hasOlder = latest.length >= PAGE_SIZE;
        this.items = merge(this.items, latest);
        this.latest = latest;
        this.error = null;
        this.notify();
      }
      if (this.isCurrent(generation)) return latest;
    } catch (error) {
      if (current()) this.setError(error);
    }
  }

  async loadOlder(before: MessageView): Promise<void> {
    if (!this.live) return;
    const generation = this.generation;
    try {
      const older = await this.page(generation, before);
      if (!this.isCurrent(generation)) return;
      this.items = merge(older, this.items);
      this.hasOlder = older.length >= PAGE_SIZE;
      this.notify();
    } catch (error) {
      if (this.isCurrent(generation)) throw error;
    }
  }

  private beforeMessage(id: string): MessageView | undefined {
    return (
      successor(this.items, id) ?? (this.rootCursor?.id === id ? this.rootCursor.before : undefined)
    );
  }

  async refreshMessage(id: string): Promise<MessageView | undefined> {
    if (!this.live || this.latest.some((m) => m.id === id)) return;
    const before = this.beforeMessage(id);
    if (!before) return;
    const generation = this.generation;
    const request = Symbol();
    this.exact.set(id, request);
    const current = (): boolean => this.isCurrent(generation) && this.exact.get(id) === request;
    try {
      const [message] = await this.page(generation, before, 1);
      if (current() && message?.id === id) {
        this.items = this.items.map((row) => (row.id === id ? message : row));
        this.notify();
        return message;
      }
    } catch (error) {
      if (current()) this.setError(error);
    } finally {
      if (current()) this.exact.delete(id);
    }
  }

  private rootBoundary(root?: MessageView): MessageView | undefined {
    if (!root || root.id.length >= 64) return;
    return { ...root, id: `${root.id}-` };
  }

  async reconnect(root?: MessageView): Promise<MessageView | null | undefined> {
    if (!this.live) return;
    const before = this.rootBoundary(root);
    this.rootCursor = root && before ? { id: root.id, before } : undefined;
    const generation = ++this.generation;
    this.items = [];
    this.latest = [];
    this.hasOlder = false;
    this.exact.clear();
    this.notify();
    const latest = await this.reload();
    if (!root || latest === undefined || !this.isCurrent(generation)) return;
    const confirmed = latest.find((m) => m.id === root.id);
    if (confirmed) return confirmed;
    if (!before) return latest.length < PAGE_SIZE ? null : undefined;
    try {
      const [message] = await this.page(generation, before, 1);
      if (this.isCurrent(generation)) return message?.id === root.id ? message : null;
    } catch (error) {
      if (this.isCurrent(generation)) this.setError(error);
    }
  }

  private setError(error: unknown): void {
    this.error = String(error);
    this.notify();
  }
}

export function useHistory(
  channelId: string | null,
  deleted: ReadonlySet<string>,
  threadRootId: string | null = null,
): RealtimeHistory {
  const [, render] = useState(0);
  const history = useMemo(
    () => new MessageHistory(channelId, threadRootId, () => render((n) => n + 1)),
    [channelId, threadRootId],
  );
  useEffect(() => {
    void history.start();
    return () => history.stop();
  }, [history]);
  const messages = history.items.filter((m) => !deleted.has(m.id));
  const oldest = messages[0];
  return {
    messages,
    hasOlder: history.hasOlder,
    loadOlder: () => (oldest ? history.loadOlder(oldest) : Promise.resolve()),
    error: history.error,
    reload: () => void history.reload(),
    refreshMessage: (id: string) => history.refreshMessage(id),
    reconnect: (root?: MessageView) => history.reconnect(root),
  };
}
