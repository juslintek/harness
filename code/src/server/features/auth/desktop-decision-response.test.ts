import { expect, test } from "bun:test";
import { migrate, openDb } from "../../db/db";
import { migrations } from "../../db/migrations";
import { createApp } from "../../http";
import { createSession } from "./api";
import { createInput, ORIGIN } from "./desktop-test-kit";
import { createUser } from "./users";

const desktopPath = "/api/auth/desktop";

function fixture() {
  const db = openDb(":memory:");
  migrate(db, migrations);
  const origin = ORIGIN;
  const app = createApp({
    db,
    home: "/unused",
    port: 4173,
    rp: { id: "localhost", name: "Harness", origin },
    instanceId: "desktop-decision-test",
    version: "test",
    runDeps: { home: "/unused", port: 4173, resolveSpec: () => null },
  });
  const userId = createUser(db, {
    email: "decision@example.test",
    name: "Decision",
    instanceAdmin: false,
  });
  const browser = createSession(db, userId, "email", "Browser");
  return { app, browser, origin };
}

test("desktop decisions return the same callback fields as JSON or redirect", async () => {
  const { app, browser, origin } = fixture();
  const decisions: URL[] = [];
  for (const [action, accept] of [
    ["approve", "application/json"],
    ["approve", undefined],
    ["deny", "application/json"],
    ["deny", undefined],
  ] as const) {
    const created = await app.request(`${desktopPath}/requests`, {
      method: "POST",
      headers: { host: new URL(origin).host, origin, "content-type": "application/json" },
      body: JSON.stringify(createInput()),
    });
    const { requestId } = (await created.json()) as { requestId: string };
    const response = await app.request(`${desktopPath}/requests/${requestId}/${action}`, {
      method: "POST",
      headers: {
        host: new URL(origin).host,
        cookie: `harness_session=${browser.token}`,
        origin,
        "content-type": "application/json",
        ...(accept ? { accept } : {}),
        ...(accept ? { "x-harness-browser-session": browser.id } : {}),
      },
      body: "{}",
    });
    expect(response.status).toBe(accept ? 200 : 302);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    expect(response.headers.get("vary")).toBe("Accept");
    const redirect = accept
      ? ((await response.json()) as { redirect: string }).redirect
      : response.headers.get("location");
    decisions.push(new URL(redirect ?? ""));
  }
  expect([...(decisions[0]?.searchParams.keys() ?? [])].sort()).toEqual(["code", "state"]);
  expect(decisions[1]?.searchParams.get("code")).toMatch(/^[A-Za-z0-9_-]{43}$/);
  expect(decisions[1]?.searchParams.get("state")).toBe(decisions[0]?.searchParams.get("state"));
  expect([...(decisions[2]?.searchParams.keys() ?? [])].sort()).toEqual(["error", "state"]);
  expect(decisions[2]?.searchParams.get("error")).toBe("access_denied");
  expect(decisions[3]?.searchParams.get("state")).toBe(decisions[2]?.searchParams.get("state"));
});
