import { expect, test } from "bun:test";
import { MAX_SLOPE_KIB_PER_SESSION, median, slopePerSession } from "./benchmark-idle-sessions";

test("RSS benchmark statistics use median samples and OLS per session", () => {
  expect(median([9, 1, 5, 3])).toBe(4);
  expect(
    slopePerSession([
      { sessions: 0, rssBytes: 1000 },
      { sessions: 10, rssBytes: 1000 + 10 * 1024 },
      { sessions: 20, rssBytes: 1000 + 20 * 1024 },
    ]),
  ).toBe(1);
});

test("RSS benchmark statistics reject invalid inputs", () => {
  expect(() => median([])).toThrow("at least one sample");
  expect(() => slopePerSession([{ sessions: 0, rssBytes: 10 }])).toThrow("at least two");
  expect(() =>
    slopePerSession([
      { sessions: 1, rssBytes: 10 },
      { sessions: 1, rssBytes: 20 },
    ]),
  ).toThrow("distinct population");
});

test("RSS benchmark threshold is inclusive at 256 KiB per session", () => {
  const slope = (kibPerSession: number) =>
    slopePerSession([
      { sessions: 0, rssBytes: 10_000 },
      { sessions: 1, rssBytes: 10_000 + kibPerSession * 1024 },
    ]);
  expect(slope(MAX_SLOPE_KIB_PER_SESSION) <= MAX_SLOPE_KIB_PER_SESSION).toBe(true);
  expect(slope(MAX_SLOPE_KIB_PER_SESSION + 1) <= MAX_SLOPE_KIB_PER_SESSION).toBe(false);
});
