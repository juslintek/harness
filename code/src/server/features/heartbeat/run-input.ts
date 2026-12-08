import type { Database } from "bun:sqlite";
import { getTask } from "../board/api";
import { getChannel } from "../chat/api";
import { appendEvent } from "../logs/api";
import type { TokenScope } from "../mcp/api";
import { directReportsOf, type MemberRow, managerPositionsOf } from "../orgs/api";
import { profileOfMember } from "../profiles/api";
import type { RouteDeps } from "../router/api";
import type { RunDeps, RunMember } from "../runtimes/api";
import { setStatus, type WakeRow } from "./repo";

export interface ExecDeps {
  runDeps: RunDeps;
  home: string;
  // Tests inject a fixed agent list; real discovery spawns every installed CLI.
  routeDeps?: RouteDeps;
}

export function wakeProject(db: Database, wake: WakeRow): string | null {
  const task = wake.taskId === null ? null : getTask(db, wake.taskId);
  const channel = wake.channelId === null ? null : getChannel(db, wake.channelId);
  return task?.projectId ?? channel?.projectId ?? null;
}

function scopesFor(db: Database, member: MemberRow, wakes?: WakeRow[]): TokenScope[] {
  const scopes: TokenScope[] = ["report", "guard_hook", "memory"];
  const manager = managerPositionsOf(db, member.id).length > 0;
  if (!wakes || wakes.length === 0) {
    scopes.push("board", "chat", "hiring", "profile", "policy");
    if (manager) scopes.push("approvals_decide");
    return scopes;
  }
  const reasons = new Set(wakes.map((w) => w.reason));
  if (wakes.every((w) => w.reason === "retro" || w.reason === "lesson_review")) {
    scopes.push("board");
    return scopes;
  }
  scopes.push("board", "chat");
  const hasHiring =
    reasons.has("hire_review") ||
    reasons.has("hire_decision") ||
    reasons.has("onboarding") ||
    reasons.has("approval_resolved");
  const hasWork =
    reasons.has("assignment") ||
    reasons.has("comment") ||
    reasons.has("mention") ||
    reasons.has("laya_mention") ||
    reasons.has("subtask") ||
    reasons.has("schedule") ||
    reasons.has("run_now");
  if (hasHiring) {
    scopes.push("hiring", "profile");
    if (manager) scopes.push("approvals_decide");
  } else if (hasWork && manager) {
    scopes.push("approvals_decide", "hiring");
  }
  if (reasons.has("policy_review")) scopes.push("policy");
  return scopes;
}

// A manager reviews and delegates, and an admin can pin any other member to read-only on its profile.
function isReadOnly(db: Database, member: MemberRow): boolean {
  return (
    directReportsOf(db, member.id).length > 0 ||
    profileOfMember(db, member.id)?.scope.readOnly === true
  );
}

export function runMember(
  db: Database,
  member: MemberRow,
  projectId: string | null,
  memoryIndex?: string,
  wakes?: WakeRow[],
): RunMember {
  return {
    memberId: member.id,
    orgId: member.orgId,
    scopes: scopesFor(db, member, wakes),
    ...(isReadOnly(db, member) ? { readOnly: true } : {}),
    ...(projectId === null ? {} : { projectId }),
    ...(memoryIndex === undefined ? {} : { memoryIndex }),
  };
}

export function fail(db: Database, ids: string[], err: unknown): void {
  const message = err instanceof Error ? err.message : String(err);
  setStatus(db, ids, "failed", { detail: { error: message } });
  appendEvent(db, { kind: "error", source: "heartbeat", body: `wake run failed: ${message}` });
}
