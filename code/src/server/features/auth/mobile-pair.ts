import type { Database } from "bun:sqlite";
import { insertPairCode } from "./mobile-devices";

const FIVE_MIN_MS = 5 * 60 * 1000;

export function createMobilePairCode(
  db: Database,
  userId: string,
  origin: string,
): { code: string; expiresAt: number; uri: string } {
  const code = Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
  const expiresAt = insertPairCode(db, userId, code, FIVE_MIN_MS);
  const uri = `harness://pair?origin=${encodeURIComponent(origin)}&code=${encodeURIComponent(code)}`;
  return { code, expiresAt, uri };
}
