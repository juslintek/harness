import { expect, test } from "bun:test";
import { DEFAULT_GUIDES, onboardingCompleteResultSchema } from "./onboarding-data";

test("DEFAULT_GUIDES includes all 5 server platforms", () => {
  expect(DEFAULT_GUIDES.map((g) => g.platform)).toEqual([
    "macos",
    "linux",
    "windows",
    "android",
    "ios",
  ]);
  for (const g of DEFAULT_GUIDES) {
    expect(g.installCommand.length).toBeGreaterThan(0);
    expect(g.serviceCommand.length).toBeGreaterThan(0);
  }
});

test("onboardingCompleteResultSchema parses valid response", () => {
  const parsed = onboardingCompleteResultSchema.parse({
    ok: true,
    origin: "https://harness.example.com",
    tunnel: { running: "cloudflare", origin: "https://harness.example.com" },
    mobilePair: {
      code: "abc123",
      expiresAt: 123456,
      uri: "harness://pair?origin=https%3A%2F%2Fharness.example.com&code=abc123",
    },
  });
  expect(parsed.mobilePair?.code).toBe("abc123");
});
