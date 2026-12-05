import type { Database } from "bun:sqlite";
import { killGroup } from "./acp-rpc";

export interface Live {
  db: Database;
  abort: AbortController;
  killReason: string | null;
  denied: boolean;
  // True while the run's account has a full quota window, so a later error counts as a rate limit.
  quotaFull?: boolean;
  agent: string;
  pid: number | null;
  // Stores what the run changed in its account; a run that never reaches its own end still needs it.
  finish?: () => Promise<void>;
}

const shuttingDown = new WeakSet<Database>();

export function isShuttingDown(db: Database): boolean {
  return shuttingDown.has(db);
}

// Aborts this harness's live runs, then escalates to SIGKILL once the grace is over.
export async function stopAll(
  live: Map<string, Live>,
  waits: Map<string, Promise<unknown>>,
  db: Database,
  finish: (id: string, run: Live) => void,
  graceMs: number,
): Promise<void> {
  shuttingDown.add(db);
  const ids = [...live].filter(([, run]) => run.db === db).map(([id]) => id);
  const current = (id: string): Live | undefined => {
    const run = live.get(id);
    return run?.db === db ? run : undefined;
  };
  for (const id of ids) {
    const run = current(id);
    if (!run) continue;
    run.killReason ??= "harness_shutdown";
    run.abort.abort();
    if (run.pid !== null) killGroup(run.pid, "SIGTERM");
  }
  const ended = Promise.allSettled(ids.map((id) => waits.get(id)));
  await Promise.race([ended, Bun.sleep(graceMs)]);
  for (const id of ids) {
    const run = current(id);
    if (run && run.pid !== null) killGroup(run.pid, "SIGKILL");
  }
  await Promise.race([ended, Bun.sleep(1000)]);
  await Promise.all(
    ids.map(async (id) => {
      const run = current(id);
      if (!run) return;
      await storeAccount(run);
      if (current(id) !== run) return;
      finish(id, run);
    }),
  );
}

// Undefined without an account to store into, so a plain run ends on the same tick as before.
export function storeAccount(run: Live): Promise<void> | undefined {
  return run.finish?.().catch((err: unknown) => console.error("account write-back failed", err));
}
