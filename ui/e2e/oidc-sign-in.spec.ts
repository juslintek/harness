import { spawn } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:http";
import { createInterface } from "node:readline";
import { type Page, request } from "@playwright/test";
import { enroll, expect, test } from "./fixtures";
import type { Stack } from "./stack";

test.use({ trace: "off" });

const email = "browser-oidc@example.test";
const providerId = "local-idp";
const startPath = `/api/auth/oidc/${providerId}/start`;

async function withFakeProvider(stack: Stack, run: (issuer: URL) => Promise<void>): Promise<void> {
  const script = `
    import { createOidcFake } from "./src/server/test-support/oidc-fake";
    const fake = createOidcFake();
    fake.claims = { email: ${JSON.stringify(email)} };
    console.log(JSON.stringify({ issuer: fake.issuer, clientId: fake.clientId }));
  `;
  const child = spawn("bun", ["-e", script], {
    cwd: new URL("../../code/", import.meta.url),
    stdio: ["ignore", "pipe", "inherit"],
  });
  const lines = createInterface({ input: child.stdout });
  const closed = once(child, "close");
  try {
    const [line] = await Promise.race([
      once(lines, "line"),
      closed.then(() => {
        throw new Error("The disposable OIDC provider exited before startup");
      }),
    ]);
    const provider = JSON.parse(line) as { issuer: string; clientId: string };
    for (const [id, name, enabled] of [
      [providerId, "Local identity provider", 1],
      ["disabled-idp", "Disabled identity provider", 0],
    ] as const) {
      stack.sql(
        `INSERT INTO oidc_providers (id, name, issuer, client_id, enabled, created_at)
         VALUES (?, ?, ?, ?, ?, ?)`,
        id,
        name,
        provider.issuer,
        provider.clientId,
        enabled,
        Date.now(),
      );
    }
    await run(new URL(provider.issuer));
  } finally {
    lines.close();
    child.kill();
    await closed;
  }
}

async function createDesktopRequest(
  page: Page,
  purpose: "login" | "step_up",
  origin: string,
  callbackUri: string,
): Promise<{ requestId: string; authorizationUrl: string; verifier: string; state: string }> {
  const randomValue = () => randomBytes(32).toString("base64url");
  const verifier = randomValue();
  const state = randomValue();
  const response = await page.request.post("/api/auth/desktop/requests", {
    headers: { origin },
    data: {
      purpose,
      codeChallengeMethod: "S256",
      codeChallenge: createHash("sha256").update(verifier).digest("base64url"),
      state,
      callbackUri,
    },
  });
  expect(response.status()).toBe(201);
  const created = (await response.json()) as { requestId: string; authorizationUrl: string };
  return { ...created, verifier, state };
}

async function redeemDesktopLogin(
  origin: string,
  callbackUri: string,
  page: Page,
  login: { verifier: string; state: string },
): Promise<void> {
  const arrive = page.waitForURL((url) => `${url.origin}${url.pathname}` === callbackUri);
  await page.getByRole("button", { name: "Approve sign-in" }).click();
  await arrive;
  const callback = new URL(page.url());
  const state = callback.searchParams.get("state");
  const code = callback.searchParams.get("code");
  expect(state).toBe(login.state);
  expect(code).toBeTruthy();
  const desktop = await request.newContext({ baseURL: origin });
  try {
    const redeemed = await desktop.post("/api/auth/desktop/redeem", {
      headers: { origin },
      data: { code, state, codeVerifier: login.verifier, callbackUri },
    });
    expect(redeemed.status()).toBe(200);
    const identity = await desktop.get("/api/auth/me");
    expect(await identity.json()).toMatchObject({ user: { email } });
  } finally {
    await desktop.dispose();
  }
}

test("configured OIDC sign-in returns to desktop and leaves step-up to passkeys", async ({
  page,
  stack,
}) => {
  const origin = new URL(stack.url).origin;
  await enroll(page, stack.enrollmentCode(email, "OIDC browser user"), email, "OIDC browser user");
  stack.makeInstanceAdmin(email);

  const loopback = createServer((_, res) => res.end("Returned to desktop"));
  loopback.listen(0, "127.0.0.1");
  try {
    await once(loopback, "listening");
    const address = loopback.address();
    if (!address || typeof address === "string") throw new Error("Missing callback listener");
    const callbackUri = `http://127.0.0.1:${address.port}/desktop/callback`;
    await withFakeProvider(stack, async (issuer) => {
      await page.reload();
      const provider = page.getByRole("link", { name: "Sign in with Local identity provider" });
      await expect(provider).toHaveAttribute("href", startPath);
      await expect(
        page.getByRole("link", { name: "Sign in with Disabled identity provider" }),
      ).toHaveCount(0);

      const login = await createDesktopRequest(page, "login", origin, callbackUri);
      await page.goto(login.authorizationUrl);
      const resumePath = `${startPath}?desktopRequestId=${login.requestId}`;
      await expect(provider).toHaveAttribute("href", resumePath);
      const authorize = page.waitForRequest(
        (req) =>
          new URL(req.url()).origin === issuer.origin &&
          new URL(req.url()).pathname === "/authorize",
      );
      const callback = page.waitForResponse(
        (res) =>
          new URL(res.url()).origin === origin &&
          new URL(res.url()).pathname === "/api/auth/oidc/callback",
      );
      await provider.click();
      expect((await authorize).isNavigationRequest()).toBe(true);
      expect((await callback).status()).toBe(302);
      await expect(page).toHaveURL(login.authorizationUrl);
      await expect(page.getByRole("heading", { name: "Authorize desktop app" })).toBeVisible();
      await expect(page.getByText(email)).toBeVisible();
      await expect(page.getByRole("button", { name: "Approve sign-in" })).toBeVisible();
      await expect(provider).toHaveAttribute("href", resumePath);

      const protectedRoute = await page.request.get("/api/auth/oidc/providers");
      expect(protectedRoute.status()).toBe(403);
      expect(await protectedRoute.json()).toMatchObject({ error: "step_up_required" });

      await redeemDesktopLogin(origin, callbackUri, page, login);
      const stepUp = await createDesktopRequest(page, "step_up", origin, callbackUri);
      await page.goto(stepUp.authorizationUrl);
      await expect(page.getByRole("button", { name: "Approve with passkey" })).toBeVisible();
      await expect(provider).toHaveCount(0);
      await page.context().clearCookies();
      const description = page.waitForResponse(
        (res) => new URL(res.url()).pathname === `/api/auth/desktop/requests/${stepUp.requestId}`,
      );
      await page.reload();
      await expect(page).toHaveURL(/#\/login$/);
      expect(await (await description).json()).toMatchObject({ purpose: "step_up" });
      await expect(provider).toHaveCount(0);
    });
  } finally {
    await new Promise<void>((resolve) => loopback.close(() => resolve()));
  }
});
