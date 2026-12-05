import type { Database } from "bun:sqlite";
import {
  type AuthorizationRow,
  activeSession,
  type DesktopFailure,
  type DesktopResult,
  immediate,
  pendingAuthorization,
  validOrigin,
} from "./desktop-repo-support";

function bindPendingChallenge(
  db: Database,
  row: AuthorizationRow,
  browserSessionId: string,
  challengeId: string,
  now: number,
): DesktopFailure | null {
  if (
    row.purpose !== "step_up" ||
    (row.browser_session_id !== null && row.browser_session_id !== browserSessionId)
  ) {
    return "forbidden";
  }
  const browser = activeSession(db, browserSessionId, now);
  const target = row.target_session_id ? activeSession(db, row.target_session_id, now) : null;
  const challenge = db
    .query<{ user_id: string }, [string, number]>(
      "SELECT user_id FROM challenges WHERE id = ? AND purpose = 'step_up' AND expires_at > ?",
    )
    .get(challengeId, now);
  if (!browser || !target || browser.id === target.id || browser.user_id !== target.user_id)
    return "forbidden";
  if (!challenge || challenge.user_id !== target.user_id) return "invalid_input";
  const update = db
    .query(
      `UPDATE desktop_authorizations
      SET challenge_id = ?, browser_session_id = COALESCE(browser_session_id, ?)
      WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?
        AND (browser_session_id IS NULL OR browser_session_id = ?)
        AND NOT EXISTS (
          SELECT 1 FROM desktop_authorizations WHERE challenge_id = ? AND id != ?
        )`,
    )
    .run(challengeId, browser.id, row.id, row.origin, now, browser.id, challengeId, row.id);
  return update.changes === 1 ? null : "conflict";
}

export function bindDesktopChallenge(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  challengeId: string,
  now?: number,
): DesktopResult<null> {
  if (!validOrigin(origin)) return { ok: false, error: "unavailable" };
  const result = immediate(db, (): DesktopFailure | null => {
    const transactionNow = now ?? Date.now();
    const row = pendingAuthorization(db, origin, requestId, transactionNow);
    return row
      ? bindPendingChallenge(db, row, browserSessionId, challengeId, transactionNow)
      : "unavailable";
  });
  return result ? { ok: false, error: result } : { ok: true, value: null };
}
