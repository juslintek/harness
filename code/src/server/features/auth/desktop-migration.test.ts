import { expect, test } from "bun:test";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { CALLBACK, CHALLENGE, ORIGIN, stateValue } from "./desktop-test-kit";
import { createSession } from "./sessions";
import { createUser } from "./users";

function migrateFrom43() {
  const db = openDb(":memory:");
  migrate(db, migrations.slice(0, 43));
  expect(db.query<{ user_version: number }, []>("PRAGMA user_version").get()?.user_version).toBe(
    43,
  );
  migrate(db, migrations.slice(0, 44));
  expect(db.query<{ user_version: number }, []>("PRAGMA user_version").get()?.user_version).toBe(
    44,
  );
  return db;
}

function migrationRows(db: ReturnType<typeof openDb>) {
  const userId = createUser(db, {
    email: "migration@example.com",
    name: "Migration",
    instanceAdmin: false,
  });
  const browser = createSession(db, userId, "passkey", null, { now: 1 });
  const target = createSession(db, userId, "passkey", null, { now: 1 });
  const request = {
    id: stateValue(),
    origin: ORIGIN,
    purpose: "login",
    callback_uri: CALLBACK,
    state: stateValue("b"),
    code_challenge: CHALLENGE,
    target_session_id: null,
    browser_session_id: null,
    challenge_id: null,
    code_hash: null,
    verified_at: null,
    created_at: 1,
    expires_at: 2,
    status: "pending",
  };
  const insert = db.query(`INSERT INTO desktop_authorizations
    (id, origin, purpose, callback_uri, state, code_challenge, target_session_id,
     browser_session_id, challenge_id, code_hash, verified_at, created_at, expires_at, status)
    VALUES ($id, $origin, $purpose, $callback_uri, $state, $code_challenge, $target_session_id,
     $browser_session_id, $challenge_id, $code_hash, $verified_at, $created_at, $expires_at, $status)`);
  return { browser, target, request, insert };
}

test("migration 044 upgrades schema 043", () => {
  const db = migrateFrom43();
  expect(db.query<{ user_version: number }, []>("PRAGMA user_version").get()?.user_version).toBe(
    44,
  );
});

test("migration 044 rejects malformed protocol state", () => {
  const db = migrateFrom43();
  const { browser, target, request, insert } = migrationRows(db);
  expect(() => db.run("INSERT INTO desktop_authorizations VALUES ('bad')")).toThrow();
  for (const invalid of [
    { ...request, id: "!".repeat(43) },
    { ...request, id: `${"a".repeat(42)}B` },
    { ...request, state: "x".repeat(42) },
    { ...request, state: `${"a".repeat(42)}B` },
    { ...request, code_challenge: "x".repeat(44) },
    { ...request, code_challenge: `${"a".repeat(42)}B` },
    {
      ...request,
      purpose: "step_up",
      target_session_id: target.id,
      status: "approved",
      browser_session_id: browser.id,
      code_hash: "f".repeat(64),
      verified_at: 1,
    },
  ])
    expect(() => insert.run(invalid)).toThrow();
  const invalidHash = {
    ...request,
    status: "approved",
    browser_session_id: browser.id,
    code_hash: "G".repeat(64),
  };
  expect(() => insert.run(invalidHash)).toThrow();
  expect(() =>
    insert.run({
      ...request,
      id: stateValue("e"),
      purpose: "step_up",
      target_session_id: target.id,
      status: "approved",
      browser_session_id: browser.id,
      code_hash: "f".repeat(64),
      challenge_id: "challenge",
      verified_at: 0,
    }),
  ).toThrow();
});
