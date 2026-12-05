import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { redeemDesktopAuthorization } from "./desktop-redeem-repo";
import { approveDesktopAuthorization, createDesktopAuthorization } from "./desktop-repo";
import { CALLBACK, createInput, ORIGIN, VERIFIER } from "./desktop-test-kit";
import { createSession } from "./sessions";
import { createUser } from "./users";

function redeemInput(db: ReturnType<typeof openDb>) {
  migrate(db, migrations);
  const now = Date.now();
  const userId = createUser(db, {
    email: "lock@example.com",
    name: "Lock Test",
    instanceAdmin: false,
  });
  const browser = createSession(db, userId, "recovery", "Browser", { now });
  const created = createDesktopAuthorization(db, ORIGIN, createInput(), {}, now);
  if (!created.ok) throw new Error("request was not created");
  const approved = approveDesktopAuthorization(
    db,
    ORIGIN,
    created.value.requestId,
    browser.id,
    null,
    now + 1,
  );
  if (!approved.ok) throw new Error("request was not approved");
  return {
    browserId: browser.id,
    requestId: created.value.requestId,
    input: {
      code: approved.value.code,
      codeVerifier: VERIFIER,
      state: approved.value.state,
      callbackUri: CALLBACK,
    },
  };
}

function pendingApproval(db: ReturnType<typeof openDb>) {
  migrate(db, migrations);
  const now = Date.now();
  const userId = createUser(db, {
    email: "approval-lock@example.com",
    name: "Approval Lock Test",
    instanceAdmin: false,
  });
  const browser = createSession(db, userId, "recovery", "Browser", { now });
  const created = createDesktopAuthorization(db, ORIGIN, createInput(), {}, now);
  if (!created.ok) throw new Error("request was not created");
  return { browserId: browser.id, requestId: created.value.requestId };
}

async function acquireLock(dbPath: string, browserId: string, readyPath: string) {
  const dbModule = new URL("../../db/db.ts", import.meta.url).href;
  const worker = `
    import { writeFileSync } from "node:fs";
    const { openDb } = await import(process.env.DB_MODULE);
    const db = openDb(process.env.DB_FILE);
    db.run("BEGIN IMMEDIATE");
    const expiresAt = Date.now() + 250;
    db.query("UPDATE sessions SET expires_at = ? WHERE id = ?").run(expiresAt, process.env.SESSION_ID);
    writeFileSync(process.env.READY_FILE, String(expiresAt));
    await Bun.sleep(700);
    db.run("COMMIT");
    db.close();
  `;
  const writer = Bun.spawn(["bun", "-e", worker], {
    env: {
      ...process.env,
      DB_FILE: dbPath,
      DB_MODULE: dbModule,
      READY_FILE: readyPath,
      SESSION_ID: browserId,
    },
    stdout: "pipe",
    stderr: "pipe",
  });
  try {
    const deadline = Date.now() + 5000;
    while (!existsSync(readyPath)) {
      if (writer.exitCode !== null) throw new Error("lock writer exited before acquiring the lock");
      if (Date.now() >= deadline) throw new Error("lock writer did not acquire the lock");
      await Bun.sleep(10);
    }
    return { writer, expiresAt: Number(readFileSync(readyPath, "utf8")) };
  } catch (error) {
    writer.kill();
    await writer.exited;
    throw error;
  }
}

test("redeem rechecks a browser session after waiting for the SQLite write lock", async () => {
  const dir = mkdtempSync(join(tmpdir(), "desktop-auth-lock-"));
  const dbPath = join(dir, "auth.db");
  const db = openDb(dbPath);
  let writer: ReturnType<typeof Bun.spawn> | undefined;
  try {
    const fixture = redeemInput(db);
    const lock = await acquireLock(dbPath, fixture.browserId, join(dir, "writer-ready"));
    writer = lock.writer;
    expect(Number.isSafeInteger(lock.expiresAt) && Date.now() < lock.expiresAt).toBe(true);
    expect(redeemDesktopAuthorization(db, ORIGIN, fixture.input, null, "Native").ok).toBe(false);
    expect(
      db.query("SELECT id FROM desktop_authorizations WHERE id = ?").get(fixture.requestId),
    ).toEqual({ id: fixture.requestId });
    expect(await writer.exited).toBe(0);
  } finally {
    if (writer && writer.exitCode === null) {
      writer.kill();
      await writer.exited;
    }
    db.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("approval rechecks a browser session after waiting for the SQLite write lock", async () => {
  const dir = mkdtempSync(join(tmpdir(), "desktop-auth-approval-lock-"));
  const dbPath = join(dir, "auth.db");
  const db = openDb(dbPath);
  let writer: ReturnType<typeof Bun.spawn> | undefined;
  try {
    const fixture = pendingApproval(db);
    const lock = await acquireLock(dbPath, fixture.browserId, join(dir, "writer-ready"));
    writer = lock.writer;
    expect(Number.isSafeInteger(lock.expiresAt) && Date.now() < lock.expiresAt).toBe(true);
    const approved = approveDesktopAuthorization(
      db,
      ORIGIN,
      fixture.requestId,
      fixture.browserId,
      null,
    );
    expect(approved.ok).toBe(false);
    if (!approved.ok) expect(approved.error).toBe("forbidden");
    expect(
      db
        .query("SELECT status, code_hash FROM desktop_authorizations WHERE id = ?")
        .get(fixture.requestId),
    ).toEqual({ status: "pending", code_hash: null });
    expect(await writer.exited).toBe(0);
  } finally {
    if (writer && writer.exitCode === null) {
      writer.kill();
      await writer.exited;
    }
    db.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
