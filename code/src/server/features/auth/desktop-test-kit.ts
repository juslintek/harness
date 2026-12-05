import type { DesktopCreateBody } from "../../../shared/desktop-auth";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { createSession } from "./sessions";
import { createUser } from "./users";

export const ORIGIN = "http://localhost:4173";
export const CALLBACK = "http://127.0.0.1:49152/desktop/callback";
export const VERIFIER = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ012";
export const CHALLENGE: string = new Bun.CryptoHasher("sha256")
  .update(VERIFIER, "ascii")
  .digest("base64url");

export function stateValue(character = "a"): string {
  return `${character.repeat(42)}A`;
}

export function setup(): {
  db: ReturnType<typeof openDb>;
  userId: string;
  browser: ReturnType<typeof createSession>;
} {
  const db = openDb(":memory:");
  migrate(db, migrations);
  const userId = createUser(db, { email: "a@example.com", name: "Ada", instanceAdmin: false });
  const browser = createSession(db, userId, "recovery", "Browser");
  return { db, userId, browser };
}

export function createInput(overrides: Partial<DesktopCreateBody> = {}): DesktopCreateBody {
  return {
    purpose: "login" as const,
    codeChallengeMethod: "S256" as const,
    codeChallenge: CHALLENGE,
    state: stateValue(),
    callbackUri: CALLBACK,
    ...overrides,
  };
}
