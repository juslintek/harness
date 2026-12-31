import type { Database } from "bun:sqlite";

export type Status = "open" | "approved" | "rejected" | "withdrawn";

export interface ProposalChange {
  proposalId: string;
  orgId: string;
  status: Status;
}

const listeners = new Set<(change: ProposalChange) => void>();

export function onProposalChange(fn: (change: ProposalChange) => void): () => void {
  listeners.add(fn);
  return () => listeners.delete(fn);
}

type WakeWriter = (change: ProposalChange) => (() => void) | undefined;

const wakeWriters = new WeakMap<Database, WakeWriter>();

export function setProposalWakeWriter(db: Database, write: WakeWriter): () => void {
  wakeWriters.set(db, write);
  return () => {
    if (wakeWriters.get(db) === write) wakeWriters.delete(db);
  };
}

class WakeWriteError extends Error {}

export function writeProposalWakes(db: Database, change: ProposalChange): (() => void) | undefined {
  try {
    return wakeWriters.get(db)?.(change);
  } catch (cause) {
    console.error("policy wake persistence failed", cause);
    throw new WakeWriteError("internal error", { cause });
  }
}

export function emitProposalChange(
  change: ProposalChange,
  afterCommit: (() => void) | undefined,
): void {
  try {
    afterCommit?.();
  } catch (err) {
    console.error("policy wake after commit failed", err);
  }
  for (const fn of listeners) {
    try {
      fn(change);
    } catch (err) {
      console.error("policy proposal listener failed", err);
    }
  }
}
