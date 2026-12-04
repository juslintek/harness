import type { Database } from "bun:sqlite";
import {
  changedNotes,
  commitAll,
  ensureVaultRepo as initializeVaultRepo,
  setOutsideSyncer as registerOutsideSyncer,
  assertVaultGit as validateVaultGit,
} from "./git-commit";
import { vaultDir } from "./vault";

const COMMIT_DEBOUNCE_MS = 500;
// Transient lock or disk failures are retried; startup recovery covers anything left afterward.
const RETRY_MS = [1_000, 5_000, 30_000];

export function assertVaultGit(home: string): void {
  validateVaultGit(home);
}

export function ensureVaultRepo(home: string): Promise<void> {
  return initializeVaultRepo(home);
}

export function setOutsideSyncer(fn: Parameters<typeof registerOutsideSyncer>[0]): void {
  registerOutsideSyncer(fn);
}

const pending = new Map<string, string[]>();
const databases = new Map<string, Database>();
const attempts = new Map<string, number>();
let timer: ReturnType<typeof setTimeout> | null = null;
let chain: Promise<void> = Promise.resolve();
let draining = false;
let drainPromise: Promise<void> | null = null;

// The messages go back in front of anything queued meanwhile. The retry timer is unref'd so it
// never keeps the process alive; startup recovery covers notes still uncommitted after the last try.
function retryLater(home: string, messages: string[]): void {
  if (draining) return;
  const done = attempts.get(home) ?? 0;
  const delay = RETRY_MS[done];
  if (delay === undefined) {
    attempts.delete(home);
    console.error("memory: giving up on the git commit; the notes stay on disk");
    return;
  }
  attempts.set(home, done + 1);
  pending.set(home, [...messages, ...(pending.get(home) ?? [])]);
  timer ??= setTimeout(flush, delay);
  timer.unref();
}

async function commitOrRetry(home: string, messages: string[]): Promise<void> {
  const message =
    messages.length === 1 ? (messages[0] as string) : `${messages.length} note changes`;
  if (await commitAll(home, message, databases.get(home))) attempts.delete(home);
  else retryLater(home, messages);
}

function flush(): void {
  timer = null;
  for (const [home, messages] of pending) chain = chain.then(() => commitOrRetry(home, messages));
  pending.clear();
}

// The window starts at the first queued write, so a steady stream of writes still commits.
export function queueCommit(home: string, message: string, db?: Database): void {
  if (db !== undefined) databases.set(home, db);
  pending.set(home, [...(pending.get(home) ?? []), message]);
  timer ??= setTimeout(flush, COMMIT_DEBOUNCE_MS);
}

// Covers a crash, or retries that ran out, since neither leaves a queued commit behind.
export async function queueUncommitted(home: string, db: Database): Promise<void> {
  await ensureVaultRepo(home);
  const changed = await changedNotes(vaultDir(home)).then(
    (notes) => notes.length > 0,
    // Unknown state: queue anyway, so the commit path's own retries look again.
    () => true,
  );
  if (changed) queueCommit(home, "commit notes left uncommitted", db);
}

// Stopping gives a waiting commit or retry one last immediate attempt; whatever still fails is
// dropped with its timer, because the next start recommits it.
export function drainCommits(): Promise<void> {
  if (drainPromise !== null) return drainPromise;
  draining = true;
  drainPromise = (async () => {
    try {
      let active: Promise<void>;
      do {
        if (timer !== null) clearTimeout(timer);
        flush();
        active = chain;
        await active;
      } while (timer !== null || pending.size > 0 || chain !== active);
    } finally {
      if (timer !== null) clearTimeout(timer);
      timer = null;
      pending.clear();
      attempts.clear();
      draining = false;
      drainPromise = null;
    }
  })();
  return drainPromise;
}
