import { expect, test } from "bun:test";
import { denyDesktopAuthorization } from "./desktop-redeem-repo";
import {
  createDesktopAuthorization,
  pendingDesktopDescription,
  pruneDesktopAuthorizations,
} from "./desktop-repo";
import { createInput, ORIGIN, setup, stateValue } from "./desktop-test-kit";

test("requests are origin scoped and the active cap is global after pruning", () => {
  const { db, browser } = setup();
  const first = createDesktopAuthorization(db, ORIGIN, createInput(), {}, 1000);
  if (!first.ok) throw new Error("request was not created");
  const otherOrigin = "http://localhost:4174";
  const other = createDesktopAuthorization(
    db,
    otherOrigin,
    createInput({ state: stateValue("b") }),
    {},
    1000,
  );
  if (!other.ok) throw new Error("second origin request was not created");
  expect(pendingDesktopDescription(db, ORIGIN, other.value.requestId, 1000)).toBeNull();
  expect(denyDesktopAuthorization(db, ORIGIN, other.value.requestId, browser.id, 1000).ok).toBe(
    false,
  );
  expect(pendingDesktopDescription(db, otherOrigin, other.value.requestId, 1000)).not.toBeNull();
  for (let index = 2; index < 1000; index += 1) {
    const state = `${index.toString(2).padStart(42, "a")}A`;
    expect(
      createDesktopAuthorization(
        db,
        index % 2 ? ORIGIN : otherOrigin,
        createInput({ state }),
        {},
        1000,
      ).ok,
    ).toBe(true);
  }
  expect(
    createDesktopAuthorization(db, ORIGIN, createInput({ state: stateValue("z") }), {}, 1000),
  ).toMatchObject({ ok: false, error: "capacity" });
  expect(
    createDesktopAuthorization(db, ORIGIN, createInput({ state: stateValue("z") }), {}, 301001).ok,
  ).toBe(true);
  expect(pruneDesktopAuthorizations(db, 601001)).toBe(1);
  expect(
    db.query<{ count: number }, []>("SELECT count(*) AS count FROM desktop_authorizations").get()
      ?.count,
  ).toBe(0);
});
