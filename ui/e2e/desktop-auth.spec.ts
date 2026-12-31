import { createHash, randomBytes, randomUUID } from "node:crypto";
import { createServer, type Server } from "node:http";
import { type Request, request } from "@playwright/test";
import { enroll, expect, signIn, test } from "./fixtures";

test.use({ trace: "off" });

test("a fresh bare-root visit loads the signed-out account and shows sign-in", async ({ page }) => {
  let accountReads = 0;
  await page.addInitScript(() => {
    Object.defineProperty(window, "__desktopInitialHash", { value: location.hash });
  });
  page.on("request", (request) => {
    if (new URL(request.url()).pathname === "/api/auth/me") accountReads += 1;
  });
  const accountResponse = page.waitForResponse(
    (response) => new URL(response.url()).pathname === "/api/auth/me" && response.status() === 401,
  );

  await page.goto("/");

  expect(
    await page.evaluate(
      () => (window as Window & { __desktopInitialHash?: string }).__desktopInitialHash,
    ),
  ).toBe("");
  expect(new URL((await accountResponse).url()).pathname).toBe("/api/auth/me");
  await expect(page.getByRole("button", { name: "Sign in with a passkey" })).toBeVisible();
  expect(accountReads).toBe(1);
});

async function observeMeJsonProcessing(page: import("@playwright/test").Page): Promise<void> {
  const install = (): void => {
    Object.defineProperty(window, "__desktopMeJsonProcessed", {
      configurable: true,
      value: 0,
      writable: true,
    });
    const originalFetch = window.fetch.bind(window);
    Object.defineProperty(window, "fetch", {
      configurable: true,
      value: async (...args: Parameters<typeof fetch>) => {
        const response = await originalFetch(...args);
        const input = args[0];
        const requestUrl = input instanceof Request ? input.url : String(input);
        if (new URL(requestUrl, location.href).pathname !== "/api/auth/me") return response;
        const originalJson = response.json.bind(response);
        response.json = async () => {
          const parsed = await originalJson();
          setTimeout(() => {
            const trackedWindow = window as Window & { __desktopMeJsonProcessed?: number };
            trackedWindow.__desktopMeJsonProcessed =
              (trackedWindow.__desktopMeJsonProcessed ?? 0) + 1;
          }, 0);
          return parsed;
        };
        return response;
      },
    });
  };
  await page.addInitScript(install);
  await page.evaluate(install);
}

async function signedInAccount(
  browser: import("@playwright/test").Browser,
  stack: Parameters<typeof signIn>[1],
  email: string,
): Promise<{
  context: import("@playwright/test").BrowserContext;
  cookies: Awaited<ReturnType<import("@playwright/test").BrowserContext["cookies"]>>;
}> {
  const context = await browser.newContext({ baseURL: stack.url });
  const page = await context.newPage();
  const authenticator = await context.newCDPSession(page);
  await authenticator.send("WebAuthn.enable");
  await authenticator.send("WebAuthn.addVirtualAuthenticator", {
    options: {
      protocol: "ctap2",
      transport: "internal",
      hasResidentKey: true,
      hasUserVerification: true,
      isUserVerified: true,
      automaticPresenceSimulation: true,
    },
  });
  await signIn(page, stack, { email, name: "Cold account" });
  const cookies = await context.cookies(stack.url);
  await authenticator.detach();
  return { context, cookies };
}

test("a failed post-sign-in account load can retry the preserved deep link", async ({
  page,
  stack,
}) => {
  await page.goto("/#/account");
  await page.getByRole("button", { name: "Sign in with a passkey" }).waitFor();
  await enroll(
    page,
    stack.enrollmentCode("retry-login@example.com", "Retry user"),
    "retry-login@example.com",
    "Retry user",
  );
  await page.goto("/#/login");
  let accountReads = 0;
  await page.route("**/api/auth/me", async (route) => {
    accountReads += 1;
    if (accountReads === 1) {
      await route.fulfill({
        status: 503,
        contentType: "application/json",
        body: '{"error":"busy"}',
      });
      return;
    }
    await route.continue();
  });
  await page.getByRole("button", { name: "Sign in with a passkey" }).click();
  await expect(page.getByRole("alert")).toContainText("Cannot load your account");
  await expect(page).toHaveURL(/#\/account$/);
  await page.getByRole("button", { name: "Retry" }).click();
  await expect(page.getByRole("navigation", { name: "Main" })).toBeVisible();
  await expect(page.getByRole("main").getByRole("heading", { name: "Passkeys" })).toBeVisible();
  await expect(
    page.getByRole("main").getByText("retry-login@example.com", { exact: true }),
  ).toBeVisible();
  expect(accountReads).toBe(2);
});

interface CallbackObservation {
  requests: number;
  method: string;
  path: string;
  parameterNames: string[];
  stateMatches: boolean;
  hasCode: boolean;
  hasDeniedError: boolean;
  hasCookie: boolean;
  hasReferrer: boolean;
}

async function callbackListener(
  expectedState: string,
  responseGate?: Promise<void>,
  responseStatus: 200 | 204 = 200,
): Promise<{
  server: Server;
  uri: string;
  observation: CallbackObservation;
  protocolValues: () => { code: string | null; state: string | null };
}> {
  const observation: CallbackObservation = {
    requests: 0,
    method: "",
    path: "",
    parameterNames: [],
    stateMatches: false,
    hasCode: false,
    hasDeniedError: false,
    hasCookie: false,
    hasReferrer: false,
  };
  let receivedCode: string | null = null;
  let receivedState: string | null = null;
  const server = createServer((request, response) => {
    const url = new URL(request.url ?? "/", `http://${request.headers.host}`);
    const params = url.searchParams;
    observation.requests += 1;
    observation.method = request.method ?? "";
    observation.path = url.pathname;
    observation.parameterNames = [...params.keys()].sort();
    observation.stateMatches = params.get("state") === expectedState;
    observation.hasCode = params.has("code");
    observation.hasDeniedError = params.get("error") === "access_denied";
    observation.hasCookie = request.headers.cookie !== undefined;
    observation.hasReferrer = request.headers.referer !== undefined;
    receivedCode = params.get("code");
    receivedState = params.get("state");
    void (async () => {
      await responseGate;
      response
        .writeHead(
          responseStatus,
          responseStatus === 200 ? { "content-type": "text/html" } : undefined,
        )
        .end(
          responseStatus === 200
            ? "<!doctype html><title>Done</title><p>Callback received</p>"
            : undefined,
        );
    })();
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("callback listener did not bind");
  const port = address.port;
  if (port < 1024) throw new Error("callback port was outside the supported range");
  return {
    server,
    uri: `http://127.0.0.1:${port}/desktop/callback`,
    observation,
    protocolValues: () => ({ code: receivedCode, state: receivedState }),
  };
}

async function createLoginRequest(
  stack: { url: string },
  callbackUri: string,
  state: string,
): Promise<string> {
  return (await createLoginRequestDetails(stack, callbackUri, state)).authorizationUrl;
}

async function createLoginRequestDetails(
  stack: { url: string },
  callbackUri: string,
  state: string,
): Promise<{ authorizationUrl: string; verifier: string }> {
  const verifier = randomBytes(32).toString("base64url");
  const origin = new URL(stack.url).origin;
  const response = await fetch(`${origin}/api/auth/desktop/requests`, {
    method: "POST",
    headers: { accept: "application/json", "content-type": "application/json", origin },
    body: JSON.stringify({
      purpose: "login",
      codeChallengeMethod: "S256",
      codeChallenge: createHash("sha256").update(verifier).digest("base64url"),
      state,
      callbackUri,
    }),
  });
  if (!response.ok) throw new Error("could not create disposable desktop authorization");
  const created = (await response.json()) as { authorizationUrl: string };
  return { authorizationUrl: created.authorizationUrl, verifier };
}

async function createStepUpRequest(
  stack: { url: string; sql: (statement: string, ...params: (string | number)[]) => void },
  email: string,
  callbackUri: string,
  state: string,
): Promise<string> {
  const origin = new URL(stack.url).origin;
  const targetToken = randomBytes(32).toString("base64url");
  const targetSessionId = randomUUID();
  const now = Date.now();
  stack.sql(
    `INSERT INTO sessions
      (id, user_id, token_hash, method, user_agent, created_at, last_seen_at, expires_at, step_up_at)
     SELECT ?, id, ?, 'passkey', 'Native test', ?, ?, ?, NULL FROM users WHERE email = ?`,
    targetSessionId,
    createHash("sha256").update(targetToken).digest("hex"),
    now,
    now,
    now + 86_400_000,
    email.toLowerCase(),
  );
  const verifier = randomBytes(32).toString("base64url");
  const response = await fetch(`${origin}/api/auth/desktop/requests`, {
    method: "POST",
    headers: {
      accept: "application/json",
      "content-type": "application/json",
      origin,
      cookie: `harness_session=${targetToken}`,
    },
    body: JSON.stringify({
      purpose: "step_up",
      codeChallengeMethod: "S256",
      codeChallenge: createHash("sha256").update(verifier).digest("base64url"),
      state,
      callbackUri,
    }),
  });
  if (!response.ok) throw new Error("could not create disposable desktop step-up authorization");
  const created = (await response.json()) as { authorizationUrl: string };
  return created.authorizationUrl;
}

async function closeCallbackListener(server: Server): Promise<void> {
  await new Promise<void>((resolve, reject) =>
    server.close((err) => (err ? reject(err) : resolve())),
  );
}

for (const decision of ["approve", "deny"] as const) {
  test(`desktop login consent requires an explicit ${decision} and returns to a real loopback listener`, async ({
    page,
    stack,
  }) => {
    const state = randomBytes(32).toString("base64url");
    const callback = await callbackListener(state);
    try {
      await signIn(page, stack, { email: `${decision}@example.com`, name: "Desktop user" });
      const authorizationUrl = await createLoginRequest(stack, callback.uri, state);
      let callbackNavigations = 0;
      page.on("framenavigated", (frame) => {
        if (
          frame === page.mainFrame() &&
          new URL(frame.url()).port === new URL(callback.uri).port
        ) {
          callbackNavigations += 1;
        }
      });
      await page.goto(authorizationUrl);
      await expect(page.getByRole("heading", { name: "Authorize desktop app" })).toBeVisible();
      await expect(page.getByText("Approve to sign in to the desktop app.")).toBeVisible();
      await new Promise((resolve) => setTimeout(resolve, 150));
      expect(callback.observation.requests).toBe(0);
      await page
        .getByRole("button", { name: decision === "approve" ? "Approve sign-in" : "Deny" })
        .click();
      await expect.poll(() => callback.observation.requests).toBe(1);
      await expect.poll(() => callbackNavigations).toBe(1);
      await expect(page.getByText("Callback received")).toBeVisible();
      expect(callback.observation.parameterNames).toEqual(
        decision === "approve" ? ["code", "state"] : ["error", "state"],
      );
      expect(callback.observation.stateMatches).toBe(true);
      expect(callback.observation.method).toBe("GET");
      expect(callback.observation.path).toBe("/desktop/callback");
      expect(callback.observation.hasCode).toBe(decision === "approve");
      expect(callback.observation.hasDeniedError).toBe(decision === "deny");
      expect(callback.observation.hasCookie).toBe(false);
      expect(callback.observation.hasReferrer).toBe(false);
      expect(callbackNavigations).toBe(1);
    } finally {
      await closeCallbackListener(callback.server);
    }
  });
}

test("desktop consent rejects noncanonical and embedded entry routes without reading a request", async ({
  page,
  stack,
}) => {
  await signIn(page, stack, { email: "route@example.com", name: "Route user" });
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  const validUrl = await createLoginRequest(
    stack,
    callback.uri,
    randomBytes(32).toString("base64url"),
  );
  const validId = new URL(validUrl).hash.split("/").at(-1) ?? "";
  const requests: string[] = [];
  page.on("request", (request) => {
    if (request.url().includes("/api/auth/desktop/requests/"))
      requests.push(request.url().split("?")[0] ?? "");
  });
  await page.goto("/#/desktop/authorize/not-a-canonical-request-id");
  await expect(page.getByText("This authorization request is unavailable.").first()).toBeVisible();
  await page.goto(`/_app#/desktop/authorize/${validId}`);
  await expect(page.getByText("This authorization request is unavailable.").first()).toBeVisible();
  await expect(page.getByRole("button", { name: "Approve sign-in" })).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Deny" })).toHaveCount(0);
  expect(requests).toEqual([]);
  await closeCallbackListener(callback.server);
});

test("raw-fragment consent changes dispose and reload the request in both directions", async ({
  page,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  try {
    await signIn(page, stack, { email: "fragment@example.com", name: "Fragment user" });
    const url = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    const id = new URL(url).hash.split("/").at(-1) ?? "";
    let descriptions = 0;
    page.on("request", (request) => {
      if (request.url().includes(`/api/auth/desktop/requests/${id}`) && request.method() === "GET")
        descriptions += 1;
    });
    await page.goto(url);
    await expect(page.getByRole("button", { name: "Approve sign-in" })).toBeVisible();
    await page.evaluate((hash) => (location.hash = hash), `#/desktop/authorize/${id}/`);
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Approve sign-in" })).toHaveCount(0);
    await page.evaluate((hash) => (location.hash = hash), `#/desktop/authorize/${id}`);
    await expect(page.getByRole("button", { name: "Approve sign-in" })).toBeVisible();
    await page.evaluate((hash) => (location.hash = hash), `#/desktop/authorize/${id}?extra=1`);
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Deny" })).toHaveCount(0);
    await page.evaluate((hash) => (location.hash = hash), `#/desktop/authorize/${id}`);
    await expect(page.getByRole("button", { name: "Deny" })).toBeVisible();
    await expect.poll(() => descriptions).toBe(3);
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("a consent opened under another account requires a fresh explicit decision", async ({
  page,
  context,
  browser,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  try {
    await signIn(page, stack, { email: "shown@example.com", name: "Shown account" });
    const url = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    await page.goto(url);
    await expect(page.getByText("shown@example.com")).toBeVisible();
    const otherContext = await browser.newContext({ baseURL: stack.url });
    const other = await otherContext.newPage();
    const cdp = await otherContext.newCDPSession(other);
    await cdp.send("WebAuthn.enable");
    await cdp.send("WebAuthn.addVirtualAuthenticator", {
      options: {
        protocol: "ctap2",
        transport: "internal",
        hasResidentKey: true,
        hasUserVerification: true,
        isUserVerified: true,
        automaticPresenceSimulation: true,
      },
    });
    await signIn(other, stack, { email: "current@example.com", name: "Current account" });
    await context.addCookies(await otherContext.cookies(stack.url));
    await page.getByRole("button", { name: "Approve sign-in" }).click();
    await expect(page.getByText("current@example.com")).toBeVisible();
    await expect(
      page.getByText("Your signed-in account changed. Review this request before deciding."),
    ).toBeVisible();
    expect(callback.observation.requests).toBe(0);
    await page.getByRole("button", { name: "Approve sign-in" }).click();
    await expect.poll(() => callback.observation.requests).toBe(1);
    await expect(page.getByText("Callback received")).toBeVisible();
    await otherContext.close();
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("cancelled step-up keeps both choices and retries with a fresh passkey ceremony", async ({
  page,
  stack,
}) => {
  const state = randomBytes(32).toString("base64url");
  const callback = await callbackListener(state);
  const email = "retry-step-up@example.com";
  try {
    await signIn(page, stack, { email, name: "Step-up user" });
    const url = await createStepUpRequest(stack, email, callback.uri, state);
    let options = 0;
    let approvals = 0;
    page.on("request", (request) => {
      const path = new URL(request.url()).pathname;
      if (path.endsWith("/passkey-options")) options += 1;
      if (path.endsWith("/approve")) approvals += 1;
    });
    await page.goto(url);
    await page.getByRole("button", { name: "Approve with passkey" }).waitFor();
    await page.evaluate(() => {
      const credentialWindow = window as Window & { desktopCredentialCalls?: number };
      const original = navigator.credentials.get.bind(navigator.credentials);
      let refuse = true;
      Object.defineProperty(credentialWindow, "desktopCredentialCalls", {
        value: 0,
        writable: true,
      });
      Object.defineProperty(navigator.credentials, "get", {
        configurable: true,
        value: (options: CredentialRequestOptions) => {
          credentialWindow.desktopCredentialCalls =
            (credentialWindow.desktopCredentialCalls ?? 0) + 1;
          if (refuse) {
            refuse = false;
            return Promise.reject(new DOMException("User cancelled", "NotAllowedError"));
          }
          return original(options);
        },
      });
    });
    await page.getByRole("button", { name: "Approve with passkey" }).click();
    await expect(
      page.getByText("Passkey was cancelled. Try again or deny the request."),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Approve with passkey" })).toBeEnabled();
    await expect(page.getByRole("button", { name: "Deny" })).toBeEnabled();
    expect(options).toBe(1);
    expect(approvals).toBe(0);
    await page.getByRole("button", { name: "Approve with passkey" }).click();
    await expect.poll(() => callback.observation.requests).toBe(1);
    await expect(page.getByText("Callback received")).toBeVisible();
    expect(options).toBe(2);
    expect(approvals).toBe(1);
    expect(callback.observation.parameterNames).toEqual(["code", "state"]);
    expect(callback.observation.stateMatches).toBe(true);
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("late passkey options do not start a ceremony after the request deadline", async ({
  page,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  try {
    const email = "late-options@example.com";
    await signIn(page, stack, { email, name: "Late options user" });
    const url = await createStepUpRequest(
      stack,
      email,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    const id = new URL(url).hash.split("/").at(-1) ?? "";
    const deadline = Date.now() + 60_000;
    stack.sql("UPDATE desktop_authorizations SET expires_at = ? WHERE id = ?", deadline, id);
    let releaseOptions!: () => void;
    let markOptionsReady!: () => void;
    const optionsGate = new Promise<void>((resolve) => (releaseOptions = resolve));
    const optionsReady = new Promise<void>((resolve) => (markOptionsReady = resolve));
    await page.clock.install({ time: new Date() });
    await page.route(`**/api/auth/desktop/requests/${id}/passkey-options`, async (route) => {
      const response = await route.fetch();
      markOptionsReady();
      await optionsGate;
      await route.fulfill({ response });
    });
    let approvals = 0;
    page.on("request", (request) => {
      if (new URL(request.url()).pathname.endsWith("/approve")) approvals += 1;
    });
    await page.goto(url);
    await page.getByRole("button", { name: "Approve with passkey" }).waitFor();
    await page.evaluate(() => {
      const credentialWindow = window as Window & { desktopCredentialCalls?: number };
      Object.defineProperty(credentialWindow, "desktopCredentialCalls", {
        value: 0,
        writable: true,
      });
      Object.defineProperty(navigator.credentials, "get", {
        configurable: true,
        value: () => {
          credentialWindow.desktopCredentialCalls =
            (credentialWindow.desktopCredentialCalls ?? 0) + 1;
          return Promise.reject(new Error("instrumented request must not run"));
        },
      });
    });
    await page.getByRole("button", { name: "Approve with passkey" }).click();
    await optionsReady;
    await page.clock.fastForward(60_001);
    releaseOptions();
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Approve with passkey" })).toHaveCount(0);
    expect(
      await page.evaluate(
        () => (window as Window & { desktopCredentialCalls?: number }).desktopCredentialCalls,
      ),
    ).toBe(0);
    expect(approvals).toBe(0);
    expect(callback.observation.requests).toBe(0);
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("an assertion completed after expiry cannot issue the approval request", async ({
  page,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  try {
    const email = "late-assertion@example.com";
    await signIn(page, stack, { email, name: "Late assertion user" });
    let markCredentialReady!: () => void;
    const credentialReady = new Promise<void>((resolve) => (markCredentialReady = resolve));
    await page.exposeFunction("desktopCredentialReady", markCredentialReady);
    const url = await createStepUpRequest(
      stack,
      email,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    const id = new URL(url).hash.split("/").at(-1) ?? "";
    const deadline = Date.now() + 60_000;
    stack.sql("UPDATE desktop_authorizations SET expires_at = ? WHERE id = ?", deadline, id);
    await page.clock.install({ time: new Date() });
    let approvals = 0;
    page.on("request", (request) => {
      if (new URL(request.url()).pathname.endsWith("/approve")) approvals += 1;
    });
    await page.goto(url);
    await page.getByRole("button", { name: "Approve with passkey" }).waitFor();
    await page.evaluate(() => {
      const credentialWindow = window as unknown as Window & {
        desktopCredentialReady: () => Promise<void>;
        desktopReleaseCredential?: () => void;
      };
      const original = navigator.credentials.get.bind(navigator.credentials);
      Object.defineProperty(navigator.credentials, "get", {
        configurable: true,
        value: async (options: CredentialRequestOptions) => {
          const credential = await original(options);
          await credentialWindow.desktopCredentialReady();
          await new Promise<void>((resolve) => {
            credentialWindow.desktopReleaseCredential = resolve;
          });
          return credential;
        },
      });
    });
    await page.getByRole("button", { name: "Approve with passkey" }).click();
    await credentialReady;
    await page.clock.fastForward(60_001);
    await page.evaluate(() => {
      const credentialWindow = window as Window & { desktopReleaseCredential?: () => void };
      credentialWindow.desktopReleaseCredential?.();
    });
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Deny" })).toHaveCount(0);
    expect(approvals).toBe(0);
    expect(callback.observation.requests).toBe(0);
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("a delayed desktop 401 cannot redirect a newer SPA route to sign-in", async ({
  page,
  context,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  try {
    await signIn(page, stack, { email: "stale-401@example.com", name: "Stale 401 user" });
    await page.waitForLoadState("networkidle");
    await observeMeJsonProcessing(page);
    const url = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    let releaseResponse!: () => void;
    let markRequestReady!: () => void;
    let responseStatus = 0;
    const responseGate = new Promise<void>((resolve) => (releaseResponse = resolve));
    const requestReady = new Promise<void>((resolve) => (markRequestReady = resolve));
    await context.clearCookies();
    await page.route("**/api/auth/me", async (route) => {
      const response = await route.fetch();
      responseStatus = response.status();
      markRequestReady();
      await responseGate;
      await route.fulfill({ response });
    });
    await page.evaluate((hash) => (location.hash = hash), new URL(url).hash);
    await requestReady;
    const parsedBeforeRelease = await page.evaluate(
      () =>
        (window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ?? 0,
    );
    await page.evaluate(() => (location.hash = "#/desktop/authorize/not-a-canonical-request-id"));
    await expect(page).toHaveURL(/#\/desktop\/authorize\/not-a-canonical-request-id$/);
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    const responseFinished = page.waitForEvent("requestfinished", {
      predicate: (request) => new URL(request.url()).pathname === "/api/auth/me",
    });
    releaseResponse();
    await responseFinished;
    expect(responseStatus).toBe(401);
    await page.waitForFunction(
      (previous) =>
        ((window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ?? 0) >
        previous,
      parsedBeforeRelease,
    );
    await expect(page).toHaveURL(/#\/desktop\/authorize\/not-a-canonical-request-id$/);
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("a cold account read cannot publish an old identity after the raw consent route changes", async ({
  page,
  context,
  browser,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  const oldAccount = await signedInAccount(browser, stack, "cold-old@example.com");
  try {
    await signIn(page, stack, { email: "cold-current@example.com", name: "Current account" });
    const currentCookies = await context.cookies(stack.url);
    const oldUrl = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    const currentUrl = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    await context.clearCookies();
    await context.addCookies(oldAccount.cookies);
    await observeMeJsonProcessing(page);
    let releaseResponse!: () => void;
    let markResponseReady!: () => void;
    let responseStatus = 0;
    let identityReads = 0;
    let holdFirstIdentity = true;
    const responseGate = new Promise<void>((resolve) => (releaseResponse = resolve));
    const responseReady = new Promise<void>((resolve) => (markResponseReady = resolve));
    page.on("request", (request) => {
      if (new URL(request.url()).pathname === "/api/auth/me") identityReads += 1;
    });
    await page.route("**/api/auth/me", async (route) => {
      if (!holdFirstIdentity) {
        await route.continue();
        return;
      }
      holdFirstIdentity = false;
      const response = await route.fetch();
      responseStatus = response.status();
      markResponseReady();
      await responseGate;
      await route.fulfill({ response });
    });
    try {
      await page.goto(oldUrl);
      await responseReady;
      expect(responseStatus).toBe(200);
      await context.clearCookies();
      await context.addCookies(currentCookies);
      await page.evaluate((hash) => (location.hash = hash), new URL(currentUrl).hash);
      await expect(page.getByText("cold-current@example.com")).toBeVisible();
      const processedBeforeRelease = await page.evaluate(
        () =>
          (window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ?? 0,
      );
      releaseResponse();
      await page.waitForFunction(
        (previous) =>
          ((window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ??
            0) > previous,
        processedBeforeRelease,
      );
      await expect(page.getByText("cold-current@example.com")).toBeVisible();
      await expect(page).toHaveURL(new URL(currentUrl).href);
      const readsBeforeAccount = identityReads;
      await page.evaluate(() => (location.hash = "#/account"));
      await expect(page.getByRole("main").getByRole("heading", { name: "Passkeys" })).toBeVisible();
      await expect(
        page.getByRole("main").getByText("cold-current@example.com", { exact: true }),
      ).toBeVisible();
      expect(identityReads).toBe(readsBeforeAccount);
      expect(callback.observation.requests).toBe(0);
    } finally {
      releaseResponse();
      await oldAccount.context.close();
    }
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("a cold 401 cannot redirect a new consent route after a different account signs in", async ({
  page,
  context,
  browser,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  const current = await signedInAccount(browser, stack, "cold-401-current@example.com");
  try {
    const oldUrl = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    const currentUrl = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    await context.clearCookies();
    await observeMeJsonProcessing(page);
    let releaseResponse!: () => void;
    let markResponseReady!: () => void;
    let responseStatus = 0;
    let identityReads = 0;
    let holdFirstIdentity = true;
    const responseGate = new Promise<void>((resolve) => (releaseResponse = resolve));
    const responseReady = new Promise<void>((resolve) => (markResponseReady = resolve));
    page.on("request", (request) => {
      if (new URL(request.url()).pathname === "/api/auth/me") identityReads += 1;
    });
    await page.route("**/api/auth/me", async (route) => {
      if (!holdFirstIdentity) {
        await route.continue();
        return;
      }
      holdFirstIdentity = false;
      const response = await route.fetch();
      responseStatus = response.status();
      markResponseReady();
      await responseGate;
      await route.fulfill({ response });
    });
    try {
      await page.goto(oldUrl);
      await responseReady;
      expect(responseStatus).toBe(401);
      await context.addCookies(current.cookies);
      await page.evaluate((hash) => (location.hash = hash), new URL(currentUrl).hash);
      await expect(page.getByText("cold-401-current@example.com")).toBeVisible();
      const processedBeforeRelease = await page.evaluate(
        () =>
          (window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ?? 0,
      );
      releaseResponse();
      await page.waitForFunction(
        (previous) =>
          ((window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ??
            0) > previous,
        processedBeforeRelease,
      );
      await expect(page).toHaveURL(new URL(currentUrl).href);
      await expect(page.getByText("cold-401-current@example.com")).toBeVisible();
      const readsBeforeAccount = identityReads;
      await page.evaluate(() => (location.hash = "#/account"));
      await expect(page.getByRole("main").getByRole("heading", { name: "Passkeys" })).toBeVisible();
      await expect(
        page.getByRole("main").getByText("cold-401-current@example.com", { exact: true }),
      ).toBeVisible();
      expect(identityReads).toBe(readsBeforeAccount);
      expect(callback.observation.requests).toBe(0);
    } finally {
      releaseResponse();
      await current.context.close();
    }
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("a delayed consent identity response cannot replace a newer account", async ({
  page,
  context,
  browser,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  const otherContext = await browser.newContext({ baseURL: stack.url });
  const other = await otherContext.newPage();
  const authenticator = await otherContext.newCDPSession(other);
  await authenticator.send("WebAuthn.enable");
  await authenticator.send("WebAuthn.addVirtualAuthenticator", {
    options: {
      protocol: "ctap2",
      transport: "internal",
      hasResidentKey: true,
      hasUserVerification: true,
      isUserVerified: true,
      automaticPresenceSimulation: true,
    },
  });
  let releaseResponse!: () => void;
  let markResponseReady!: () => void;
  let delayedMeRequest: Request | undefined;
  let delayedStatus = 0;
  let identityReads = 0;
  const responseGate = new Promise<void>((resolve) => (releaseResponse = resolve));
  const responseReady = new Promise<void>((resolve) => (markResponseReady = resolve));
  let holdFirstIdentity = true;
  try {
    await signIn(page, stack, { email: "old-me@example.com", name: "Old account" });
    await observeMeJsonProcessing(page);
    page.on("request", (request) => {
      if (new URL(request.url()).pathname === "/api/auth/me") identityReads += 1;
    });
    const oldUrl = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    await page.route("**/api/auth/me", async (route) => {
      if (!holdFirstIdentity) {
        await route.continue();
        return;
      }
      holdFirstIdentity = false;
      delayedMeRequest = route.request();
      const response = await route.fetch();
      delayedStatus = response.status();
      markResponseReady();
      await responseGate;
      await route.fulfill({ response });
    });
    await page.evaluate((hash) => (location.hash = hash), new URL(oldUrl).hash);
    await responseReady;
    await signIn(other, stack, { email: "new-me@example.com", name: "New account" });
    await context.addCookies(await otherContext.cookies(stack.url));
    await otherContext.close();
    const newUrl = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    await page.evaluate((hash) => (location.hash = hash), new URL(newUrl).hash);
    await expect(page.getByText("new-me@example.com")).toBeVisible();
    const parsedBeforeRelease = await page.evaluate(
      () =>
        (window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ?? 0,
    );
    const responseDelivered = page.waitForEvent("requestfinished", {
      predicate: (request) => request === delayedMeRequest,
    });
    releaseResponse();
    await responseDelivered;
    expect(delayedStatus).toBe(200);
    await page.waitForFunction(
      (previous) =>
        ((window as Window & { __desktopMeJsonProcessed?: number }).__desktopMeJsonProcessed ?? 0) >
        previous,
      parsedBeforeRelease,
    );
    await expect(page.getByText("new-me@example.com")).toBeVisible();
    await expect(page.getByRole("button", { name: "Approve sign-in" })).toBeVisible();
    const readsBeforeAccount = identityReads;
    await page.evaluate(() => (location.hash = "#/account"));
    await expect(page.getByRole("main").getByRole("heading", { name: "Passkeys" })).toBeVisible();
    await expect(
      page.getByRole("main").getByText("new-me@example.com", { exact: true }),
    ).toBeVisible();
    expect(identityReads).toBe(readsBeforeAccount);
    expect(callback.observation.requests).toBe(0);
  } finally {
    releaseResponse();
    await closeCallbackListener(callback.server);
  }
});

test("terminal consent feedback remains visible after focus", async ({ page, stack }) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  try {
    await signIn(page, stack, { email: "terminal@example.com", name: "Terminal user" });
    const url = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    const id = new URL(url).hash.split("/").at(-1) ?? "";
    let identityReads = 0;
    page.on("request", (request) => {
      if (new URL(request.url()).pathname === "/api/auth/me") identityReads += 1;
    });
    await page.route(`**/api/auth/desktop/requests/${id}`, async (route) => {
      await route.fulfill({
        status: 404,
        contentType: "application/json",
        body: '{"error":"not_found"}',
      });
    });
    await page.goto(url);
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    const readsBeforeFocus = identityReads;
    await page.evaluate(() => window.dispatchEvent(new Event("focus")));
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Deny" })).toHaveCount(0);
    expect(identityReads).toBe(readsBeforeFocus);
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("successful decision stays latched after the loopback callback returns no content", async ({
  page,
  stack,
}) => {
  let releaseResponse!: () => void;
  const responseGate = new Promise<void>((resolve) => (releaseResponse = resolve));
  const state = randomBytes(32).toString("base64url");
  const callback = await callbackListener(state, responseGate, 204);
  let decisions = 0;
  let callbackRequest: Request | undefined;
  try {
    await signIn(page, stack, { email: "latched@example.com", name: "Latched user" });
    const url = await createLoginRequest(stack, callback.uri, state);
    page.on("request", (request) => {
      if (new URL(request.url()).pathname === "/desktop/callback") callbackRequest = request;
      if (
        /\/api\/auth\/desktop\/requests\/[A-Za-z0-9_-]{43}\/(approve|deny)$/.test(
          new URL(request.url()).pathname,
        )
      )
        decisions += 1;
    });
    await page.goto(url);
    const callbackFinished = page.waitForEvent("requestfinished", {
      predicate: (request) => request === callbackRequest,
    });
    await page.getByRole("button", { name: "Approve sign-in" }).dblclick();
    await expect.poll(() => callback.observation.requests).toBe(1);
    expect(decisions).toBe(1);
    expect(callback.observation.method).toBe("GET");
    expect(callback.observation.path).toBe("/desktop/callback");
    expect(callback.observation.parameterNames).toEqual(["code", "state"]);
    expect(callback.observation.stateMatches).toBe(true);
    releaseResponse();
    await callbackFinished;
    const controls = await page
      .getByRole("main")
      .getByRole("button")
      .evaluateAll((buttons) =>
        buttons.map((button) => {
          const control = button as HTMLButtonElement;
          return { label: control.textContent?.trim(), disabled: control.disabled };
        }),
      );
    expect(controls).toEqual([
      { label: "Working…", disabled: true },
      { label: "Deny", disabled: true },
    ]);
    expect(decisions).toBe(1);
  } finally {
    releaseResponse();
    await closeCallbackListener(callback.server);
  }
});

test("a committed approval is discarded when the browser session changes before delivery", async ({
  page,
  context,
  browser,
  stack,
}) => {
  const callback = await callbackListener(randomBytes(32).toString("base64url"));
  const otherContext = await browser.newContext({ baseURL: stack.url });
  const other = await otherContext.newPage();
  const authenticator = await otherContext.newCDPSession(other);
  await authenticator.send("WebAuthn.enable");
  await authenticator.send("WebAuthn.addVirtualAuthenticator", {
    options: {
      protocol: "ctap2",
      transport: "internal",
      hasResidentKey: true,
      hasUserVerification: true,
      isUserVerified: true,
      automaticPresenceSimulation: true,
    },
  });
  let releaseResponse!: () => void;
  let markDecisionReady!: () => void;
  const responseGate = new Promise<void>((resolve) => (releaseResponse = resolve));
  const decisionReady = new Promise<void>((resolve) => (markDecisionReady = resolve));
  let decisionStatus = 0;
  let decisions = 0;
  try {
    await signIn(other, stack, { email: "committed-b@example.com", name: "Committed B" });
    const otherCookies = await otherContext.cookies(stack.url);
    await signIn(page, stack, { email: "committed-a@example.com", name: "Committed A" });
    const url = await createLoginRequest(
      stack,
      callback.uri,
      randomBytes(32).toString("base64url"),
    );
    const id = new URL(url).hash.split("/").at(-1) ?? "";
    const deadline = Date.now() + 60_000;
    stack.sql("UPDATE desktop_authorizations SET expires_at = ? WHERE id = ?", deadline, id);
    await page.clock.install({ time: new Date() });
    page.on("request", (request) => {
      if (new URL(request.url()).pathname.endsWith(`/${id}/approve`)) decisions += 1;
    });
    await page.route(`**/api/auth/desktop/requests/${id}/approve`, async (route) => {
      const response = await route.fetch();
      decisionStatus = response.status();
      markDecisionReady();
      await responseGate;
      await route.fulfill({ response });
    });
    await page.goto(url);
    await page.getByRole("button", { name: "Approve sign-in" }).click();
    await decisionReady;
    expect(decisionStatus).toBe(200);
    await page.clock.fastForward(60_001);
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    await context.addCookies(otherCookies);
    await otherContext.close();
    releaseResponse();
    await expect(
      page.getByText(
        "The decision was completed, but this browser session could not be verified. No callback was opened.",
      ),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Working…" })).toBeDisabled();
    await expect(page.getByRole("button", { name: "Deny" })).toBeDisabled();
    expect(decisions).toBe(1);
    expect(callback.observation.requests).toBe(0);
    await page.clock.fastForward(251);
    await expect(
      page.getByText(
        "The decision was completed, but this browser session could not be verified. No callback was opened.",
      ),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Working…" })).toBeDisabled();
    await expect(page.getByRole("button", { name: "Deny" })).toBeDisabled();
  } finally {
    releaseResponse();
    await closeCallbackListener(callback.server);
  }
});

test("an expired desktop request is unavailable and cannot reach its callback", async ({
  page,
  stack,
}) => {
  const state = randomBytes(32).toString("base64url");
  const callback = await callbackListener(state);
  try {
    await signIn(page, stack, { email: "expired@example.com", name: "Expired user" });
    const authorizationUrl = await createLoginRequest(stack, callback.uri, state);
    const requestId = new URL(authorizationUrl).hash.split("/").at(-1) ?? "";
    stack.sql(
      "UPDATE desktop_authorizations SET expires_at = created_at + 1 WHERE id = ?",
      requestId,
    );
    await page.goto(authorizationUrl);
    await expect(
      page.getByText("This authorization request is unavailable.").first(),
    ).toBeVisible();
    expect(callback.observation.requests).toBe(0);
  } finally {
    await closeCallbackListener(callback.server);
  }
});

test("an approved callback redeems once in a separate HTTP client", async ({ page, stack }) => {
  const expectedState = randomBytes(32).toString("base64url");
  const callback = await callbackListener(expectedState);
  let nativeClient: Awaited<ReturnType<typeof request.newContext>> | undefined;
  let replayClient: Awaited<ReturnType<typeof request.newContext>> | undefined;
  try {
    await signIn(page, stack, { email: "native-redeem@example.com", name: "Native user" });
    const grant = await createLoginRequestDetails(stack, callback.uri, expectedState);
    await page.goto(grant.authorizationUrl);
    await expect(page.getByRole("heading", { name: "Authorize desktop app" })).toBeVisible();
    await page.getByRole("button", { name: "Approve sign-in" }).click();
    await expect.poll(() => callback.observation.requests).toBe(1);
    await expect(page.getByText("Callback received")).toBeVisible();
    expect(callback.observation.parameterNames).toEqual(["code", "state"]);
    expect(callback.observation.stateMatches).toBe(true);
    expect(callback.observation.method).toBe("GET");
    expect(callback.observation.path).toBe("/desktop/callback");
    expect(callback.observation.hasCookie).toBe(false);
    expect(callback.observation.hasReferrer).toBe(false);
    const protocol = callback.protocolValues();
    if (!protocol.code || !protocol.state)
      throw new Error("approved callback omitted protocol values");

    nativeClient = await request.newContext({ baseURL: stack.url });
    expect((await nativeClient.storageState()).cookies).toHaveLength(0);
    const redeem = await nativeClient.post("/api/auth/desktop/redeem", {
      headers: { origin: new URL(stack.url).origin },
      data: {
        code: protocol.code,
        codeVerifier: grant.verifier,
        state: protocol.state,
        callbackUri: callback.uri,
      },
    });
    expect(redeem.status()).toBe(200);
    const identity = await nativeClient.get("/api/auth/me");
    expect(identity.status()).toBe(200);
    const authenticated = (await identity.json()) as { user: { email: string } };
    expect(authenticated.user.email).toBe("native-redeem@example.com");

    replayClient = await request.newContext({ baseURL: stack.url });
    expect((await replayClient.storageState()).cookies).toHaveLength(0);
    const replay = await replayClient.post("/api/auth/desktop/redeem", {
      headers: { origin: new URL(stack.url).origin },
      data: {
        code: protocol.code,
        codeVerifier: grant.verifier,
        state: protocol.state,
        callbackUri: callback.uri,
      },
    });
    expect(replay.status()).toBe(400);
    expect(await replay.json()).toEqual({ error: "invalid_grant" });
  } finally {
    await nativeClient?.dispose();
    await replayClient?.dispose();
    await closeCallbackListener(callback.server);
  }
});

test("desktop authorization shell refuses framing", async ({ page, stack }) => {
  const shell = await page.request.get(stack.url);
  expect(shell.headers()["content-security-policy"]).toContain("frame-ancestors 'none'");
  expect(shell.headers()["x-frame-options"]).toBe("DENY");
});

test.describe("framed desktop authorization", () => {
  test.use({ serviceWorkers: "block" });

  test("cannot show an actionable consent page", async ({ page, stack }) => {
    const state = randomBytes(32).toString("base64url");
    const callback = await callbackListener(state);
    try {
      await signIn(page, stack, { email: "framed@example.com", name: "Framed user" });
      const authorizationUrl = await createLoginRequest(stack, callback.uri, state);
      let desktopReads = 0;
      page.on("request", (request) => {
        if (request.url().includes("/api/auth/desktop/requests/")) desktopReads += 1;
      });
      await page.route("**/*", async (route) => {
        const url = new URL(route.request().url());
        if (url.pathname !== "/" || !url.searchParams.has("desktop-frame-test")) {
          await route.continue();
          return;
        }
        const response = await route.fetch();
        const headers = response.headers();
        delete headers["content-security-policy"];
        delete headers["x-frame-options"];
        await route.fulfill({ response, headers });
      });
      const rootUrl = `${new URL(stack.url).origin}/?desktop-frame-test`;
      const frameUrl = `${rootUrl}${new URL(authorizationUrl).hash}`;
      await page.goto(`${rootUrl}#/`);
      await expect(page.getByRole("main")).toBeVisible();
      await page.evaluate((src) => {
        const frame = document.createElement("iframe");
        frame.src = src;
        document.body.append(frame);
      }, frameUrl);
      await expect.poll(() => page.frames().length).toBe(2);
      const childFrame = page.frames().find((frame) => frame.parentFrame() === page.mainFrame());
      if (!childFrame) throw new Error("controlled desktop frame did not attach");
      await expect.poll(() => childFrame.url()).toBe(frameUrl);
      await expect(
        childFrame?.getByRole("heading", { name: "Authorize desktop app" }) ??
          page.getByRole("heading", { name: "missing" }),
      ).toBeVisible();
      const frame = page.frameLocator("iframe");
      await expect(
        frame.getByText("This authorization request is unavailable.").first(),
      ).toBeVisible();
      await expect(frame.getByRole("button", { name: "Approve sign-in" })).toHaveCount(0);
      await expect(frame.getByRole("button", { name: "Deny" })).toHaveCount(0);
      expect(desktopReads).toBe(0);
      expect(callback.observation.requests).toBe(0);
    } finally {
      await closeCallbackListener(callback.server);
    }
  });
});
