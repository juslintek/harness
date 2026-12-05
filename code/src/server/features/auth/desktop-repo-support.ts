import type { Database } from "bun:sqlite";
import type { DesktopPurpose } from "../../../shared/desktop-auth";
import type { SessionMethod } from "./sessions";

export type DesktopFailure =
  | "invalid_input"
  | "existing_session"
  | "forbidden"
  | "unavailable"
  | "conflict"
  | "capacity";

export type DesktopResult<T> = { ok: true; value: T } | { ok: false; error: DesktopFailure };

export interface DesktopInitiator {
  targetSessionId?: string;
  nativeCookie?: string;
}

export interface VerifiedDesktopStepUp {
  requestId: string;
  origin: string;
  browserSessionId: string;
  targetSessionId: string;
  challengeId: string;
  verifiedAt: number;
}

export interface AuthorizationRow {
  id: string;
  origin: string;
  purpose: DesktopPurpose;
  callback_uri: string;
  state: string;
  code_challenge: string;
  target_session_id: string | null;
  browser_session_id: string | null;
  challenge_id: string | null;
  code_hash: string | null;
  verified_at: number | null;
  created_at: number;
  expires_at: number;
  status: "pending" | "approved";
}

interface ApprovedDecisionRow {
  purpose: DesktopPurpose;
  target_session_id: string | null;
  browser_session_id: string | null;
}

export interface LiveSession {
  id: string;
  user_id: string;
  method: SessionMethod;
  token_hash: string;
}

export function randomValue(): string {
  return Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
}

export function s256(value: string): string {
  return new Bun.CryptoHasher("sha256").update(value, "ascii").digest("base64url");
}

export function validOrigin(origin: string): boolean {
  try {
    const url = new URL(origin);
    return (
      url.origin === origin &&
      !url.username &&
      !url.password &&
      !url.search &&
      !url.hash &&
      (url.protocol === "https:" || (url.protocol === "http:" && url.hostname === "localhost"))
    );
  } catch {
    return false;
  }
}

export function callbackAllowed(origin: string, callbackUri: string): boolean {
  const callback = /^http:\/\/(127\.0\.0\.1|\[::1\]):([0-9]+)\/desktop\/callback$/.exec(
    callbackUri,
  );
  if (!callback?.[1] || !callback[2]) return false;
  const port = Number(callback[2]);
  if (String(port) !== callback[2] || port < 1024 || port > 65535) return false;
  return new URL(origin).hostname !== callback[1];
}

export function activeSession(db: Database, id: string, now: number): LiveSession | null {
  return (
    db
      .query<LiveSession, [string, number]>(
        `SELECT id, user_id, method, token_hash FROM sessions
          WHERE id = ? AND method != 'mobile' AND revoked_at IS NULL AND expires_at > ?`,
      )
      .get(id, now) ?? null
  );
}

export function liveApprovedDecisionBelongsTo(
  db: Database,
  origin: string,
  requestId: string,
  browserSessionId: string,
  now: number,
): boolean {
  const row = db
    .query<ApprovedDecisionRow, [string, string, number]>(
      `SELECT purpose, target_session_id, browser_session_id FROM desktop_authorizations
        WHERE id = ? AND origin = ? AND status = 'approved' AND expires_at > ?`,
    )
    .get(requestId, origin, now);
  if (!row || row.browser_session_id !== browserSessionId) return false;
  const browser = activeSession(db, browserSessionId, now);
  if (!browser) return false;
  if (row.purpose === "login") return true;
  const target = row.target_session_id ? activeSession(db, row.target_session_id, now) : null;
  return Boolean(target && target.id !== browser.id && target.user_id === browser.user_id);
}

export function pendingAuthorization(
  db: Database,
  origin: string,
  requestId: string,
  now: number,
): AuthorizationRow | null {
  return (
    db
      .query<AuthorizationRow, [string, string, number]>(
        `SELECT * FROM desktop_authorizations
        WHERE id = ? AND origin = ? AND status = 'pending' AND expires_at > ?`,
      )
      .get(requestId, origin, now) ?? null
  );
}

export function pruneExpired(db: Database, now: number): number {
  return db.query("DELETE FROM desktop_authorizations WHERE expires_at <= ?").run(now).changes;
}

export function immediate<T>(db: Database, fn: () => T): T {
  return db.transaction(fn).immediate();
}
