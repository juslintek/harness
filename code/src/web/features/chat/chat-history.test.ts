import { afterEach, expect, spyOn, test } from "bun:test";
import type { MessageView } from "../../../shared/chat";
import { MessageHistory } from "./chat-history";

function message(id: string, createdAt: number, threadRootId: string | null = null): MessageView {
  return {
    id,
    channelId: "channel",
    threadRootId,
    authorId: null,
    author: null,
    body: id,
    createdAt,
    editedAt: null,
    replyCount: 0,
    mentions: [],
    taskIds: [],
    tasks: [],
  };
}

interface PageRequest {
  query: URLSearchParams;
  send: (rows: MessageView[]) => void;
}

function mockPages() {
  const calls: PageRequest[] = [];
  let waiting: ((call: PageRequest) => void) | undefined;
  const mockedFetch = (input: URL | RequestInfo): Promise<Response> => {
    const { promise, resolve } = Promise.withResolvers<Response>();
    const query = new URL(String(input), "http://localhost").searchParams;
    const call: PageRequest = { query, send: (rows) => resolve(Response.json(rows)) };
    if (waiting) {
      waiting(call);
      waiting = undefined;
    } else {
      calls.push(call);
    }
    return promise;
  };
  const fetchMock = Object.assign(mockedFetch, { preconnect: fetch.preconnect });
  spyOn(globalThis, "fetch").mockImplementation(fetchMock);
  return (): Promise<PageRequest> => {
    const call = calls.shift();
    if (call) return Promise.resolve(call);
    return new Promise((resolve) => {
      waiting = resolve;
    });
  };
}

afterEach(() => {
  const fetchMock = globalThis.fetch as typeof fetch & { mockRestore?: () => void };
  fetchMock.mockRestore?.();
});

test("reconnect drops cached pages and rejects late responses from the previous connection", async () => {
  const next = mockPages();
  const history = new MessageHistory("channel", null, () => undefined);
  const recent = message("recent", 3);
  const older = message("older", 2);
  const start = history.start();
  (await next()).send([recent]);
  await start;
  const firstPage = history.loadOlder(recent);
  (await next()).send([older]);
  await firstPage;
  const latePage = history.loadOlder(older);
  const lateResponse = await next();

  const reconnect = history.reconnect();
  expect(history.items).toEqual([]);
  (await next()).send([recent]);
  await reconnect;
  lateResponse.send([message("late", 1)]);
  await latePage;
  expect(history.items).toEqual([recent]);
});

test("a nudge preserves history and updates exactly the older reply, even for equal timestamps", async () => {
  const next = mockPages();
  const history = new MessageHistory("channel", "root", () => undefined);
  const recent = message("b", 2, "root");
  const older = message("a", 2, "root");
  const start = history.start();
  (await next()).send([recent]);
  await start;
  const previous = history.loadOlder(recent);
  (await next()).send([older]);
  await previous;

  const nudge = history.reload();
  (await next()).send([recent]);
  await nudge;
  expect(history.items).toEqual([older, recent]);

  const obsolete = history.refreshMessage("a");
  const obsoleteResponse = await next();
  const current = history.refreshMessage("a");
  const response = await next();
  expect(Object.fromEntries(response.query)).toEqual({ limit: "1", thread: "root", before: "2:b" });
  const edited = { ...older, body: "edited" };
  response.send([edited]);
  await current;
  obsoleteResponse.send([older]);
  await obsolete;
  expect(history.items).toEqual([edited, recent]);
});

test("a reconnect can confirm an open older root without retaining the discarded conversation page", async () => {
  const next = mockPages();
  const history = new MessageHistory("channel", null, () => undefined);
  const recent = message("recent", 2);
  const root = message("root", 1);
  const start = history.start();
  (await next()).send([recent]);
  await start;
  const previous = history.loadOlder(recent);
  (await next()).send([root]);
  await previous;

  const firstReconnect = history.reconnect(root);
  (await next()).send([recent]);
  const rootResponse = await next();
  rootResponse.send([{ ...root, replyCount: 1 }]);
  expect(await firstReconnect).toEqual({ ...root, replyCount: 1 });
  expect(history.items).toEqual([recent]);

  const secondReconnect = history.reconnect(root);
  (await next()).send([recent]);
  const absentRoot = await next();
  absentRoot.send([]);
  expect(await secondReconnect).toBeNull();
});

test("reconnect checks the formerly newest root after a full page arrives offline", async () => {
  const next = mockPages();
  const history = new MessageHistory("channel", null, () => undefined);
  const root = message("msg_a", 1);
  const start = history.start();
  (await next()).send([root]);
  await start;
  const newer = Array.from({ length: 50 }, (_, i) => message(`msg_b${i}`, 1));
  for (const found of [true, false]) {
    const reconnect = history.reconnect(root);
    (await next()).send(newer);
    const lookup = await Promise.race([next(), reconnect.then(() => null)]);
    expect(lookup?.query.get("before")).toBe("1:msg_a-");
    lookup?.send(found ? [root] : []);
    expect(await reconnect).toEqual(found ? root : null);
  }
});

test("a full page alone cannot establish deletion of a maximum-length root ID", async () => {
  const next = mockPages();
  const history = new MessageHistory("channel", null, () => undefined);
  const root = message("a".repeat(64), 1);
  const start = history.start();
  (await next()).send([root]);
  await start;
  const reconnect = history.reconnect(root);
  (await next()).send(Array.from({ length: 50 }, (_, i) => message(`m${i}`, i + 2)));
  expect(await reconnect).toBeUndefined();
  const deleted = history.reconnect(root);
  (await next()).send([]);
  expect(await deleted).toBeNull();
});
