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
  if (!challenge) return "invalid_input";
  if (challenge.user_id !== target.user_id) return "forbidden";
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

export interface DesktopStepUpBinding {
  requestId: string;
  origin: string;
  browserSessionId: string;
  targetSessionId: string;
  challengeId: string;
  userId: string;
}

export function captureDesktopStepUpBinding(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  now?: number,
): DesktopResult<DesktopStepUpBinding> {
  if (!validOrigin(origin)) return { ok: false, error: "unavailable" };
  return immediate(db, (): DesktopResult<DesktopStepUpBinding> => {
    const transactionNow = now ?? Date.now();
    const row = pendingAuthorization(db, origin, requestId, transactionNow);
    if (!row) return { ok: false, error: "unavailable" };
    if (row.purpose !== "step_up" || !row.target_session_id || !row.challenge_id) {
      return { ok: false, error: "invalid_input" };
    }
    const browser = activeSession(db, browserSessionId, transactionNow);
    const target = activeSession(db, row.target_session_id, transactionNow);
    if (
      !browser ||
      !target ||
      browser.id === target.id ||
      browser.user_id !== target.user_id ||
      row.browser_session_id !== browser.id
    ) {
      return { ok: false, error: "forbidden" };
    }
    return {
      ok: true,
      value: {
        requestId: row.id,
        origin: row.origin,
        browserSessionId: browser.id,
        targetSessionId: target.id,
        challengeId: row.challenge_id,
        userId: target.user_id,
      },
    };
  });
}
