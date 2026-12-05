import { expect, test } from "bun:test";
import { createApp } from "../../http";
import { createInput, ORIGIN, setup, VERIFIER } from "./desktop-test-kit";
import { createSession } from "./sessions";

function apiFixture() {
  const state = setup();
  const app = createApp({
    db: state.db,
    home: "/unused",
    port: 4173,
    rp: { id: "localhost", name: "Harness", origin: ORIGIN },
    instanceId: "desktop-boundary-test",
    version: "test",
    runDeps: { home: "/unused", port: 4173, resolveSpec: () => null },
  });
  return { ...state, app };
}

function fixture() {
  return apiFixture().app;
}

const base = "/api/auth/desktop";
const id = `${"a".repeat(42)}A`;
const headers = { host: "localhost:4173", "content-type": "application/json" };

function secure(response: Response) {
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(response.headers.get("referrer-policy")).toBe("no-referrer");
}

test("every desktop POST rejects wrong origins and every authorization header", async () => {
  const app = fixture();
  for (const path of [
    "/requests",
    "/redeem",
    `/requests/${id}/passkey-options`,
    `/requests/${id}/approve`,
    `/requests/${id}/deny`,
  ]) {
    for (const extra of [
      { origin: "http://localhost:9999" },
      { origin: ORIGIN, authorization: "" },
      { origin: ORIGIN, authorization: "Bearer hmob_invalid" },
    ]) {
      const response = await app.request(base + path, {
        method: "POST",
        headers: { ...headers, ...extra },
        body: "{}",
      });
      expect(response.status).toBe(403);
      expect(await response.json()).toEqual({ error: "forbidden" });
      secure(response);
    }
  }
});

test("login creation rejects even an empty or invalid session cookie", async () => {
  const app = fixture();
  for (const cookie of ["harness_session=", "harness_session=invalid"]) {
    const response = await app.request(`${base}/requests`, {
      method: "POST",
      headers: { ...headers, origin: ORIGIN, cookie },
      body: JSON.stringify(createInput()),
    });
    expect(response.status).toBe(403);
    secure(response);
  }
});

test("description, create and redeem use independent limits", async () => {
  const app = fixture();
  for (let i = 0; i < 30; i++) {
    const response = await app.request(`${base}/requests/${id}`, { headers });
    expect(response.status).toBe(404);
  }
  const description = await app.request(`${base}/requests/${id}`, { headers });
  expect(description.status).toBe(429);
  secure(description);
  for (const path of ["/requests", "/redeem"]) {
    for (let i = 0; i < 10; i++) {
      const response = await app.request(base + path, {
        method: "POST",
        headers: { ...headers, origin: ORIGIN },
        body: "{}",
      });
      expect(response.status).toBe(400);
    }
    const limited = await app.request(base + path, {
      method: "POST",
      headers: { ...headers, origin: ORIGIN },
      body: "{}",
    });
    expect(limited.status).toBe(429);
    expect(await limited.json()).toEqual({ error: "rate_limited" });
    expect(limited.headers.get("retry-after")).toBeTruthy();
    secure(limited);
  }
});

test("only the bound browser sees a conflict for a repeated decision", async () => {
  const x = apiFixture();
  const originHeaders = { ...headers, origin: ORIGIN };
  const created = await x.app.request(`${base}/requests`, {
    method: "POST",
    headers: originHeaders,
    body: JSON.stringify(createInput()),
  });
  const request = (await created.json()) as { requestId: string };
  const browserHeaders = { ...originHeaders, cookie: `harness_session=${x.browser.token}` };
  const approved = await x.app.request(`${base}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: browserHeaders,
    body: "{}",
  });
  const returnUrl = new URL(approved.headers.get("location") ?? "");

  for (const action of ["approve", "deny"]) {
    const repeated = await x.app.request(`${base}/requests/${request.requestId}/${action}`, {
      method: "POST",
      headers: browserHeaders,
      body: "{}",
    });
    expect(repeated.status).toBe(409);
    expect(await repeated.json()).toEqual({ error: "conflict" });
    const otherBrowser = createSession(x.db, x.userId, "recovery", "Other browser");
    const privateResponse = await x.app.request(`${base}/requests/${request.requestId}/${action}`, {
      method: "POST",
      headers: { ...originHeaders, cookie: `harness_session=${otherBrowser.token}` },
      body: "{}",
    });
    expect(privateResponse.status).toBe(404);
    expect(await privateResponse.json()).toEqual({ error: "not_found" });
  }

  const redeemed = await x.app.request(`${base}/redeem`, {
    method: "POST",
    headers: originHeaders,
    body: JSON.stringify({
      code: returnUrl.searchParams.get("code"),
      codeVerifier: VERIFIER,
      state: returnUrl.searchParams.get("state"),
      callbackUri: "http://127.0.0.1:49152/desktop/callback",
    }),
  });
  expect(redeemed.status).toBe(200);
  const consumed = await x.app.request(`${base}/requests/${request.requestId}/approve`, {
    method: "POST",
    headers: browserHeaders,
    body: "{}",
  });
  expect(consumed.status).toBe(404);
});
