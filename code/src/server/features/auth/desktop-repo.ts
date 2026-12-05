import type { Database } from "bun:sqlite";
import type { DesktopCreateBody, DesktopPurpose } from "../../../shared/desktop-auth";
import { safeEqual } from "./admin";
import { approveDesktopAuthorization as approveAuthorization } from "./desktop-repo-approve";
import {
  bindDesktopChallenge as bindChallenge,
  captureDesktopStepUpBinding as captureStepUpBinding,
} from "./desktop-repo-challenges";
import {
  activeSession,
  callbackAllowed,
  type DesktopFailure,
  type DesktopInitiator,
  type DesktopResult,
  immediate,
  liveApprovedDecisionBelongsTo,
  pruneExpired,
  randomValue,
  validOrigin,
} from "./desktop-repo-support";
import { sha256Hex } from "./sessions";

export const approveDesktopAuthorization: typeof approveAuthorization = approveAuthorization;
export const captureDesktopStepUpBinding: typeof captureStepUpBinding = captureStepUpBinding;

const REQUEST_TTL_MS = 5 * 60 * 1000;
const MAX_ACTIVE_REQUESTS = 1000;

function validStepUpInitiator(db: Database, initiator: DesktopInitiator, now: number): boolean {
  const target = activeSession(db, initiator.targetSessionId as string, now);
  return Boolean(
    target && safeEqual(target.token_hash, sha256Hex(initiator.nativeCookie as string)),
  );
}

function createPendingAuthorization(
  db: Database,
  origin: string,
  input: DesktopCreateBody,
  initiator: DesktopInitiator,
  requestId: string,
  now: number | undefined,
): { error: DesktopFailure; expiresAt?: never } | { error?: never; expiresAt: number } {
  return immediate(db, () => {
    const transactionNow = now ?? Date.now();
    const expiresAt = transactionNow + REQUEST_TTL_MS;
    pruneExpired(db, transactionNow);
    const count =
      db.query<{ count: number }, []>("SELECT count(*) AS count FROM desktop_authorizations").get()
        ?.count ?? 0;
    if (count >= MAX_ACTIVE_REQUESTS) return { error: "capacity" };
    if (input.purpose === "step_up" && !validStepUpInitiator(db, initiator, transactionNow)) {
      return { error: "forbidden" };
    }
    db.query(
      `INSERT INTO desktop_authorizations
        (id, origin, purpose, callback_uri, state, code_challenge, target_session_id,
         browser_session_id, created_at, expires_at, status)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending')`,
    ).run(
      requestId,
      origin,
      input.purpose,
      input.callbackUri,
      input.state,
      input.codeChallenge,
      initiator.targetSessionId ?? null,
      null,
      transactionNow,
      expiresAt,
    );
    return { expiresAt };
  });
}

export function pruneDesktopAuthorizations(db: Database, now?: number): number {
  return immediate(db, () => pruneExpired(db, now ?? Date.now()));
}

export function desktopDecisionPurpose(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  now?: number,
): DesktopPurpose | "conflict" | null {
  if (!validOrigin(origin)) return null;
  return immediate(db, () => {
    const transactionNow = now ?? Date.now();
    const pending = db
      .query<{ purpose: DesktopPurpose }, [string, string, number]>(
        `SELECT purpose FROM desktop_authorizations
        WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?`,
      )
      .get(requestId, origin, transactionNow);
    if (pending) return pending.purpose;
    return liveApprovedDecisionBelongsTo(db, origin, requestId, browserSessionId, transactionNow)
      ? "conflict"
      : null;
  });
}

export function createDesktopAuthorization(
  db: Database,
  origin: string,
  input: DesktopCreateBody,
  initiator: DesktopInitiator,
  now?: number,
): DesktopResult<{ requestId: string; authorizationUrl: string; expiresAt: number }> {
  if (
    !validOrigin(origin) ||
    !callbackAllowed(origin, input.callbackUri) ||
    !/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(input.state) ||
    !/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(input.codeChallenge)
  ) {
    return { ok: false, error: "invalid_input" };
  }
  if (
    input.purpose === "login" &&
    (initiator.nativeCookie !== undefined || initiator.targetSessionId)
  ) {
    return { ok: false, error: "existing_session" };
  }
  if (
    input.purpose === "step_up" &&
    (initiator.nativeCookie === undefined || !initiator.targetSessionId)
  ) {
    return { ok: false, error: "invalid_input" };
  }
  const requestId = randomValue();
  const outcome = createPendingAuthorization(db, origin, input, initiator, requestId, now);
  if (outcome.error) return { ok: false, error: outcome.error };
  return {
    ok: true,
    value: {
      requestId,
      authorizationUrl: `${origin}/#/desktop/authorize/${requestId}`,
      expiresAt: outcome.expiresAt,
    },
  };
}

export function pendingDesktopDescription(
  db: Database,
  origin: string,
  requestId: string,
  now?: number,
): { purpose: DesktopPurpose; expiresAt: number } | null {
  if (!validOrigin(origin) || !/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/.test(requestId)) return null;
  const queryNow = now ?? Date.now();
  const row = db
    .query<{ purpose: DesktopPurpose; expires_at: number }, [string, string, number]>(
      `SELECT purpose, expires_at FROM desktop_authorizations
        WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?`,
    )
    .get(requestId, origin, queryNow);
  return row ? { purpose: row.purpose, expiresAt: row.expires_at } : null;
}

export function bindDesktopChallenge(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  challengeId: string,
  now?: number,
): DesktopResult<null> {
  return bindChallenge(db, origin, requestId, browserSessionId, challengeId, now);
}
