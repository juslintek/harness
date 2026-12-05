import type { Database } from "bun:sqlite";
import {
  type AuthorizationRow,
  activeSession,
  type DesktopFailure,
  type DesktopResult,
  immediate,
  liveApprovedDecisionBelongsTo,
  randomValue,
  type VerifiedDesktopStepUp,
  validOrigin,
} from "./desktop-repo-support";
import { sha256Hex } from "./sessions";

const APPROVAL_TTL_MS = 60 * 1000;
type Approval = { expiresAt: number; row: AuthorizationRow };
type ApprovalOutcome = DesktopFailure | Approval;

function proofMatches(
  row: AuthorizationRow,
  browserSessionId: string,
  proof: VerifiedDesktopStepUp | null,
  now: number,
): boolean {
  return Boolean(
    proof &&
      proof.requestId === row.id &&
      proof.origin === row.origin &&
      proof.browserSessionId === browserSessionId &&
      proof.targetSessionId === row.target_session_id &&
      proof.challengeId === row.challenge_id &&
      Number.isSafeInteger(proof.verifiedAt) &&
      proof.verifiedAt >= row.created_at &&
      proof.verifiedAt <= now,
  );
}

function verifyStepUp(
  db: Database,
  row: AuthorizationRow,
  browserSessionId: string,
  userId: string,
  proof: VerifiedDesktopStepUp | null,
  now: number,
): DesktopFailure | null {
  const target = row.target_session_id ? activeSession(db, row.target_session_id, now) : null;
  if (
    !target ||
    target.id === browserSessionId ||
    target.user_id !== userId ||
    row.browser_session_id !== browserSessionId ||
    !row.challenge_id
  )
    return "forbidden";
  if (!proofMatches(row, browserSessionId, proof, now)) return "invalid_input";
  const challengeStillLive = db
    .query<{ id: string }, [string]>("SELECT id FROM challenges WHERE id = ?")
    .get(row.challenge_id);
  return challengeStillLive ? "invalid_input" : null;
}

function approvePending(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  proof: VerifiedDesktopStepUp | null,
  code: string,
  now: number,
): ApprovalOutcome {
  const row = db
    .query<AuthorizationRow, [string, string, number]>(
      `SELECT * FROM desktop_authorizations
        WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?`,
    )
    .get(requestId, origin, now);
  if (!row)
    return liveApprovedDecisionBelongsTo(db, origin, requestId, browserSessionId, now)
      ? "conflict"
      : "unavailable";
  const browser = activeSession(db, browserSessionId, now);
  if (!browser) return "forbidden";
  const failure =
    row.purpose === "step_up"
      ? verifyStepUp(db, row, browser.id, browser.user_id, proof, now)
      : proof
        ? "invalid_input"
        : null;
  if (failure) return failure;
  const expiresAt = Math.min(row.expires_at, now + APPROVAL_TTL_MS);
  if (expiresAt <= now) return "unavailable";
  const updated = db
    .query(
      `UPDATE desktop_authorizations
          SET browser_session_id = ?, code_hash = ?, verified_at = ?, expires_at = ?, status = 'approved'
        WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?`,
    )
    .run(
      browser.id,
      sha256Hex(code),
      row.purpose === "step_up" ? (proof?.verifiedAt ?? null) : null,
      expiresAt,
      row.id,
      origin,
      now,
    );
  return updated.changes === 1 ? { row, expiresAt } : "conflict";
}

export function approveDesktopAuthorization(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  proof: VerifiedDesktopStepUp | null,
  now?: number,
): DesktopResult<{ code: string; state: string; callbackUri: string; expiresAt: number }> {
  if (!validOrigin(origin)) return { ok: false, error: "unavailable" };
  const code = randomValue();
  const result = immediate(db, () => {
    const transactionNow = now ?? Date.now();
    return approvePending(db, origin, requestId, browserSessionId, proof, code, transactionNow);
  });
  if (typeof result === "string") return { ok: false, error: result };
  return {
    ok: true,
    value: {
      code,
      state: result.row.state,
      callbackUri: result.row.callback_uri,
      expiresAt: result.expiresAt,
    },
  };
}
