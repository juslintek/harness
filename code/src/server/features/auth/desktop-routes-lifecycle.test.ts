import { expect, test } from "bun:test";
import { drainStops } from "../../shutdown";
import { createDesktopAuthorization, pendingDesktopDescription } from "./desktop-repo";
import { startDesktopAuthorizationPruning } from "./desktop-routes";
import { createInput, ORIGIN, setup } from "./desktop-test-kit";

test("startup prunes expired desktop requests and shutdown drains its owned loop", async () => {
  const { db } = setup();
  const expired = createDesktopAuthorization(db, ORIGIN, createInput(), {}, 1000);
  if (!expired.ok) throw new Error("desktop request was not created");
  expect(
    db.query<{ count: number }, []>("SELECT count(*) AS count FROM desktop_authorizations").get()
      ?.count,
  ).toBe(1);

  const stop = startDesktopAuthorizationPruning(db);
  expect(pendingDesktopDescription(db, ORIGIN, expired.value.requestId, Date.now())).toBeNull();
  expect(
    db.query<{ count: number }, []>("SELECT count(*) AS count FROM desktop_authorizations").get()
      ?.count,
  ).toBe(0);
  let stopped = false;
  await drainStops(
    [
      () => {
        stop();
        stopped = true;
      },
    ],
    (error) => {
      throw error;
    },
  );
  expect(stopped).toBe(true);
});
