import { rmSync } from "node:fs";
import { ensureProjectChannel } from "../chat/api";
import { flushPending } from "./bodies";
import type { Node, Seed } from "./sync-kit";

export function stopNodes(...nodes: Node[]): void {
  for (const node of nodes) {
    node.stop();
    node.db.close();
    rmSync(node.home, { recursive: true, force: true });
  }
}

export function messageFixture(
  a: Node,
  seed: Seed,
): {
  send: (id: string, root: string | null, body: string, author?: string) => void;
  editRoot: () => void;
  now: number;
} {
  const channel = ensureProjectChannel(a.db, seed.projectId);
  const now = Date.now();
  const put = a.db.query(`INSERT INTO messages
    (id, channel_id, thread_root_id, author_id, body, created_at) VALUES (?, ?, ?, ?, ?, ?)`);
  const send = (id: string, root: string | null, body: string, author = seed.memberId) =>
    put.run(id, channel.id, root, author, body, now);
  const editRoot = () => {
    a.db.run("UPDATE messages SET body = 'edited root', edited_at = ? WHERE id = 'root'", [now]);
    flushPending(a.db, a.home);
  };
  return { send, editRoot, now };
}
