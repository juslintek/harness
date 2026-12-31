import { afterAll, expect, test } from "bun:test";
import { onboardingGuidesSchema } from "../../src/shared/onboarding";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { lazyBoot } from "../kit/server";

let owner: SeededSession;
let stale: SeededSession;
let member: SeededSession;
const lazy = lazyBoot({
  seed(db) {
    owner = seedSession(db, { admin: true, stepUp: true });
    stale = seedSession(db, { admin: true });
    member = seedSession(db, { stepUp: true });
  },
});
afterAll(() => lazy.stop());

test("C2-onboarding [phase:2] [slice:onboarding] admin guides and verified mobile pairing", async () => {
  const server = await lazy.get();
  const guides = "/api/onboarding/guides";
  const complete = "/api/onboarding/complete";
  expect((await api(server).call("GET", guides)).status).toBe(401);
  expect((await api(server, member).call("GET", guides)).status).toBe(403);
  const admin = api(server, owner);
  const response = await admin.call("GET", guides);
  expect(response.status).toBe(200);
  const setup = onboardingGuidesSchema.parse(await response.json());
  expect(setup.origin).toBe(server.origin);
  expect(setup.guides.map((guide) => guide.platform)).toEqual([
    "macos",
    "linux",
    "windows",
    "android",
    "ios",
  ]);
  const body = { generateMobilePair: true };
  for (const actor of [member, stale]) {
    expect((await api(server, actor).call("POST", complete, { body })).status).toBe(403);
  }
  expect((await admin.call("POST", complete, { body: { startTunnel: "no" } })).status).toBe(400);
  const paired = await admin.call("POST", complete, { body });
  expect(paired.status).toBe(200);
  const pair = (await paired.json()) as { mobilePair: { code: string; uri: string } };
  expect(pair.mobilePair.code).toHaveLength(43);
  const uri = new URL(pair.mobilePair.uri);
  expect(uri.searchParams.get("origin")).toBe(server.origin);
  expect(uri.searchParams.get("code")).toBe(pair.mobilePair.code);
  const saved = await admin.call("POST", complete, {
    body: { tunnelProvider: "tailscale-serve", tunnelHostname: "private.example.test" },
  });
  expect(await saved.json()).toEqual({
    ok: true,
    origin: "https://private.example.test",
    tunnel: { running: null, origin: "https://private.example.test" },
  });
  const denied = await admin.call("POST", complete, {
    body: { tunnelProvider: "cloudflare", startTunnel: true },
  });
  expect(denied.status).toBe(400);
  const unchanged = await admin.call("POST", complete, { body: {} });
  expect((await unchanged.json()).origin).toBe("https://private.example.test");
  const invalid = await admin.call("POST", complete, {
    body: { tunnelProvider: "tailscale-serve", tunnelHostname: "host.test/path" },
  });
  expect(invalid.status).toBe(400);
});
