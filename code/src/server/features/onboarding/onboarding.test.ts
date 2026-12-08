import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { onboardingGuidesSchema, onboardingStatusSchema } from "../../../shared/onboarding";
import { bootApi } from "../../test-support/api-kit";

const dirs: string[] = [];
function scratch(): string {
  const dir = mkdtempSync(join(tmpdir(), "harness-onboard-"));
  dirs.push(dir);
  return dir;
}

afterEach(() => {
  while (dirs.length > 0) rmSync(dirs.pop() as string, { recursive: true, force: true });
});

test("GET /api/onboarding/status is public, works on loopback, and exposes no secrets", async () => {
  const home = scratch();
  const kit = bootApi(home);
  const res = await kit.app.request("/api/onboarding/status", {
    headers: { host: "localhost:4100" },
  });
  expect(res.status).toBe(200);
  const body = onboardingStatusSchema.parse(await res.json());
  expect(body.hasUsers).toBe(false);
  expect(body.initialized).toBe(false);
  expect(body.instanceId).toBe("i");
  expect(body.cloudflareAccessEnabled).toBe(false);
  expect(JSON.stringify(body)).not.toMatch(/secret|token|enrollment/i);

  const loopback = await kit.app.request("/api/onboarding/status", {
    headers: { host: "127.0.0.1:4100" },
  });
  expect(loopback.status).toBe(200);

  await kit.user({ admin: true });
  const after = onboardingStatusSchema.parse(
    await (
      await kit.app.request("/api/onboarding/status", { headers: { host: "localhost:4100" } })
    ).json(),
  );
  expect(after.hasUsers).toBe(true);
  expect(after.initialized).toBe(true);
});

test("GET /api/onboarding/guides requires instance admin and returns all 5 platforms", async () => {
  const home = scratch();
  const kit = bootApi(home);
  const unauth = await kit.app.request("/api/onboarding/guides", {
    headers: { host: "localhost:4100" },
  });
  expect(unauth.status).toBe(401);

  const regular = await kit.user({ admin: false });
  expect((await kit.call(regular, "GET", "/api/onboarding/guides")).status).toBe(403);

  const admin = await kit.user({ admin: true });
  const res = await kit.call(admin, "GET", "/api/onboarding/guides");
  expect(res.status).toBe(200);
  const guides = onboardingGuidesSchema.parse(await res.json());
  expect(guides.guides.map((g) => g.platform)).toEqual([
    "macos",
    "linux",
    "windows",
    "android",
    "ios",
  ]);
});

test("POST /api/onboarding/complete requires step-up and generates mobile pair code", async () => {
  const home = scratch();
  const kit = bootApi(home);
  const adminNoStepUp = await kit.user({ admin: true, stepUp: false });
  const denied = await kit.call(adminNoStepUp, "POST", "/api/onboarding/complete", {
    generateMobilePair: true,
  });
  expect(denied.status).toBe(403);

  const admin = await kit.user({ admin: true, stepUp: true });
  const res = await kit.call(admin, "POST", "/api/onboarding/complete", {
    tunnelProvider: "tailscale-serve",
    tunnelHostname: "harness.tailnet.ts.net",
    generateMobilePair: true,
  });
  expect(res.status).toBe(200);
  const data = (await res.json()) as {
    origin: string;
    tunnel: { origin: string };
    mobilePair?: { code: string; uri: string };
  };
  expect(data.tunnel.origin).toBe("https://harness.tailnet.ts.net");
  expect(data.origin).toBe("https://harness.tailnet.ts.net");
  expect(data.mobilePair?.uri).toContain(
    "harness://pair?origin=https%3A%2F%2Fharness.tailnet.ts.net",
  );
});
