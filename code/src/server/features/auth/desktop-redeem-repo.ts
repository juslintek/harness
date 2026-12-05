import type { Database } from "bun:sqlite";
import type { DesktopRedeemBody } from "../../../shared/desktop-auth";
import { safeEqual } from "./admin";
import {
  type AuthorizationRow,
  activeSession,
  callbackAllowed,
  type DesktopFailure,
  type DesktopResult,
  immediate,
  liveApprovedDecisionBelongsTo,
  pendingAuthorization,
  s256,
  validOrigin,
} from "./desktop-repo-support";
import { createSession, type SessionMethod, sha256Hex } from "./sessions";

type RedeemValue = { cookie: string | null; sessionId: string | null };

function denialFailure(
  db: Database,
  row: AuthorizationRow,
  browserSessionId: string,
  now: number,
): DesktopFailure | null {
  const browser = activeSession(db, browserSessionId, now);
  if (!browser) return "forbidden";
  if (row.purpose !== "step_up") return null;
  const target = row.target_session_id ? activeSession(db, row.target_session_id, now) : null;
  if (
    !target ||
    target.id === browser.id ||
    target.user_id !== browser.user_id ||
    (row.browser_session_id !== null && row.browser_session_id !== browser.id)
  ) {
    return "forbidden";
  }
  return null;
}

function approvedAuthorization(
  db: Database,
  input: DesktopRedeemBody,
  origin: string,
  challenge: string,
  now: number,
): AuthorizationRow | null {
  const row = db
    .query<AuthorizationRow, [string, string, number]>(
      `SELECT * FROM desktop_authorizations
      WHERE code_hash = ? AND origin = ? AND status = 'approved' AND expires_at > ?`,
    )
    .get(sha256Hex(input.code), origin, now);
  if (
    !row ||
    !safeEqual(row.state, input.state) ||
    row.callback_uri !== input.callbackUri ||
    !safeEqual(row.code_challenge, challenge)
  )
    return null;
  return row;
}

function redeemLogin(
  db: Database,
  browser: { user_id: string; method: SessionMethod },
  cookie: string | null,
  userAgent: string | null,
  now: number,
): DesktopResult<RedeemValue> {
  if (cookie !== null) return { ok: false, error: "existing_session" };
  const session = createSession(db, browser.user_id, browser.method, userAgent, {
    stepUpAt: null,
    now,
  });
  return { ok: true, value: { cookie: session.token, sessionId: session.id } };
}

function redeemStepUp(
  db: Database,
  row: AuthorizationRow,
  browser: { user_id: string; id: string },
  cookie: string | null,
  now: number,
  rollback: symbol,
): DesktopResult<RedeemValue> {
  const target = row.target_session_id ? activeSession(db, row.target_session_id, now) : null;
  if (
    cookie === null ||
    !target ||
    target.user_id !== browser.user_id ||
    target.id === browser.id
  ) {
    return { ok: false, error: "unavailable" };
  }
  if (!safeEqual(target.token_hash, sha256Hex(cookie)) || row.verified_at === null) {
    return { ok: false, error: "unavailable" };
  }
  const update = db
    .query(
      `UPDATE sessions SET step_up_at = CASE
        WHEN step_up_at IS NULL OR step_up_at < ? THEN ? ELSE step_up_at END
      WHERE id = ? AND token_hash = ? AND method != 'mobile' AND revoked_at IS NULL AND expires_at > ?`,
    )
    .run(row.verified_at, row.verified_at, target.id, sha256Hex(cookie), now);
  if (update.changes !== 1) throw rollback;
  return { ok: true, value: { cookie: null, sessionId: target.id } };
}

export function denyDesktopAuthorization(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  now?: number,
): DesktopResult<{ state: string; callbackUri: string }> {
  if (!validOrigin(origin)) return { ok: false, error: "unavailable" };
  return immediate(db, (): DesktopResult<{ state: string; callbackUri: string }> => {
    const transactionNow = now ?? Date.now();
    const row = pendingAuthorization(db, origin, requestId, transactionNow);
    if (!row)
      return liveApprovedDecisionBelongsTo(db, origin, requestId, browserSessionId, transactionNow)
        ? { ok: false, error: "conflict" }
        : { ok: false, error: "unavailable" };
    const failure = denialFailure(db, row, browserSessionId, transactionNow);
    if (failure) return { ok: false, error: failure };
    const deleted = db
      .query(
        `DELETE FROM desktop_authorizations
        WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?`,
      )
      .run(row.id, origin, transactionNow);
    if (deleted.changes !== 1) return { ok: false, error: "conflict" };
    return { ok: true, value: { state: row.state, callbackUri: row.callback_uri } };
  });
}

export function redeemDesktopAuthorization(
  db: Database,
  origin: string,
  input: DesktopRedeemBody,
  presentedNativeCookie: string | null,
  userAgent: string | null,
  now?: number,
): DesktopResult<{ cookie: string | null; sessionId: string | null }> {
  if (
    !validOrigin(origin) ||
    !callbackAllowed(origin, input.callbackUri) ||
    !/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(input.code) ||
    !/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(input.state) ||
    !/^[A-Za-z0-9._~-]{43,128}$/.test(input.codeVerifier)
  ) {
    return { ok: false, error: "invalid_input" };
  }
  const challenge = s256(input.codeVerifier);
  const rollback = Symbol("invalid desktop grant");
  try {
    return immediate(db, (): DesktopResult<{ cookie: string | null; sessionId: string | null }> => {
      const transactionNow = now ?? Date.now();
      const row = approvedAuthorization(db, input, origin, challenge, transactionNow);
      if (!row) return { ok: false, error: "unavailable" };
      const browser = row.browser_session_id
        ? activeSession(db, row.browser_session_id, transactionNow)
        : null;
      if (!browser) return { ok: false, error: "unavailable" };
      const redemption =
        row.purpose === "login"
          ? redeemLogin(db, browser, presentedNativeCookie, userAgent, transactionNow)
          : redeemStepUp(db, row, browser, presentedNativeCookie, transactionNow, rollback);
      if (!redemption.ok) return redemption;
      const consume = db
        .query(
          `DELETE FROM desktop_authorizations
          WHERE id = ? AND origin = ? AND status = 'approved' AND expires_at > ?`,
        )
        .run(row.id, origin, transactionNow);
      if (consume.changes !== 1) throw rollback;
      return redemption;
    });
  } catch (error) {
    if (error === rollback) return { ok: false, error: "unavailable" };
    throw error;
  }
}
